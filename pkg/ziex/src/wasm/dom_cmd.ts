import { getMemoryView, readString } from "./core";
import { deref } from "./js";
import * as hydrate from "./hydrate";
import { TAG_NAMES } from "./generated/tags";
import { SVG_TAG_START_INDEX, CUSTOM_TAG_INDEX } from "./generated/tag_indices";
import {
    DOM_CMD_HEADER_SIZE,
    DOM_CMD_RECORD_SIZE,
    DomOp_CreateElement,
    DomOp_CreateText,
    DomOp_MarkerInsert,
    DomOp_SetAttr,
    DomOp_SetProp,
    DomOp_RemoveAttr,
    DomOp_SetNodeValue,
    DomOp_SetInnerHtml,
    DomOp_AppendChild,
    DomOp_InsertBefore,
    DomOp_RemoveChild,
    DomOp_ReplaceChild,
    DomOp_ClearChildren,
    DomOp_Listen,
    DomOp_Unlisten,
    DomOp_ClaimElement,
    DomOp_ClaimText,
    DomOp_HydrateEnter,
    DomOp_HydrateRange,
    DomOp_HydrateExit,
    DOM_CMD_FLAG_MORE,
} from "./constants";

export type DomFlushContext = {
    domNodes: Map<number, Node>;
    cleanupDomNodes: (node: Node) => void;
    /** Delegate an event to a node (its DOM name and flags ride along) / drop all of a node's. */
    listen: (id: number, eventTypeId: number, namePtr: number, nameLen: number, flags: number) => void;
    unlisten: (id: number) => void;
};

/** Survives a render's batches: nodes may only connect in a later one. */
const afterConnect: AfterConnectJob[] = [];

/** IDL boolean properties assigned via DomOp_SetProp. */
const BOOL_PROPS = new Set([
    "checked",
    "selected",
    "muted",
    "defaultChecked",
    "indeterminate",
]);

/** Work that must run only after the element is in the document. */
type AfterConnectKind = "focus";
type AfterConnectJob = {
    el: HTMLElement;
    kind: AfterConnectKind;
};

function enqueueAfterConnect(queue: AfterConnectJob[], el: HTMLElement, kind: AfterConnectKind): void {
    // Dedupe per element+kind within one flush
    for (let i = 0; i < queue.length; i++) {
        const job = queue[i]!;
        if (job.el === el && job.kind === kind) return;
    }
    queue.push({ el, kind });
}

function runAfterConnect(queue: AfterConnectJob[]): void {
    for (let i = 0; i < queue.length; i++) {
        const job = queue[i]!;
        if (!job.el.isConnected) continue;
        switch (job.kind) {
            case "focus": {
                if (typeof job.el.focus !== "function") break;
                try {
                    job.el.focus({ preventScroll: true });
                } catch {
                    job.el.focus();
                }
                break;
            }
        }
    }
}

function assignProp(el: any, name: string, val: string): void {
    if (BOOL_PROPS.has(name)) {
        const on = val !== "false";
        el[name] = on;
        // Fresh checkbox/radio: mirror parse-time checked so UI + reset() agree.
        if (name === "defaultChecked" && "checked" in el) {
            el.checked = on;
        }
        return;
    }
    if (name === "defaultValue") {
        el.defaultValue = val;
        // Fresh controls: mirror parse-time `value="…"` so the field shows text
        // and form.reset() still restores this default.
        if (typeof el.value === "string" && (el.value === "" || el.value === el.defaultValue)) {
            el.value = val;
        }
        return;
    }
    el[name] = val;
}

function tagNameOf(tagId: number, namePtr: number, nameLen: number): string {
    return tagId === CUSTOM_TAG_INDEX ? readString(namePtr, nameLen) : TAG_NAMES[tagId]!;
}

function createElement(tagId: number, tagName: string): Element {
    return tagId >= SVG_TAG_START_INDEX && tagId !== CUSTOM_TAG_INDEX
        ? document.createElementNS("http://www.w3.org/2000/svg", tagName)
        : document.createElement(tagName);
}

function register(domNodes: Map<number, Node>, id: number, node: Node): void {
    (node as any).__zx$ref = id;
    domNodes.set(id, node);
}

/** Apply a DomCmd buffer written at `ptr` with byte length `len`. */
export function flushDomCmds(ptr: number, len: number, ctx: DomFlushContext): void {
    const start = ptr >>> 0;
    const length = len >>> 0;
    if (length < DOM_CMD_HEADER_SIZE) return;

    const mem = getMemoryView();
    if (start + length > mem.byteLength) return;

    // Read records via a DataView over the command region only.
    const view = new DataView(mem.buffer, mem.byteOffset + start, length);
    const count = view.getUint32(0, true);
    const more = (view.getUint32(4, true) & DOM_CMD_FLAG_MORE) !== 0;
    const recordsBytes = count * DOM_CMD_RECORD_SIZE;
    if (DOM_CMD_HEADER_SIZE + recordsBytes > length) return;

    const { domNodes, cleanupDomNodes, listen, unlisten } = ctx;

    for (let i = 0; i < count; i++) {
        const off = DOM_CMD_HEADER_SIZE + i * DOM_CMD_RECORD_SIZE;
        const op = view.getUint8(off);
        const p0 = view.getUint32(off + 4, true);
        const p1 = view.getUint32(off + 8, true);
        const p2 = view.getUint32(off + 12, true);
        const p3 = view.getUint32(off + 16, true);
        const p4 = view.getUint32(off + 20, true);

        switch (op) {
            case DomOp_CreateElement:
                register(domNodes, p1, createElement(p0, tagNameOf(p0, p2, p3)));
                break;
            case DomOp_CreateText:
                register(domNodes, p2, document.createTextNode(readString(p0, p1)));
                break;
            case DomOp_ClaimElement: {
                const tagName = tagNameOf(p0, p2, p3);
                register(domNodes, p1, hydrate.claimElement(tagName, () => createElement(p0, tagName)));
                break;
            }
            case DomOp_ClaimText: {
                const text = readString(p0, p1);
                register(domNodes, p2, hydrate.claimText(text, () => document.createTextNode(text)));
                break;
            }
            case DomOp_HydrateEnter:
                hydrate.enter(domNodes.get(p0)!);
                break;
            case DomOp_HydrateRange:
                hydrate.enterRange(deref(p0) as Node, deref(p1) as Node);
                break;
            case DomOp_HydrateExit:
                hydrate.exit();
                break;
            case DomOp_MarkerInsert: {
                const child = domNodes.get(p0);
                const end = deref(p1) as ChildNode | null | undefined;
                if (!child || !end?.parentNode) break;
                end.parentNode.insertBefore(child, end);
                break;
            }
            case DomOp_SetAttr: {
                const el = domNodes.get(p0) as HTMLElement | undefined;
                if (!el) break;
                const name = readString(p1, p2);
                const val = readString(p3, p4);
                // Server HTML already has it; rewriting can reload e.g. an iframe `src`.
                if (hydrate.hydrating() && el.getAttribute(name) === val) break;
                el.setAttribute(name, val);
                // Parse-time-only activation: queue until node is connected.
                if (name === "autofocus") {
                    enqueueAfterConnect(afterConnect, el, "focus");
                }
                break;
            }
            case DomOp_SetProp: {
                const el = domNodes.get(p0) as any;
                if (el) assignProp(el, readString(p1, p2), readString(p3, p4));
                break;
            }
            case DomOp_RemoveAttr: {
                (domNodes.get(p0) as Element | undefined)
                    ?.removeAttribute(readString(p1, p2));
                break;
            }
            case DomOp_SetNodeValue: {
                const node = domNodes.get(p0);
                if (node) node.nodeValue = readString(p1, p2);
                break;
            }
            case DomOp_SetInnerHtml: {
                const el = domNodes.get(p0) as Element | undefined;
                if (!el) break;
                const html = readString(p1, p2);
                if (!hydrate.hydrating() || el.innerHTML !== html) el.innerHTML = html;
                break;
            }
            case DomOp_AppendChild: {
                const parent = domNodes.get(p0);
                const child = domNodes.get(p1);
                if (parent && child) parent.appendChild(child);
                break;
            }
            case DomOp_InsertBefore: {
                const parent = domNodes.get(p0);
                const child = domNodes.get(p1);
                const refNode = domNodes.get(p2) ?? null;
                if (parent && child) parent.insertBefore(child, refNode);
                break;
            }
            case DomOp_RemoveChild: {
                const parent = domNodes.get(p0);
                const child = domNodes.get(p1);
                if (parent && child) {
                    parent.removeChild(child);
                    cleanupDomNodes(child);
                }
                break;
            }
            case DomOp_ReplaceChild: {
                const parent = domNodes.get(p0);
                const newChild = domNodes.get(p1);
                const oldChild = domNodes.get(p2);
                if (parent && newChild && oldChild) {
                    parent.replaceChild(newChild, oldChild);
                    cleanupDomNodes(oldChild);
                }
                break;
            }
            case DomOp_ClearChildren: {
                const parent = domNodes.get(p0);
                if (!parent) break;
                for (let c = parent.firstChild; c !== null; c = c.nextSibling) cleanupDomNodes(c);
                parent.textContent = "";
                break;
            }
            case DomOp_Listen:
                listen(p0, p1, p2, p3, p4);
                break;
            case DomOp_Unlisten:
                unlisten(p0);
                break;
            default:
                break;
        }
    }

    if (more) return;
    runAfterConnect(afterConnect);
    afterConnect.length = 0;
}
