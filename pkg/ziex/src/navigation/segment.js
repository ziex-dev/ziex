// Client router for `.segment` navigation; the server side and wire format are in
// `src/runtime/core/App/Router/navigation/segment.zig`. Installed by the build as
// `/assets/_/segment[.hash].js` and injected on every page; inert without outlets.
// A module script: it runs once per page, however often the head is merged.
const SHOW = 0x80 | 0x40; // comments, and processing instructions where parsed as such
const START = /^\??start\s+name="([^"]+)"/;
const END = /^\??end\b/;
const TTL = 30000;

const text = (n) => (n.nodeType === 7 ? n.target + " " + n.data : n.data);

// Named `<?start name=…>…<?end>` ranges under `root`: name -> { start, end, depth }.
const ranges = (root) => {
    const found = new Map(), open = [];
    const walk = (root.ownerDocument || root).createTreeWalker(root, SHOW);
    for (let n; (n = walk.nextNode());) {
        const m = START.exec(text(n));
        if (m) open.push({ name: m[1], start: n, depth: open.length });
        else if (END.test(text(n)) && open.length) {
            const r = open.pop();
            r.end = n;
            found.set(r.name, r);
        }
    }
    return found;
};

const parse = (html) =>
    Document.parseHTMLUnsafe ? Document.parseHTMLUnsafe(html) : new DOMParser().parseFromString(html, "text/html");

// A script that runs when inserted; parsed ones never do.
const live = (s) => {
    const el = document.createElement("script");
    for (const a of s.attributes) el.setAttribute(a.name, a.value);
    el.textContent = s.textContent;
    return el;
};

// Replaces a range, markers included, as a native `<template for>` does; `content`
// re-opens it for later updates.
const replace = (r, content) => {
    const scripts = [...content.querySelectorAll("script")];
    const g = document.createRange();
    g.setStartBefore(r.start);
    g.setEndAfter(r.end);
    g.deleteContents();
    g.insertNode(content);
    for (const s of scripts) s.replaceWith(live(s));
};

const patch = (name, content) => {
    const r = ranges(document).get(name);
    if (r && r.start.parentNode === r.end.parentNode) replace(r, content);
};

// Mounts the islands that arrived and unmounts the ones that left (wasm runtime).
const sync = () => window.__zx_sync?.();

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

let segmentPage = false;
const hasOutlet = () => [...ranges(document).keys()].some((k) => k.startsWith("o-"));

// Swaps the layout range `name` and the head; false when this page lacks the range.
const swap = async (head, name, content, e) => {
    const target = ranges(document).get(name);
    if (!target || target.start.parentNode !== target.end.parentNode) return false;
    const merge = mergeHead(head);
    await merge.loaded;
    if (e.signal.aborted) return true;
    const update = () => {
        merge.commit();
        replace(target, content);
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
    segmentPage = hasOutlet();
    try {
        e.scroll();
    } catch {}
    sync();
    return true;
};

// A full document (no `Preference-Applied`): the deepest layout range both pages have.
const whole = async (html, e) => {
    const doc = parse(html), current = ranges(document), next = ranges(doc);
    let name, depth = -1;
    for (const [n, r] of next) {
        if (n.startsWith("o-") && current.has(n) && r.depth > depth) [name, depth] = [n, r.depth];
    }
    const r = name && next.get(name);
    if (!r || r.start.parentNode !== r.end.parentNode) return false;
    const g = doc.createRange();
    g.setStartBefore(r.start);
    g.setEndAfter(r.end);
    const content = document.createDocumentFragment();
    content.append(g.extractContents());
    if (!(await swap(doc.head, name, content, e))) return false;
    // Sections a streamed document resolved after its shell.
    for (const t of doc.querySelectorAll("template[for]")) patch(t.getAttribute("for"), t.content);
    sync();
    return true;
};

// A partial reply, applied as it streams: `h`, then the layout range, then each
// `s-N` section. A template is complete once something follows it.
const stream = async (res, e) => {
    if (!/text\/html/.test(res.headers.get("content-type") || "")) return false;
    if (!res.headers.has("preference-applied")) return whole(await res.text(), e);
    const reader = res.body.pipeThrough(new TextDecoderStream()).getReader();
    let html = "", done = false, applied = 0, head = null, swapped = false;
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
        const templates = parse(html).querySelectorAll("template[for]");
        for (; applied < templates.length; applied++) {
            const t = templates[applied];
            if (!done && !t.nextSibling) break;
            const name = t.getAttribute("for");
            if (name === "h") head = t.content;
            else if (swapped) {
                patch(name, t.content);
                sync();
            } else if (await swap(head, name, t.content, e)) swapped = true;
            else return false;
        }
    }
    return swapped;
};

const load = (url, from, signal, priority) =>
    fetch(url, {
        headers: { Prefer: "return=minimal", Accept: "text/html" },
        referrer: from,
        signal,
        priority,
    });

const strip = (href) => href.split("#")[0];

// Intent prefetch, keyed by target and the page it was fetched from; single use.
const cache = new Map();
const take = (key) => {
    const hit = cache.get(key);
    cache.delete(key);
    return hit && Date.now() - hit.at < TTL ? hit.p : null;
};
const link = (e) => {
    const a = e.target.closest?.("a[href]");
    if (!a || !segmentPage || a.target || a.hasAttribute("download") || a.closest("[data-reload]")) return null;
    const url = new URL(a.href, location.href);
    if (url.origin !== location.origin || strip(url.href) === strip(location.href)) return null;
    return url;
};
const prefetch = (url) => {
    if (!url || navigator.connection?.saveData) return;
    const key = strip(url.href) + "\n" + strip(location.href);
    const hit = cache.get(key);
    if (hit && Date.now() - hit.at < TTL) return;
    const p = load(url.href, location.href, undefined, "low");
    p.catch(() => cache.delete(key));
    cache.set(key, { at: Date.now(), p });
};

const init = (nav) => {
    segmentPage = hasOutlet();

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

    nav.addEventListener("navigate", (e) => {
        if (!segmentPage || !e.canIntercept || e.hashChange || e.downloadRequest !== null || e.formData) return;
        if (e.navigationType === "reload" || e.sourceElement?.closest?.("[data-reload]")) return;
        const url = new URL(e.destination.url);
        if (url.origin !== location.origin) return;

        const from = location.href;
        let pending;
        const reply = () =>
            (pending ??= (take(strip(url.href) + "\n" + strip(from)) || load(url.href, from, e.signal, "high")).catch(() => null));
        const redirectable = e.navigationType !== "traverse";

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

if (window.navigation) init(window.navigation);
