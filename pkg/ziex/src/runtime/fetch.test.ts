import assert from "node:assert/strict";
import { describe, test } from "node:test";
import { performFetch, type AssetsFetcher } from "./fetch";
import { isCacheable } from "../app";

const req = (url: string, method = "GET") => ({ url, method, headersJson: "", body: undefined, timeoutMs: 0, redirect: 0 });
const text = (bytes: Uint8Array, headLen: number) => new TextDecoder().decode(bytes.subarray(headLen));

function assets(files: Record<string, string>): AssetsFetcher & { seen: string[] } {
    const seen: string[] = [];
    return {
        seen,
        async fetch(request) {
            const path = new URL(request.url).pathname;
            seen.push(path);
            return path in files ? new Response(files[path]) : new Response("missing", { status: 404 });
        },
    };
}

describe("fetches to the app's own origin", () => {
    test("are answered by the assets binding", async () => {
        const a = assets({ "/assets/icon.svg": "<svg/>" });
        const res = await performFetch(req("https://app.example/assets/icon.svg"), { origin: "https://app.example", assets: a });
        assert.equal(res.status, 200);
        assert.equal(text(res.bytes, res.headLen), "<svg/>");
        assert.deepEqual(a.seen, ["/assets/icon.svg"]);
    });

    test("other origins and non-GETs never reach it", async () => {
        const a = assets({ "/x": "x" });
        const local = { origin: "https://app.example", assets: a };
        const real = globalThis.fetch;
        const went: string[] = [];
        globalThis.fetch = (async (input: RequestInfo | URL) => {
            went.push(String(input));
            return new Response("net");
        }) as typeof fetch;
        try {
            await performFetch(req("https://other.example/x"), local);
            await performFetch(req("https://app.example/x", "POST"), local);
            // Not one of its files: out to the network as before.
            await performFetch(req("https://app.example/api/thing"), local);
        } finally {
            globalThis.fetch = real;
        }
        assert.deepEqual(a.seen, ["/api/thing"]);
        assert.deepEqual(went, ["https://other.example/x", "https://app.example/x", "https://app.example/api/thing"]);
    });
});

describe("isCacheable", () => {
    const res = (cc: string | null, init: ResponseInit = {}) => {
        const headers = new Headers(init.headers);
        if (cc !== null) headers.set("cache-control", cc);
        return new Response("", { ...init, headers });
    };

    test("public with a max-age", () => {
        assert.equal(isCacheable(res("public, max-age=600")), true);
        assert.equal(isCacheable(res("public, s-maxage=60")), true);
    });

    test("anything else isn't shared", () => {
        assert.equal(isCacheable(res(null)), false);
        assert.equal(isCacheable(res("max-age=600")), false);
        assert.equal(isCacheable(res("public")), false);
        assert.equal(isCacheable(res("public, max-age=0")), false);
        assert.equal(isCacheable(res("public, max-age=600, no-store")), false);
        assert.equal(isCacheable(res("private, max-age=600")), false);
        assert.equal(isCacheable(res("public, max-age=600", { status: 404 })), false);
        assert.equal(isCacheable(res("public, max-age=600", { headers: { "set-cookie": "a=1" } })), false);
    });
});
