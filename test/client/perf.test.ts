// js-framework-benchmark operations on the keyed table, timed end to end: event,
// render, diff and the DOM commands applied to happy-dom. Budgets only catch large
// regressions; the printed times are the signal.
import assert from "node:assert/strict";
import { test } from "node:test";
import { island, mount, perf, time } from "./harness.ts";

const page = await mount(island("rows"));
const rows = () => page.document.querySelectorAll("tbody tr").length;
const click = async (id: string) => {
    page.click(id);
    await page.settle();
};

// Budgets are ~7x local times (M-series, ReleaseSmall).
const cases: { name: string; budget: number; setup: () => Promise<void>; run: () => Promise<void>; rows: number }[] = [
    { name: "create 1,000 rows", budget: 300, setup: () => click("#clear"), run: () => click("#run"), rows: 1000 },
    { name: "replace 1,000 rows", budget: 300, setup: () => click("#run"), run: () => click("#run"), rows: 1000 },
    { name: "update every 10th row", budget: 100, setup: () => click("#run"), run: () => click("#update"), rows: 1000 },
    { name: "swap rows", budget: 100, setup: () => click("#run"), run: () => click("#swaprows"), rows: 1000 },
    { name: "clear 1,000 rows", budget: 150, setup: () => click("#run"), run: () => click("#clear"), rows: 0 },
    { name: "append 1,000 rows to 1,000", budget: 400, setup: () => click("#run"), run: () => click("#add"), rows: 2000 },
    { name: "create 10,000 rows", budget: 3000, setup: () => click("#clear"), run: () => click("#runlots"), rows: 10_000 },
];

for (const c of cases) {
    test(`perf > ${c.name}`, async () => {
        const ms = await time(5, c.setup, c.run);
        perf(`client > ${c.name} > ${ms.toFixed(2)}ms`);
        assert.equal(rows(), c.rows);
        assert.ok(ms < c.budget, `${ms.toFixed(2)}ms over the ${c.budget}ms budget`);
    });
}
