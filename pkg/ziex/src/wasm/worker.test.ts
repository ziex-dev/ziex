import assert from "node:assert/strict";
import { test } from "node:test";
import { hasJspi } from "../runtime/jspi.ts";
import { createWorkerHandlers } from "./worker.ts";

type Link = { href: string; dataset: Record<string, string> };

// What each Worker was started from.
const entries: string[] = [];

function setup(links: Link[]): string[] {
    const started: string[] = [];
    entries.length = 0;
    const g = globalThis as any;
    g.location = new URL("https://site.test/page");
    g.document = { querySelectorAll: () => links };
    g.Worker = class {
        constructor(url: string) {
            entries.push(url);
        }
        postMessage(message: { init?: string }) {
            if (message.init) started.push(message.init);
        }
        terminate() {}
    };
    return started;
}

const allocRef = [null] as any;
const noMemory = () => { throw new Error("no memory yet"); };

test("worker > preload links start one worker per URL, before the wasm has memory", () => {
    const started = setup([
        { href: "https://site.test/a.wasm", dataset: { calls: "post" } },
        { href: "https://site.test/a.wasm", dataset: { calls: "post" } },
        { href: "https://site.test/b.wasm", dataset: { calls: "post" } },
    ]);
    const workers = createWorkerHandlers(noMemory, allocRef, "https://site.test/app.js");
    workers.startPreloaded();
    workers.startPreloaded();
    assert.deepEqual(started, ["https://site.test/a.wasm", "https://site.test/b.wasm"]);
    workers.dispose();
});

test("worker > a waiting worker starts only where JSPI lets the page call it", () => {
    const started = setup([{ href: "https://site.test/wait.wasm", dataset: {} }]);
    const workers = createWorkerHandlers(noMemory, allocRef, "https://site.test/app.js");
    workers.startPreloaded();
    assert.equal(started.length, hasJspi ? 1 : 0);
    workers.dispose();
});

test("worker > only a script from another origin starts from a blob", () => {
    const link = { href: "https://site.test/a.wasm", dataset: { calls: "post" } };
    for (const [script, blob] of [["https://site.test/app.js", false], ["chrome-extension://id/app.js", false], ["https://cdn.test/app.js", true]] as const) {
        setup([link]);
        const workers = createWorkerHandlers(noMemory, allocRef, script);
        workers.startPreloaded();
        assert.equal(entries.length, 1);
        assert.equal(entries[0].startsWith("blob:"), blob);
        if (!blob) assert.equal(entries[0], script);
        workers.dispose();
    }
});
