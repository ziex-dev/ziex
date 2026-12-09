// Steady interactions must not grow wasm memory: each test warms up, then repeats
// and expects the page count to stay put. (Wasm memory never shrinks, so any leak shows.)
import assert from "node:assert/strict";
import { test } from "node:test";
import { island, mount, type Page } from "./harness.ts";

async function steady(page: Page, warmup: number, rounds: number, step: () => void | Promise<void>) {
    for (let i = 0; i < warmup; i++) await step();
    const before = page.pages();
    for (let i = 0; i < rounds; i++) await step();
    assert.equal(page.pages(), before, `grew ${page.pages() - before} pages over ${rounds} rounds`);
}

test("memory > re-rendering a counter", async () => {
    const page = await mount(`<section id="first">${island("counter")}</section>`);
    await steady(page, 20, 2000, async () => {
        page.click("#first button");
        await page.settle();
    });
});

// Events in one task enter wasm back to back (#237: each took a 1 MiB stack).
// Warmed up one event at a time: a burst may not need more memory than that.
test("memory > bursts of events in one task", async () => {
    const page = await mount(`<section id="first">${island("counter")}</section>`);
    for (let i = 0; i < 20; i++) {
        page.click("#first button");
        await page.settle();
    }
    const before = page.pages();
    for (let i = 0; i < 20; i++) {
        page.click("#first button", 100);
        await page.settle();
    }
    assert.equal(page.pages(), before, `grew ${page.pages() - before} pages`);
    assert.equal(page.text("#first output"), String(20 + 20 * 100));
});

test("memory > creating and clearing 1,000 rows", async () => {
    const page = await mount(island("rows"));
    await steady(page, 3, 30, async () => {
        page.click("#run");
        await page.settle();
        page.click("#clear");
        await page.settle();
    });
});

// Each update lengthens labels, so every round starts from fresh rows.
test("memory > replacing, updating, swapping and selecting rows", async () => {
    const page = await mount(island("rows"));
    let n = 0;
    await steady(page, 3, 50, async () => {
        page.click("#run");
        page.click("#update");
        page.click("#swaprows");
        (page.document.querySelectorAll("tbody .label")[n++ % 1000] as HTMLElement).click();
        await page.settle();
    });
});

test("memory > mounting and unmounting stateful children", {
    todo: "a render that creates pointer-typed state pins its whole arena (`RenderArenas.pinCurrent`)",
}, async () => {
    const page = await mount(island("toggle"));
    await steady(page, 4, 200, async () => {
        page.click("#toggle");
        await page.settle();
    });
});
