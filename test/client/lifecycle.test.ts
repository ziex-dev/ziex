// `hooks.once` and `hooks.cleanup`.
import assert from "node:assert/strict";
import { test } from "node:test";
import { island, mount } from "./harness.ts";

test("lifecycle > once runs after the first render, cleanup last to first", async () => {
    const page = await mount(island("lifecycle"));
    const click = async (id: string) => {
        page.click(id);
        await page.settle();
    };
    await click("#show");
    assert.equal(page.text("output"), "v1;again;");
    await click("#bump");
    assert.equal(page.text("output"), "v1;again;");
    // The first cleanup has the latest render's argument.
    await click("#show");
    assert.equal(page.text("output"), "v1;again;last;v2;");
    // A new instance starts over.
    await click("#show");
    assert.equal(page.text("output"), "v1;again;last;v2;v2;again;");
});
