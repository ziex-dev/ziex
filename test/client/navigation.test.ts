// The client router of `.segment` navigation, on replies shaped as the server sends them.
import { test, before, after } from "node:test";
import assert from "node:assert/strict";
import { GlobalRegistrator } from "@happy-dom/global-registrator";

const outlet = "o12345678";
const range = (html: string) => `<!--start name="${outlet}"-->${html}<!--end-->`;
const link = (href: string, current = "") => `<a href="${href}"${current && ` aria-current="${current}"`}></a>`;
const nativeStream = globalThis.ReadableStream, nativeDecoder = globalThis.TextDecoderStream;

let navigate: (e: any) => void;

before(async () => {
    GlobalRegistrator.register({ url: "http://localhost/docs" });
    Object.assign(globalThis, { ReadableStream: nativeStream, TextDecoderStream: nativeDecoder });
    // happy-dom collapses a range in a document other than its own, so take the nodes directly.
    const ends = new WeakMap<Range, Node>();
    const setEndAfter = Range.prototype.setEndAfter;
    Range.prototype.setEndAfter = function (node) {
        ends.set(this, node);
        setEndAfter.call(this, node);
    };
    Range.prototype.extractContents = function () {
        const out = document.createDocumentFragment(), nodes = [...this.startContainer.childNodes];
        const last = nodes.indexOf(ends.get(this) as ChildNode);
        const first = nodes.findIndex((n) => n.nodeType === 8 && n.textContent!.startsWith("start"));
        out.append(...nodes.slice(first, last + 1));
        return out;
    };
    (window as any).navigation = { addEventListener: (_: string, f: typeof navigate) => (navigate = f) };
    document.body.innerHTML =
        `<header>${link("/docs", "true")}${link("/parts")}</header>` +
        `<!--$island-->${link("/parts", "mine")}<!--/$island-->` +
        `<nav>${link("/docs", "page")}${link("/parts")}${link("/parts/a")}</nav>` +
        `<main>${range(link("/parts", "page"))}</main>`;
    // @ts-ignore
    await import("../../pkg/ziex/src/navigation/segment.js");
});
after(() => GlobalRegistrator.unregister());

async function go(path: string, body: string, partial: boolean) {
    globalThis.fetch = (async () => ({
        headers: new Map([["content-type", "text/html"], ...(partial ? [["preference-applied", "return=minimal"]] : [])] as [string, string][]),
        body: new Blob([body]).stream(),
        text: async () => body,
    })) as any;
    let handler: () => Promise<void> = async () => {};
    navigate({
        canIntercept: true,
        downloadRequest: null,
        navigationType: "push",
        signal: new AbortController().signal,
        destination: { url: "http://localhost" + path },
        intercept: (o: any) => (handler = o.handler),
        scroll() {},
    });
    await handler();
}

const current = (where: string) => [...document.querySelectorAll(where + " a")].map((a) => a.getAttribute("aria-current"));

test("a partial reply moves aria-current in the kept layout", async () => {
    const links =
        `<a href="/parts" aria-current="true" data-nth="0"></a><a href="/parts/a" aria-current="page" data-nth="0"></a>`;
    await go("/parts/a", `<template for="h"></template><template for="c">${links}</template>` +
        `<template for="${outlet}">${range(link("/docs", "page") + "<p>A</p>")}</template><!---->`, true);
    assert.equal(document.querySelector("main p")?.textContent, "A");
    assert.deepEqual(current("header"), [null, "true"]);
    assert.deepEqual(current("nav"), [null, null, "page"]);
    // The island's link and the page's own are left alone.
    assert.deepEqual(current("body >"), ["mine"]);
    assert.deepEqual(current("main"), ["page"]);
});

test("so does a full document", async () => {
    await go("/parts", `<html><head></head><body><header>${link("/docs")}${link("/parts", "true")}</header>` +
        `<nav>${link("/docs")}${link("/parts", "page")}${link("/parts/a")}</nav><main>${range("<p>Parts</p>")}</main></body></html>`, false);
    assert.equal(document.querySelector("main p")?.textContent, "Parts");
    assert.deepEqual(current("header"), [null, "true"]);
    assert.deepEqual(current("nav"), [null, "page", null]);
    assert.deepEqual(current("body >"), ["mine"]);
});

type Reply = { body?: string; headers?: Record<string, string>; redirected?: boolean; url?: string };
type Fired = { type?: string; hashChange?: boolean; sameDocument?: boolean; [key: string]: unknown };

const swapTo = (html: string, head = "") =>
    `<template for="h">${head}</template><template for="c"></template><template for="${outlet}">${range(html)}</template><!---->`;
const main = () => document.querySelector("main")!.textContent;
const at = (path: string) => (window as any).happyDOM.setURL("http://localhost" + path);
const settle = () => new Promise((done) => setTimeout(done, 5));

/** Requests so far; each is answered by `reply`, or fails when its signal aborts. */
let requests: { path: string; signal: AbortSignal; reply: (r: Reply) => void }[] = [];
function serve() {
    requests = [];
    globalThis.fetch = ((url: string, { signal }: { signal: AbortSignal }) =>
        new Promise((done, fail) => {
            signal.addEventListener("abort", () => fail(signal.reason));
            const reply = ({ body = "", headers, ...rest }: Reply) =>
                done({
                    headers: new Map(Object.entries({ "content-type": "text/html", "preference-applied": "return=minimal", ...headers })),
                    body: new Blob([body]).stream(),
                    text: async () => body,
                    ...rest,
                });
            requests.push({ path: url.replace("http://localhost", ""), signal, reply });
        })) as any;
}

/** Fires a navigation as the browser would: commits its URL and runs the handler if it was intercepted. */
let ongoing: AbortController | undefined;
function fire(path: string, { type = "push", hashChange = false, sameDocument = false, ...rest }: Fired = {}) {
    ongoing?.abort();
    const ctrl = (ongoing = new AbortController());
    let handler: (() => Promise<void>) | undefined;
    navigate({
        canIntercept: true,
        cancelable: true,
        downloadRequest: null,
        formData: null,
        navigationType: type,
        hashChange,
        signal: ctrl.signal,
        destination: { url: new URL(path, "http://localhost").href, sameDocument },
        intercept: (o: any) => (handler = o.handler),
        scroll() {},
        ...rest,
    });
    if (path.startsWith("/")) at(path);
    return { intercepted: !!handler, done: handler?.() ?? Promise.resolve() };
}

/** Swaps in `path` and leaves the router idle there. */
async function open(path: string) {
    serve();
    const nav = fire(path);
    requests[0]!.reply({ body: swapTo(path) });
    await nav.done;
    assert.equal(main(), path);
    serve();
}

test("leaves alone what the browser has to handle", async () => {
    await open("/a");
    const link = document.createElement("a");
    link.dataset.reload = "";
    assert.equal(fire("/b", { canIntercept: false }).intercepted, false);
    assert.equal(fire("/b", { downloadRequest: "" }).intercepted, false);
    assert.equal(fire("/b", { formData: {} }).intercepted, false);
    assert.equal(fire("/b", { type: "reload" }).intercepted, false);
    assert.equal(fire("/b", { sourceElement: link }).intercepted, false);
    assert.equal(fire("https://example.com/").intercepted, false);
    at("/a");
    assert.equal(fire("/a#part", { hashChange: true }).intercepted, false);
    assert.equal(requests.length, 0);
});

test("the app's own pushState and replaceState load nothing", async () => {
    await open("/a");
    assert.equal(fire("/a?tab=2", { sameDocument: true }).intercepted, false);
    assert.equal(fire("/a?tab=3", { type: "replace", sameDocument: true }).intercepted, false);
    assert.equal(fire("/a?tab=3#part", { hashChange: true }).intercepted, false);
    assert.equal(requests.length, 0);
    // Back over them does, as the page may show something else by now.
    assert.equal(fire("/a", { type: "traverse", sameDocument: true }).intercepted, true);
});

for (const [name, path, event] of [
    ["a fragment click", "/b#part", { hashChange: true, sameDocument: true }],
    ["replaceState", "/b?q=1", { type: "replace", sameDocument: true }],
    ["a second click", "/b", { type: "replace" }],
] as const) {
    test(`${name} while a page loads still ends on that page`, async () => {
        await open("/a");
        const first = fire("/b");
        const second = fire(path, event);
        assert.equal(second.intercepted, true);
        assert.equal(requests[0]!.signal.aborted, true);
        requests[1]!.reply({ body: swapTo("B") });
        await Promise.all([first.done, second.done]);
        assert.equal(main(), "B");
    });
}

test("the last of several clicks wins, whatever order the replies come in", async () => {
    await open("/a");
    const navs = ["/b", "/c", "/d"].map((path) => fire(path));
    for (const r of [...requests].reverse()) r.reply({ body: swapTo(r.path) });
    await Promise.all(navs.map((n) => n.done));
    assert.equal(main(), "/d");
});

test("a view transition that runs late does not undo a newer navigation", async () => {
    await open("/a");
    const updates: (() => void)[] = [];
    class Rule { navigation = "auto"; }
    Object.assign(globalThis, { CSSViewTransitionRule: Rule });
    Object.defineProperty(document, "styleSheets", { configurable: true, value: [{ cssRules: [new Rule()] }] });
    (document as any).startViewTransition = ({ update }: { update: () => void }) => ({
        ready: Promise.reject(new Error("skipped")),
        updateCallbackDone: new Promise<void>((done) => updates.push(() => (update(), done()))),
    });
    try {
        const first = fire("/b");
        requests[0]!.reply({ body: swapTo("B") });
        await settle();
        const second = fire("/c");
        requests[1]!.reply({ body: swapTo("C") });
        await settle();
        assert.equal(updates.length, 2);
        updates[1]!();
        updates[0]!();
        await Promise.all([first.done, second.done]);
        assert.equal(main(), "C");
    } finally {
        delete (document as any).startViewTransition;
        delete (document as any).styleSheets;
        delete (globalThis as any).CSSViewTransitionRule;
    }
});

test("a stylesheet that never loads only delays the swap", async (t) => {
    await open("/a");
    t.mock.timers.enable({ apis: ["setTimeout"] });
    const nav = fire("/b");
    requests[0]!.reply({ body: swapTo("B", `<link rel="stylesheet" id="hangs">`) });
    for (let i = 0; i < 50 && !document.getElementById("hangs"); i++) await new Promise(setImmediate);
    assert.equal(main(), "/a");
    t.mock.timers.tick(3000);
    await nav.done;
    assert.equal(main(), "B");
});

test("a streamed section goes into the new page, not a kept layout's of the same name", async () => {
    await open("/a");
    const section = `<!--start name="s0"-->LAYOUT<!--end-->`;
    const aside = document.createElement("aside");
    aside.innerHTML = section;
    document.body.prepend(aside);
    const nav = fire("/b");
    requests[0]!.reply({ body: swapTo(`<!--start name="s0"-->loading<!--end-->`) + `<template for="s0">PAGE</template><!---->` });
    await nav.done;
    assert.equal(aside.textContent, "LAYOUT");
    assert.equal(main(), "PAGE");
    aside.remove();
});

const press = (path: string) => {
    const a = document.createElement("a");
    a.setAttribute("href", path);
    document.body.append(a);
    a.dispatchEvent(new window.Event("pointerdown", { bubbles: true }));
    a.remove();
};

test("a click uses its prefetch and cancels the others", async () => {
    await open("/a");
    for (const path of ["/b", "/c", "/d"]) press(path);
    press("/b");
    assert.deepEqual(requests.map((r) => r.path), ["/b", "/c", "/d"]);
    const nav = fire("/c");
    assert.equal(requests.length, 3);
    assert.deepEqual(requests.map((r) => r.signal.aborted), [true, false, true]);
    requests[1]!.reply({ body: swapTo("C") });
    await nav.done;
    assert.equal(main(), "C");
});

test("prefetches leave connections free", async () => {
    await open("/a");
    for (let i = 0; i < 10; i++) press("/p" + i);
    assert.equal(requests.filter((r) => !r.signal.aborted).length, 4);
    fire("/a", { type: "traverse", sameDocument: true });
    assert.equal(requests.filter((r) => !r.signal.aborted).length, 1);
});

test("a redirect moves the URL and loads once", async () => {
    await open("/a");
    const replaceState = history.replaceState;
    let inner: ReturnType<typeof fire> | undefined;
    // As browsers do: it fires its own navigation and cancels the ongoing one.
    history.replaceState = (_state, _title, url) => void (inner = fire(new URL(url!).href.replace("http://localhost", ""), { type: "replace", sameDocument: true }));
    try {
        const nav = fire("/old#part");
        requests[0]!.reply({ body: swapTo("NEW"), redirected: true, url: "http://localhost/new" });
        await nav.done;
        await inner!.done;
        assert.equal(location.href, "http://localhost/new#part");
        assert.equal(main(), "NEW");
        assert.equal(requests.length, 1);
    } finally {
        history.replaceState = replaceState;
    }
});

test("falls back to a full load when the reply can't be applied", async () => {
    const reload = location.reload;
    let reloads = 0;
    Object.defineProperty(location, "reload", { configurable: true, value: () => void reloads++ });
    try {
        for (const reply of [
            { headers: { "content-type": "application/pdf" } },
            { body: `<template for="h"></template><template for="o99999999">x</template><!---->` },
            { body: "" },
        ]) {
            await open("/a");
            const nav = fire("/b");
            requests[0]!.reply(reply);
            await nav.done;
            assert.equal(main(), "/a");
        }
        assert.equal(reloads, 3);
        // One replaced by a newer navigation must not.
        await open("/a");
        const first = fire("/b"), second = fire("/c");
        requests[1]!.reply({ body: swapTo("C") });
        await Promise.all([first.done, second.done]);
        assert.equal(reloads, 3);
    } finally {
        Object.defineProperty(location, "reload", { configurable: true, value: reload });
    }
});
