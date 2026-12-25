import assert from "node:assert/strict";
import { test } from "node:test";
import { island, mount } from "./harness.ts";

const counters = `<section id="first">${island("counter")}</section><section id="second">${island("counter")}</section>`;

test("hydrate > adopts the server's nodes", async () => {
    // What the server renders for `<Counter @client />`.
    const ssr = island("counter", `<div><button type="button">Increment</button><output>0</output></div>`);
    const page = await mount(ssr, (doc) => {
        (doc.querySelector("button") as any).__server = true;
    });
    assert.equal((page.$("button") as any).__server, true);
    assert.equal(page.document.querySelectorAll("button").length, 1);
    page.click("button");
    await page.settle();
    assert.equal(page.text("output"), "1");
});

test("hydrate > islands keep their own state", async () => {
    const page = await mount(counters);
    page.click("#first button", 3);
    page.click("#second button");
    await page.settle();
    assert.equal(page.text("#first output"), "3");
    assert.equal(page.text("#second output"), "1");
});

test("hydrate > a swap mounts the islands that arrived, once", async () => {
    await mount(counters);
    const page = await mount(counters);
    page.$("#second").innerHTML = "";
    page.document.body.insertAdjacentHTML("beforeend", `<section id="third">${island("rows")}</section>`);
    page.document.dispatchEvent(new Event("zx:swap"));
    await page.settle();
    assert.equal(page.document.querySelectorAll("#third button").length > 0, true);
    page.click("#first button");
    await page.settle();
    assert.equal(page.text("#first output"), "1");
});

test("hydrate > keyed rows: create, update, swap, select, remove", async () => {
    const page = await mount(island("rows"));
    const rows = () => [...page.document.querySelectorAll("tbody tr")];
    const id = (tr: Element) => tr.querySelector(".id")!.textContent;

    page.click("#run");
    await page.settle();
    assert.equal(rows().length, 1000);

    page.click("#update");
    await page.settle();
    assert.match(rows()[0].querySelector(".label")!.textContent!, / !!!$/);
    assert.doesNotMatch(rows()[1].querySelector(".label")!.textContent!, / !!!$/);

    const [second, last] = [rows()[1], rows()[998]];
    page.click("#swaprows");
    await page.settle();
    // Keyed: the same nodes move.
    assert.equal(rows()[1], last);
    assert.equal(rows()[998], second);

    (rows()[5].querySelector(".label") as HTMLElement).click();
    await page.settle();
    assert.equal(rows()[5].className, "danger");

    const removed = id(rows()[0]);
    (rows()[0].querySelector(".remove") as HTMLElement).click();
    await page.settle();
    assert.equal(rows().length, 999);
    assert.notEqual(id(rows()[0]), removed);

    page.click("#clear");
    await page.settle();
    assert.equal(rows().length, 0);
});
