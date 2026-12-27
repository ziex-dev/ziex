// Runs in the inspected page through `inspectedWindow.eval`; panel.zig prefixes
// every call with this expression, so it installs itself once per page load.
// Elements are located as `querySelectorAll(selector)[occurrence]`, matching
// data.zig's `buildSelector` and document-order counting.
(window.__ZX_DEVTOOL__ ??= (() => {
    let overlay = null;
    let picking = false;
    let picked = null;
    let cancelled = false;
    let prevCursor = null;

    const draw = (el) => {
        const rect = el && el.nodeType === 1 ? el.getBoundingClientRect() : null;
        if (!rect || (rect.width <= 0 && rect.height <= 0)) return hide();
        if (!overlay || !overlay.isConnected) {
            overlay = document.createElement('div');
            // Outline sits outside the box, so it wraps the element's exact bounds.
            overlay.style.cssText = 'position:fixed;z-index:2147483647;pointer-events:none;' +
                'outline:2px solid #41b883;background:rgba(65,184,131,0.18);box-sizing:border-box';
            document.documentElement.appendChild(overlay);
        }
        Object.assign(overlay.style, {
            display: 'block',
            left: rect.left + 'px',
            top: rect.top + 'px',
            width: Math.max(1, rect.width) + 'px',
            height: Math.max(1, rect.height) + 'px',
        });
        return true;
    };
    const hide = () => {
        if (overlay) overlay.style.display = 'none';
        return false;
    };
    const all = (selector) => {
        try {
            return selector ? document.querySelectorAll(selector) : [];
        } catch {
            return [];
        }
    };
    const find = (selector, occurrence) => all(selector)[occurrence];

    const selectorOf = (el) => {
        const tag = el.tagName.toLowerCase();
        const id = el.getAttribute('id');
        if (id) return tag + '[id="' + id + '"]';
        const cls = el.getAttribute('class');
        return cls ? tag + '[class="' + cls + '"]' : tag;
    };
    // Clicked element up to <html>, deepest first; the panel selects the deepest
    // one that is in its tree.
    const chainOf = (el) => {
        const chain = [];
        for (let node = el; node && node.nodeType === 1 && node !== document.documentElement; node = node.parentElement) {
            const selector = selectorOf(node);
            const occurrence = Array.prototype.indexOf.call(all(selector), node);
            if (occurrence >= 0) chain.push({ selector, occurrence });
        }
        return chain;
    };

    const stopPicking = () => {
        picking = false;
        hide();
        if (prevCursor !== null) document.body.style.cursor = prevCursor;
        prevCursor = null;
    };
    document.addEventListener('mousemove', (e) => picking && draw(e.target), true);
    document.addEventListener('click', (e) => {
        if (!picking) return;
        e.preventDefault();
        e.stopPropagation();
        picked = e.target && e.target.nodeType === 1 ? chainOf(e.target) : [];
        stopPicking();
    }, true);
    document.addEventListener('keydown', (e) => {
        if (!picking || e.key !== 'Escape') return;
        e.preventDefault();
        e.stopPropagation();
        cancelled = true;
        stopPicking();
    }, true);

    // --- Storage panel: answers `zx.util.devtool.storage` requests ---

    const MAX_VALUE = 1024 * 1024;
    const PAGE = 500;

    const settle = (request) => new Promise((resolve, reject) => {
        request.onsuccess = () => resolve(request.result);
        request.onerror = () => reject(request.error);
        // Another tab holds an older version open.
        request.onblocked = () => reject(new Error('The database is in use by another tab'));
    });
    const committed = (tx) => new Promise((resolve, reject) => {
        tx.oncomplete = () => resolve();
        tx.onabort = tx.onerror = () => reject(tx.error);
    });
    // Opens only databases that exist: `indexedDB.open` would create the others.
    const withDb = async (name, use) => {
        if (!(await indexedDB.databases()).some((d) => d.name === name)) throw new Error('This database no longer exists');
        const db = await settle(indexedDB.open(name));
        try {
            return await use(db);
        } finally {
            db.close();
        }
    };

    const page = (entries, cursor) => {
        entries.sort((a, b) => (b.dir ? 1 : 0) - (a.dir ? 1 : 0) || (a.name < b.name ? -1 : a.name > b.name ? 1 : 0));
        const start = Number(cursor) || 0;
        const end = start + PAGE;
        return { entries: entries.slice(start, end), cursor: end < entries.length ? String(end) : undefined };
    };

    const toBase64 = (bytes) => {
        let out = '';
        for (let i = 0; i < bytes.length; i += 0x8000) out += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
        return btoa(out);
    };
    const bytesValue = (bytes, size = bytes.length) => {
        const truncated = size > MAX_VALUE;
        const cut = bytes.subarray(0, MAX_VALUE);
        if (!cut.includes(0)) {
            try {
                // `stream` lets the cut fall inside a character.
                const data = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true }).decode(cut, { stream: truncated });
                return { data, encoding: 'text', size, truncated };
            } catch {}
        }
        return { data: toBase64(cut), encoding: 'base64', size, truncated };
    };
    const textValue = (text) => bytesValue(new TextEncoder().encode(text));
    const blobValue = async (blob) => ({
        ...bytesValue(new Uint8Array(await blob.slice(0, MAX_VALUE).arrayBuffer()), blob.size),
        type: blob.type || undefined,
    });
    const present = (value) => {
        if (value === undefined || value === null) throw new Error('Not found. It may have been deleted or expired.');
        return value;
    };

    const webStorage = (area) => ({
        list: ({ cursor }) => page(Object.keys(area).map((key) => ({ name: key, path: key, size: area.getItem(key).length })), cursor),
        read: ({ path }) => ({ value: textValue(present(area.getItem(path))) }),
        write: ({ path, value }) => area.setItem(path, value),
        delete: ({ path }) => area.removeItem(path),
    });

    // `zx.kv` in the browser: IndexedDB with JSPI, else localStorage (pkg/ziex/src/runtime/kv).
    // Writes keep an entry's expiry.
    const KV_DB = 'ziex-kv';
    const KV_LOCAL = 'ziex-kv:default:';
    const kvLocal = {
        parse(raw) {
            if (!raw.startsWith('\0')) return { value: raw, at: '' };
            const colon = raw.indexOf(':', 2);
            if (colon < 0) return { value: raw, at: '' };
            const body = raw.slice(colon + 1);
            return { value: raw[1] === 'b' ? Uint8Array.from(body, (c) => c.charCodeAt(0)) : body, at: raw.slice(2, colon) };
        },
        keys: () => Object.keys(localStorage).filter((key) => key.startsWith(KV_LOCAL)),
    };
    const kvRow = (row) => (typeof row === 'string' ? { v: row } : row);
    const kvStore = (mode, use) => withDb(KV_DB, async (db) => {
        const tx = db.transaction('kv', mode);
        const done = committed(tx);
        // Handled below too, but `use` may throw first.
        done.catch(() => {});
        const result = await use(tx.objectStore('kv'));
        await done;
        return result;
    });
    const live = (at) => !at || Date.now() < Number(at);
    const kvValue = (value) => (typeof value === 'string' ? textValue(value) : bytesValue(value));
    const kvIndexed = {
        list: async ({ cursor }) => {
            const entries = await kvStore('readonly', async (store) => {
                const [keys, rows] = await Promise.all([settle(store.getAllKeys()), settle(store.getAll())]);
                return keys.flatMap((key, i) => {
                    const row = kvRow(rows[i]);
                    if (typeof key !== 'string' || !key.startsWith('default:') || !live(row.e)) return [];
                    return [{ name: key.slice(8), path: key.slice(8), size: row.v.length }];
                });
            });
            return page(entries, cursor);
        },
        read: async ({ path }) => {
            const row = kvRow(present(await kvStore('readonly', (store) => settle(store.get('default:' + path)))));
            return { value: kvValue(row.v) };
        },
        write: ({ path, value }) => kvStore('readwrite', async (store) => {
            const old = await settle(store.get('default:' + path));
            const row = { v: value };
            if (old && old.e !== undefined && live(old.e)) row.e = old.e;
            store.put(row, 'default:' + path);
        }),
        delete: ({ path }) => kvStore('readwrite', (store) => settle(store.delete('default:' + path))),
    };
    const kvLocalStorage = {
        list: ({ cursor }) => page(kvLocal.keys().flatMap((key) => {
            const { value, at } = kvLocal.parse(localStorage.getItem(key));
            const name = key.slice(KV_LOCAL.length);
            return live(at) ? [{ name, path: name, size: value.length }] : [];
        }), cursor),
        read: ({ path }) => ({ value: kvValue(kvLocal.parse(present(localStorage.getItem(KV_LOCAL + path))).value) }),
        write: ({ path, value }) => {
            const old = localStorage.getItem(KV_LOCAL + path);
            const at = old === null ? '' : kvLocal.parse(old).at;
            localStorage.setItem(KV_LOCAL + path, '\0s' + (live(at) ? at : '') + ':' + value);
        },
        delete: ({ path }) => localStorage.removeItem(KV_LOCAL + path),
    };

    // Only what scripts can see: HttpOnly cookies aren't here.
    const cookies = {
        all: () => document.cookie.split('; ').filter(Boolean).map((pair) => {
            const at = pair.indexOf('=');
            return at < 0 ? ['', pair] : [pair.slice(0, at), pair.slice(at + 1)];
        }),
        list: ({ cursor }) => page(cookies.all().map(([name, value]) => ({ name, path: name, size: value.length })), cursor),
        // Scripts can't read a cookie's path or expiry, so a rewrite would lose them.
        read: ({ path }) => ({ value: { ...textValue(present(cookies.all().find(([name]) => name === path))[1]), readonly: true } }),
        delete: ({ path }) => {
            const parts = location.pathname.split('/');
            const domains = ['', ...location.hostname.split('.').map((_, i, all) => '; domain=' + all.slice(i).join('.'))];
            for (let i = parts.length; i > 0; i -= 1) {
                const dir = parts.slice(0, i).join('/');
                for (const p of new Set([dir || '/', dir + '/'])) {
                    for (const domain of domains) document.cookie = path + '=; path=' + p + domain + '; max-age=0';
                }
            }
            if (cookies.all().some(([name]) => name === path)) throw new Error('The browser kept this cookie; it may belong to another path');
        },
    };

    // The origin private file system, where `std.Io` files and client SQLite databases live.
    const opfsDir = async (path) => {
        let dir = await navigator.storage.getDirectory();
        for (const part of path.split('/').filter(Boolean)) dir = await dir.getDirectoryHandle(part);
        return dir;
    };
    const opfsSplit = (path) => {
        const clean = path.replace(/\/$/, '');
        const slash = clean.lastIndexOf('/');
        return [clean.slice(0, slash + 1), clean.slice(slash + 1)];
    };
    const opfs = {
        list: async ({ path, cursor }) => {
            const entries = [];
            for await (const [name, handle] of (await opfsDir(path)).entries()) {
                if (handle.kind === 'directory') entries.push({ name, path: path + name + '/', dir: true });
                else entries.push({ name, path: path + name, size: await handle.getFile().then((f) => f.size, () => undefined) });
            }
            return page(entries, cursor);
        },
        read: async ({ path }) => {
            const [dir, name] = opfsSplit(path);
            const file = await (await (await opfsDir(dir)).getFileHandle(name)).getFile();
            return { value: { ...(await blobValue(file)), modified: file.lastModified } };
        },
        write: async ({ path, value }) => {
            const [dir, name] = opfsSplit(path);
            const handle = await (await opfsDir(dir)).getFileHandle(name, { create: true });
            if (!handle.createWritable) throw new Error('This browser can only write these files from a worker');
            const out = await handle.createWritable();
            await out.write(value);
            await out.close();
        },
        delete: async ({ path }) => {
            const [dir, name] = opfsSplit(path);
            await (await opfsDir(dir)).removeEntry(name);
        },
    };

    // `<store>/<key as JSON>`. Dates and binary keys have no JSON of their own, so they're listed by
    // position instead and can only be looked at.
    const plainKey = (key) => typeof key === 'string' || typeof key === 'number' || (Array.isArray(key) && key.every(plainKey));
    const isPlain = (value) => {
        if (value === null || ['string', 'boolean'].includes(typeof value)) return true;
        if (typeof value === 'number') return Number.isFinite(value);
        if (Array.isArray(value)) return value.every(isPlain);
        return typeof value === 'object' && Object.getPrototypeOf(value) === Object.prototype && Object.values(value).every(isPlain);
    };
    const idbSplit = (path) => {
        const slash = path.indexOf('/');
        return [decodeURIComponent(path.slice(0, slash)), path.slice(slash + 1)];
    };
    const idbKey = async (store, key) => {
        if (!key.startsWith('#')) return JSON.parse(key);
        const cursor = await settle(store.openKeyCursor());
        const skip = Number(key.slice(1));
        if (cursor && skip > 0) {
            const request = cursor.request;
            cursor.advance(skip);
            return present(await settle(request)).key;
        }
        return present(cursor).key;
    };
    const indexed = (name) => ({
        list: ({ path, cursor }) => withDb(name, async (db) => {
            if (!path) return page([...db.objectStoreNames].map((s) => ({ name: s, path: encodeURIComponent(s) + '/', dir: true })), cursor);
            const [storeName] = idbSplit(path);
            const keys = await settle(db.transaction(storeName).objectStore(storeName).getAllKeys());
            return page(keys.map((key, i) => ({
                name: typeof key === 'string' ? key : key instanceof Date ? key.toISOString() : plainKey(key) ? JSON.stringify(key) : '(binary key)',
                path: path + (plainKey(key) ? JSON.stringify(key) : '#' + i),
            })), cursor);
        }),
        read: ({ path }) => withDb(name, async (db) => {
            const [storeName, key] = idbSplit(path);
            const store = db.transaction(storeName).objectStore(storeName);
            const value = await settle(store.get(await idbKey(store, key)));
            if (value === undefined) present(value);
            if (value instanceof Blob) return { value: { ...(await blobValue(value)), readonly: true } };
            if (value instanceof ArrayBuffer) return { value: { ...bytesValue(new Uint8Array(value)), readonly: true } };
            if (value instanceof Uint8Array) return { value: { ...bytesValue(value), readonly: true } };
            const plain = isPlain(value) && !key.startsWith('#');
            const json = JSON.stringify(value, (_, v) => (typeof v === 'bigint' ? String(v) : v), 2);
            return { value: { ...textValue(json ?? String(value)), type: 'application/json', readonly: !plain } };
        }),
        write: ({ path, value }) => withDb(name, async (db) => {
            const [storeName, key] = idbSplit(path);
            const parsed = JSON.parse(value);
            const tx = db.transaction(storeName, 'readwrite');
            const done = committed(tx);
            done.catch(() => {});
            const store = tx.objectStore(storeName);
            if (store.keyPath === null) store.put(parsed, JSON.parse(key));
            else if (indexedDB.cmp(await settle(store.put(parsed)), JSON.parse(key)) !== 0) {
                tx.abort();
                throw new Error('Changing the key inside a record would add a second one');
            }
            await done;
        }),
        delete: ({ path }) => withDb(name, async (db) => {
            const [storeName, key] = idbSplit(path);
            const tx = db.transaction(storeName, 'readwrite');
            const done = committed(tx);
            tx.objectStore(storeName).delete(JSON.parse(key));
            await done;
        }),
    });

    const cacheStorage = (name) => {
        const open = async () => {
            if (!(await caches.has(name))) throw new Error('This cache no longer exists');
            return caches.open(name);
        };
        const match = async (path) => (await (await open()).keys()).find((r) => r.method + ' ' + r.url === path);
        return {
            list: async ({ cursor }) => page((await (await open()).keys()).map((r) => ({
                name: r.url.startsWith(location.origin) ? r.url.slice(location.origin.length) : r.url,
                path: r.method + ' ' + r.url,
            })), cursor),
            read: async ({ path }) => {
                const response = present(await (await open()).match(present(await match(path)), { ignoreMethod: true }));
                return { value: { ...(await blobValue(await response.blob())), type: response.headers.get('content-type') ?? undefined, readonly: true } };
            },
            delete: async ({ path }) => void (await (await open()).delete(present(await match(path)), { ignoreMethod: true })),
        };
    };

    const attempt = async (use, fallback) => {
        try {
            return await use();
        } catch {
            return fallback;
        }
    };
    const listSources = async () => {
        const sources = [];
        const edit = { writable: true, deletable: true };
        const databases = await attempt(() => indexedDB.databases(), []);
        if (databases.some((d) => d.name === KV_DB)) sources.push({ id: 'kv:indexeddb', kind: 'kv', label: 'default', ...edit });
        if ((await attempt(() => kvLocal.keys(), [])).length) sources.push({ id: 'kv:local', kind: 'kv', label: 'default (localStorage)', ...edit });
        // Missing without HTTPS or localhost.
        if (await attempt(() => navigator.storage.getDirectory(), null)) sources.push({ id: 'fs:opfs', kind: 'fs', label: 'Browser files', ...edit });
        if (await attempt(() => localStorage, null)) sources.push({ id: 'local_storage', kind: 'local_storage', label: 'Local storage', ...edit });
        if (await attempt(() => sessionStorage, null)) sources.push({ id: 'session_storage', kind: 'session_storage', label: 'Session storage', ...edit });
        sources.push({ id: 'cookies', kind: 'cookies', label: 'Cookies', deletable: true });
        for (const { name } of databases) {
            if (name && name !== KV_DB) sources.push({ id: 'indexed_db:' + name, kind: 'indexed_db', label: name, ...edit });
        }
        for (const name of await attempt(() => caches.keys(), [])) {
            sources.push({ id: 'cache_storage:' + name, kind: 'cache_storage', label: name, deletable: true });
        }
        return { sources };
    };
    const backend = (id) => {
        const colon = id.indexOf(':');
        const kind = colon < 0 ? id : id.slice(0, colon);
        const name = id.slice(colon + 1);
        switch (kind) {
            case 'kv': return name === 'local' ? kvLocalStorage : kvIndexed;
            case 'fs': return opfs;
            case 'local_storage': return webStorage(localStorage);
            case 'session_storage': return webStorage(sessionStorage);
            case 'cookies': return cookies;
            case 'indexed_db': return indexed(name);
            case 'cache_storage': return cacheStorage(name);
        }
        throw new Error('Unknown storage');
    };
    const answer = async (request) => {
        if (request.op === 'sources') return listSources();
        const store = backend(request.source);
        if (!['list', 'read', 'write', 'delete'].includes(request.op) || !store[request.op]) throw new Error('Not supported here');
        return (await store[request.op](request)) ?? {};
    };
    let storageDone = [];

    return {
        // Starts a request (JSON); its answer turns up in `storageResults`.
        storage(id, json) {
            answer(JSON.parse(json))
                .catch((e) => ({ err: String((e && e.message) || e) }))
                .then((response) => storageDone.push({ id, body: JSON.stringify(response) }));
        },
        storageResults() {
            if (!storageDone.length) return null;
            const done = storageDone;
            storageDone = [];
            return JSON.stringify(done);
        },

        highlight: (selector, occurrence) => draw(find(selector, occurrence)),

        // Scrolls into view when not fully visible, keeping the overlay on the
        // element until the smooth scroll settles.
        focus(selector, occurrence) {
            const el = find(selector, occurrence);
            if (!el) return false;
            const rect = el.getBoundingClientRect();
            const visible = rect.top >= 0 && rect.left >= 0 &&
                rect.bottom <= window.innerHeight && rect.right <= window.innerWidth;
            draw(el);
            if (visible) return true;
            el.scrollIntoView({ behavior: 'smooth', block: 'center', inline: 'nearest' });
            const start = Date.now();
            let last = null;
            let still = 0;
            const tick = () => {
                draw(el);
                const r = el.getBoundingClientRect();
                still = last && Math.abs(r.top - last.top) < 0.5 && Math.abs(r.left - last.left) < 0.5 ? still + 1 : 0;
                last = r;
                if (still < 5 && Date.now() - start < 2000) requestAnimationFrame(tick);
            };
            requestAnimationFrame(tick);
            return true;
        },

        pick(enable) {
            if (!enable) return stopPicking();
            picking = true;
            picked = null;
            cancelled = false;
            prevCursor ??= document.body.style.cursor || '';
            document.body.style.cursor = 'crosshair';
        },

        // JSON so the panel reads one string.
        poll() {
            if (cancelled) {
                cancelled = false;
                return JSON.stringify({ cancelled: true });
            }
            const chain = picked;
            picked = null;
            return chain ? JSON.stringify({ chain }) : null;
        },

        location() {
            const hook = window.__zx$dev;
            return hook && hook.location ? JSON.stringify(hook.location) : null;
        },
    };
})())
