// Client router for `.segment` navigation; the server side and wire format are in
// `src/runtime/core/App/Router/navigation/segment.zig`. Installed by the build as
// `/assets/_/router[.dev|.hash].js` and injected on `.segment` pages; inert without outlets.
// A module script: it runs once per page, however often the head is merged.
const SHOW = 0x80 | 0x40; // comments, and processing instructions where parsed as such
const START = /^\??start\s+name="([^"]+)"/;
const END = /^\??end\b/;
const OUTLET = /^o[0-9a-f]{8}$/;
const PREFETCH_TTL = 30000;
const PREFETCH_MAX = 8;

const markerText = (n) => (n.nodeType === 7 ? n.target + " " + n.data : n.data);

// Named `<?start name=…>…<?end>` ranges under `root`: name -> { name, start, end, depth }.
// Only ranges whose markers share a parent, so they can be cut out. With `only`, stops
// once that range is found.
const ranges = (root, only) => {
    const found = new Map(), open = [];
    const walk = (root.ownerDocument || root).createTreeWalker(root, SHOW);
    for (let n; (n = walk.nextNode());) {
        const text = markerText(n);
        const m = START.exec(text);
        if (m) open.push({ name: m[1], start: n, depth: open.length });
        else if (END.test(text) && open.length) {
            const r = open.pop();
            r.end = n;
            if (r.start.parentNode !== r.end.parentNode) continue;
            found.set(r.name, r);
            if (r.name === only) break;
        }
    }
    return found;
};
const range = (root, name) => ranges(root, name).get(name);

// A DOM Range over `r`, markers included.
const around = (r) => {
    const g = r.start.ownerDocument.createRange();
    g.setStartBefore(r.start);
    g.setEndAfter(r.end);
    return g;
};

const parse = (html) =>
    Document.parseHTMLUnsafe ? Document.parseHTMLUnsafe(html) : new DOMParser().parseFromString(html, "text/html");

// A script that runs when inserted; parsed ones never do. A module runs once per URL
// in a document, so a `fresh` one gets its own fragment and runs again, like a classic script.
let runs = 0;
const live = (s, fresh) => {
    const el = document.createElement("script");
    for (const a of s.attributes) el.setAttribute(a.name, a.value);
    if (fresh && el.type === "module" && el.src) el.src = el.src.split("#")[0] + "#zx" + ++runs;
    el.textContent = s.textContent;
    return el;
};

// Replaces a range, markers included, as a native `<template for>` does; `content`
// re-opens it for later updates.
const replace = (r, content) => {
    const scripts = [...content.querySelectorAll("script")];
    const g = around(r);
    g.deleteContents();
    g.insertNode(content);
    for (const s of scripts) s.replaceWith(live(s, true));
};

// False when the page has no such range.
const patch = (name, content) => {
    const r = range(document, name);
    if (!r) return false;
    replace(r, content);
    return true;
};

// Mounts the islands that arrived and unmounts the ones that left (wasm runtime).
const sync = () => document.dispatchEvent(new Event("zx:swap"));

// Whether the page opted into view transitions: `@view-transition { navigation: auto }`.
const animated = (rules) => {
    for (const r of rules) {
        if (typeof CSSViewTransitionRule !== "undefined" && r instanceof CSSViewTransitionRule) {
            if (r.navigation === "auto") return true;
        } else if (r.cssRules && (!r.media || matchMedia(r.media.mediaText).matches) && animated(r.cssRules)) return true;
    }
    return false;
};
const optedIn = () =>
    !matchMedia("(prefers-reduced-motion: reduce)").matches &&
    [...document.styleSheets].some((s) => {
        try {
            return animated(s.cssRules);
        } catch {
            return false;
        }
    });

// Head: keep equal nodes, add new ones (new stylesheets load first), drop the rest
// except scripts and preloads, which have done their work.
const persistent = (o) => o.matches("script,link[rel~=preload],link[rel~=modulepreload]");
const mergeHead = (head) => {
    const old = [...document.head.children], keep = new Set(), added = [], loads = [];
    for (const n of head ? [...head.children] : []) {
        const same = old.find((o) => !keep.has(o) && o.isEqualNode(n));
        if (same) {
            keep.add(same);
            continue;
        }
        const el = n.localName === "script" ? live(n) : document.importNode(n, true);
        if (el.localName === "link" && el.rel === "stylesheet") {
            loads.push(new Promise((done) => (el.onload = el.onerror = done)));
            document.head.append(el);
        }
        added.push(el);
    }
    return {
        loaded: Promise.all(loads),
        commit() {
            for (const el of added) if (!el.isConnected) document.head.append(el);
            for (const o of old) if (!keep.has(o) && !persistent(o)) o.remove();
        },
    };
};

const ISLAND = /^\$/;
const ISLAND_END = /^\/\$/;

// Links around the range `name`, keyed by `href` and how many before share it. Not those
// in islands or streamed sections, which update their own; the server skips them too.
const linksAround = (doc, name) => {
    const links = new Map(), seen = new Map();
    const walk = doc.createTreeWalker(doc, SHOW | 1);
    let skipped = 0;
    for (let n; (n = walk.nextNode());) {
        if (n.nodeType !== 1) {
            const text = markerText(n), m = START.exec(text);
            if (skipped) skipped += m || ISLAND.test(text) ? 1 : END.test(text) || ISLAND_END.test(text) ? -1 : 0;
            else if (m ? m[1] === name || !OUTLET.test(m[1]) : ISLAND.test(text)) skipped = 1;
        } else if (!skipped && n.localName === "a" && n.hasAttribute("href")) {
            const href = n.getAttribute("href"), nth = seen.get(href) || 0;
            seen.set(href, nth + 1);
            links.set(href + "\n" + nth, n);
        }
    }
    return links;
};

// Layouts stay, so their links take the `aria-current` the server gave them for this page.
const mark = (name, current) => {
    for (const [key, a] of linksAround(document, name)) {
        const value = current.get(key);
        if (value == null) a.removeAttribute("aria-current");
        else a.setAttribute("aria-current", value);
    }
};

// The page's outlets, as sent in `Prefer`; empty on a page without any.
let outlets = "";
const scan = () => (outlets = [...ranges(document).keys()].filter((k) => OUTLET.test(k)).join(" "));

// Swaps the layout range `name` and the head, and marks the `current` links; false when this page lacks the range.
const swap = async (head, name, content, current, e) => {
    const target = range(document, name);
    if (!target) return false;
    const merge = mergeHead(head);
    await merge.loaded;
    if (e.signal.aborted) return true;
    const update = () => {
        merge.commit();
        replace(target, content);
        mark(name, current);
    };
    if (document.startViewTransition && optedIn()) {
        let vt;
        try {
            vt = document.startViewTransition({ update, types: [e.navigationType] });
        } catch {
            vt = document.startViewTransition(update);
        }
        await vt.updateCallbackDone;
    } else update();
    scan();
    // Islands first: what they render counts for the restored scroll position.
    sync();
    try {
        e.scroll();
    } catch {}
    return true;
};

// A full document (no `Preference-Applied`): the deepest layout range both pages have.
const whole = async (html, e) => {
    const doc = parse(html), have = ranges(document);
    let r = null;
    for (const [n, c] of ranges(doc)) {
        if (OUTLET.test(n) && have.has(n) && (!r || c.depth > r.depth)) r = c;
    }
    if (!r) return false;
    const current = new Map();
    for (const [key, a] of linksAround(doc, r.name)) current.set(key, a.getAttribute("aria-current"));
    const content = document.createDocumentFragment();
    content.append(around(r).extractContents());
    if (!(await swap(doc.head, r.name, content, current, e))) return false;
    // Sections a streamed document resolved after its shell.
    let patched = false;
    for (const t of doc.querySelectorAll("template[for]")) patched = patch(t.getAttribute("for"), t.content) || patched;
    if (patched) sync();
    return true;
};

// A partial reply, applied as it streams: `h`, `c`, then the layout range, then each
// `sN` section. A template is complete once something follows it, so the buffer is
// parsed again only when one can complete: a new `</template>`, or anything after one
// that was waiting.
const CLOSE = "</template>";
const stream = async (res, e) => {
    if (!/text\/html/.test(res.headers.get("content-type") || "")) return false;
    if (!res.headers.has("preference-applied")) return whole(await res.text(), e);
    const reader = res.body.pipeThrough(new TextDecoderStream()).getReader();
    let html = "", scanned = 0, done = false, waiting = false, applied = 0, head = null, swapped = false;
    const current = new Map();
    while (!done) {
        let chunk;
        try {
            chunk = await reader.read();
        } catch (err) {
            if (swapped) return true;
            throw err;
        }
        done = chunk.done;
        if (chunk.value) html += chunk.value;
        if (e.signal.aborted) {
            reader.cancel().catch(() => {});
            return true;
        }
        const closed = html.indexOf(CLOSE, scanned) >= 0;
        scanned = Math.max(0, html.length - CLOSE.length + 1);
        if (!done && !closed && !waiting) continue;
        waiting = false;
        const templates = parse(html).querySelectorAll("template[for]");
        for (; applied < templates.length; applied++) {
            const t = templates[applied];
            if (!done && !t.nextSibling) {
                waiting = true;
                break;
            }
            const name = t.getAttribute("for");
            if (name === "h") head = t.content;
            else if (name === "c") {
                for (const a of t.content.children) {
                    current.set(a.getAttribute("href") + "\n" + a.dataset.nth, a.getAttribute("aria-current"));
                }
            }
            else if (swapped) {
                if (patch(name, t.content)) sync();
            } else if (await swap(head, name, t.content, current, e)) swapped = true;
            else return false;
        }
    }
    return swapped;
};

// The reply depends only on the URL and `Prefer`, so the HTTP cache can key on both.
const load = (url, have, signal, priority, cache = "default") =>
    fetch(url, {
        headers: { Prefer: `return=minimal; outlets="${have}"`, Accept: "text/html" },
        signal,
        priority,
        cache,
    });

const strip = (href) => href.split("#")[0];
const keyOf = (to, have) => strip(to) + "\n" + have;

// Intent prefetch, keyed by target and the outlets it was fetched for; single use, at
// most `PREFETCH_MAX`, and aborted once dropped so no reply is left unread.
const cache = new Map();
const fresh = (hit) => Date.now() - hit.at < PREFETCH_TTL;
const drop = (key) => {
    cache.get(key)?.ctrl.abort();
    cache.delete(key);
};
// Hands a prefetch to the navigation with `signal`, which can then cancel it.
const take = (key, signal) => {
    const hit = cache.get(key);
    if (!hit || !fresh(hit)) {
        drop(key);
        return null;
    }
    cache.delete(key);
    signal.addEventListener("abort", () => hit.ctrl.abort(), { once: true });
    return hit.p;
};
const link = (e) => {
    const a = e.target.closest?.("a[href]");
    if (!a || !outlets || a.target || a.hasAttribute("download") || a.closest("[data-reload]")) return null;
    // An SVG `<a>`'s `href` is not a string.
    const url = new URL(a.getAttribute("href"), location.href);
    if (url.origin !== location.origin || strip(url.href) === strip(location.href)) return null;
    return url;
};
const prefetch = (url) => {
    if (!url || navigator.connection?.saveData) return;
    const key = keyOf(url.href, outlets);
    const hit = cache.get(key);
    if (hit && fresh(hit)) return;
    for (const [k, h] of cache) if (!fresh(h)) drop(k);
    // Map order is insertion order: oldest first.
    while (cache.size >= PREFETCH_MAX) drop(cache.keys().next().value);
    const ctrl = new AbortController();
    const p = load(url.href, outlets, ctrl.signal, "low");
    p.catch(() => cache.get(key)?.p === p && cache.delete(key));
    cache.set(key, { at: Date.now(), p, ctrl });
};

const init = () => {
    scan();

    let timer;
    document.addEventListener("pointerover", (e) => {
        clearTimeout(timer);
        const url = link(e);
        if (url) timer = setTimeout(() => prefetch(url), 65);
    }, { passive: true });
    document.addEventListener("pointerout", () => clearTimeout(timer), { passive: true });
    document.addEventListener("pointerdown", (e) => prefetch(link(e)), { passive: true });
    document.addEventListener("focusin", (e) => prefetch(link(e)));

    const precommit = "NavigationPrecommitController" in window;

    navigation.addEventListener("navigate", (e) => {
        if (!outlets || !e.canIntercept || e.hashChange || e.downloadRequest !== null || e.formData) return;
        if (e.navigationType === "reload" || e.sourceElement?.closest?.("[data-reload]")) return;
        const url = new URL(e.destination.url);
        if (url.origin !== location.origin) return;

        const have = outlets;
        const traverse = e.navigationType === "traverse";
        let pending;
        // Back/Forward reuses any stored reply, however stale, like the bfcache would.
        const reply = () =>
            (pending ??= (
                (!traverse && take(keyOf(url.href, have), e.signal)) ||
                load(url.href, have, e.signal, "high", traverse ? "force-cache" : "default")
            ).catch(() => null));
        const redirectable = !traverse;

        e.intercept({
            ...(precommit && {
                async precommitHandler(controller) {
                    const res = await reply();
                    if (res?.redirected && redirectable) controller.redirect(res.url);
                },
            }),
            async handler() {
                const res = await reply();
                if (e.signal.aborted) return;
                if (res?.redirected && redirectable && !precommit) history.replaceState(history.state, "", res.url);
                let ok = false;
                try {
                    ok = !!res && (await stream(res, e));
                } catch (err) {
                    console.error(err);
                }
                if (!ok && !e.signal.aborted) location.reload();
            },
        });
    });
};

if (window.navigation) init();
