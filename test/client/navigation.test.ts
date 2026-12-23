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
