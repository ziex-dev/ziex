import assert from "node:assert/strict";
import { test } from "node:test";
import * as hydrate from "./hydrate";

// Just the DOM surface hydrate.ts uses.
class FakeNode {
    parentNode: FakeNode | null = null;
    childNodes: FakeNode[] = [];
    nodeType: number;
    localName: string;
    data: string;
    attrs: Record<string, string>;
    constructor(nodeType: number, localName: string, data = "", attrs: Record<string, string> = {}) {
        this.nodeType = nodeType;
        this.localName = localName;
        this.data = data;
        this.attrs = attrs;
    }
    get firstChild(): FakeNode | null {
        return this.childNodes[0] ?? null;
    }
    get nextSibling(): FakeNode | null {
        const siblings = this.parentNode?.childNodes ?? [];
        return siblings[siblings.indexOf(this) + 1] ?? null;
    }
    getAttribute(name: string): string | null {
        return this.attrs[name] ?? null;
    }
    insertBefore(child: FakeNode, ref: FakeNode | null): FakeNode {
        child.parentNode?.removeChild(child);
        this.childNodes.splice(ref ? this.childNodes.indexOf(ref) : this.childNodes.length, 0, child);
        child.parentNode = this;
        return child;
    }
    removeChild(child: FakeNode): FakeNode {
        this.childNodes.splice(this.childNodes.indexOf(child), 1);
        child.parentNode = null;
        return child;
    }
    splitText(offset: number): FakeNode {
        const rest = text(this.data.slice(offset));
        this.data = this.data.slice(0, offset);
        return this.parentNode!.insertBefore(rest, this.nextSibling);
    }
}

function el(tag: string, children: FakeNode[] = [], attrs: Record<string, string> = {}): FakeNode {
    const node = new FakeNode(1, tag, "", attrs);
    for (const c of children) node.insertBefore(c, null);
    return node;
}
const text = (data: string) => new FakeNode(3, "", data);
const comment = (data: string) => new FakeNode(8, "", data);

/** Markup with `|` between adjacent text nodes. */
function html(node: FakeNode): string {
    return node.childNodes.map((c, i) => {
        if (c.nodeType === 3) return (node.childNodes[i - 1]?.nodeType === 3 ? "|" : "") + c.data;
        if (c.nodeType === 8) return `<!--${c.data}-->`;
        return `<${c.localName}>${html(c)}</${c.localName}>`;
    }).join("");
}

const claimEl = (tag: string) => hydrate.claimElement(tag, () => el(tag) as any) as unknown as FakeNode;
const claimText = (data: string) => hydrate.claimText(data, () => text(data) as any) as unknown as FakeNode;

/** `body` holding an island range around `ssr`. */
function island(...ssr: FakeNode[]) {
    const start = comment("$c");
    const end = comment("/$c");
    const body = el("body", [text("before"), start, ...ssr, end, text("after")]);
    hydrate.enterRange(start as any, end as any);
    return body;
}

function inside(node: FakeNode, f: () => void) {
    hydrate.enter(node as any);
    f();
    hydrate.exit();
}

test("adopts matching server nodes", () => {
    const button = el("button", [text("Go")]);
    const body = island(el("div", [button]));
    const div = claimEl("div");
    inside(div, () => {
        assert.equal(claimEl("button"), button);
        inside(button, () => claimText("Go"));
    });
    hydrate.exit();
    assert.equal(hydrate.hydrating(), false);
    assert.equal(html(body), "before<!--$c--><div><button>Go</button></div><!--/$c-->after");
});

test("splits adjacent text the server merged", () => {
    const ssr = text("Count: 42");
    const body = island(el("p", [ssr]));
    inside(claimEl("p"), () => {
        assert.equal(claimText("Count: "), ssr);
        assert.equal(claimText("42").data, "42");
    });
    hydrate.exit();
    assert.equal(html(body), "before<!--$c--><p>Count: |42</p><!--/$c-->after");
});

test("creates empty text, which parsing drops", () => {
    const ssr = text("x");
    const body = island(el("p", [ssr]));
    inside(claimEl("p"), () => {
        assert.notEqual(claimText(""), ssr);
        assert.equal(claimText("x"), ssr);
    });
    hydrate.exit();
    assert.equal(html(body), "before<!--$c--><p>|x</p><!--/$c-->after");
});

test("replaces mismatches and drops unclaimed nodes", () => {
    const body = island(el("div", [text("server")]), el("section"));
    const span = claimEl("span");
    inside(span, () => claimText("client"));
    hydrate.exit();
    assert.equal(span.childNodes[0]!.data, "client");
    assert.equal(html(body), "before<!--$c--><span>client</span><!--/$c-->after");
});

test("rewrites text that differs on the client", () => {
    const ssr = text("Hello");
    const body = island(ssr);
    assert.equal(claimText("Bye"), ssr);
    hydrate.exit();
    assert.equal(html(body), "before<!--$c-->Bye<!--/$c-->after");
});

test("skips and keeps the server action field", () => {
    const field = el("input", [], { type: "hidden", name: "__$handler-id" });
    const input = el("input", [], { name: "title" });
    const form = el("form", [field, input]);
    island(form);
    inside(claimEl("form"), () => assert.equal(claimEl("input"), input));
    hydrate.exit();
    assert.deepEqual(form.childNodes, [field, input]);
});
