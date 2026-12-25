import assert from "node:assert/strict";
import { test } from "node:test";
import { define } from "./index";

// Just the DOM surface index.ts uses.
class FakeElement {
    isConnected = false;
}
const registry = new Map<string, any>();
Object.assign(globalThis, {
    document: { adoptedStyleSheets: [] },
    CSSStyleSheet: class { replaceSync() {} },
    HTMLElement: FakeElement,
    customElements: { get: (tag: string) => registry.get(tag), define: (tag: string, c: any) => registry.set(tag, c) },
});

const log: unknown[] = [];
const Counter = () => null;
const createRoot = () => ({
    render: (component: any, props: any) => void log.push([component, props]),
    unmount: () => void log.push("unmount"),
});
const settle = async () => {
    await new Promise((done) => setTimeout(done));
    return log.splice(0);
};
const pass = (el: any, key: string, props: object) => {
    (globalThis as any)[key] = props;
    el.jsxProps = key;
};

test("mounts once it has props, updates, survives a move and unmounts", async () => {
    define({ Counter }, createRoot);
    define({ Counter }, createRoot); // a second run is ignored

    const el = new (registry.get("jsx-counter"))();
    el.isConnected = true;
    el.connectedCallback();
    assert.deepEqual(await settle(), []);

    pass(el, "a", { initial: 3 });
    assert.deepEqual(log, []); // not while the wasm is still hydrating
    assert.deepEqual(await settle(), [[Counter, { initial: 3 }]]);
    assert.ok(!("a" in globalThis));

    pass(el, "b", { initial: 4 });
    assert.deepEqual(await settle(), [[Counter, { initial: 4 }]]);

    el.disconnectedCallback();
    el.connectedCallback();
    assert.ok(!(await settle()).includes("unmount"));

    el.isConnected = false;
    el.disconnectedCallback();
    assert.deepEqual(await settle(), ["unmount"]);
});

test("takes props set before the bundle defined the element", async () => {
    const el = new (registry.get("jsx-counter"))();
    (globalThis as any).c = { initial: 5 };
    Object.defineProperty(el, "jsxProps", { value: "c", configurable: true, writable: true });
    el.isConnected = true;
    el.connectedCallback();
    assert.deepEqual(await settle(), [[Counter, { initial: 5 }]]);
});
