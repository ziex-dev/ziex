// JSX components inside a Ziex island, mounted through `ziex/jsx` with a root that logs.
import assert from "node:assert/strict";
import { test } from "node:test";
import { island, mount } from "./harness.ts";
import { define } from "../../pkg/ziex/src/jsx/index.ts";

const log: string[] = [];
const taken = () => log.splice(0);

test("jsx > a component in an island follows its state", async () => {
    define({ Live: "Live", Still: "Still" }, () => ({
        render: (name, props) => void log.push(`${name} ${JSON.stringify(props)}`),
        unmount: () => void log.push("unmount"),
    }));
    const page = await mount(island("jsx"));
    assert.deepEqual(taken(), ['Live {"count":0,"label":"now"}', 'Still {"label":"same"}']);
    const element = page.$("jsx-live");

    // Only what changed renders, once per task.
    page.click("button");
    await page.settle();
    assert.deepEqual(taken(), ['Live {"count":1,"label":"now"}']);
    page.click("button", 5);
    await page.settle();
    assert.deepEqual(taken(), ['Live {"count":6,"label":"now"}']);
    assert.equal(page.$("jsx-live"), element);

    page.click("button", 994);
    await page.settle();
    assert.deepEqual(taken(), ["unmount"]);
    assert.equal(page.document.querySelector("jsx-live"), null);
    assert.deepEqual(Object.keys(globalThis).filter((key) => key.startsWith("jsxProps")), []);
});
