// DOM nodes by vnode id, and the events delegated from them.
import { ref, unref } from "./js";
import type { ZxBridge } from "./index";

/** JS-side DOM node registry: vnode_id → Node. Number keys avoid BigInt allocs. */
export const domNodes = new Map<number, Node>();

// Delegated events, by `u8` id: wasm sends each one's DOM name and flags (`delegation.zig`) with its listens.
const F_HIGH_FREQ = 1, F_CAPTURE = 2, F_PASSIVE = 4;
const EVENT_WORDS = 256 / 32;
const eventNames: string[] = [];
const eventFlags = new Uint8Array(256);
const HIGH_FREQ_WORDS = new Uint32Array(EVENT_WORDS);

export function defineEvent(id: number, name: () => string, flags: number): void {
    if (eventNames[id] !== undefined) return;
    eventNames[id] = name();
    eventFlags[id] = flags;
    if (flags & F_HIGH_FREQ) HIGH_FREQ_WORDS[id >>> 5]! |= 1 << (id & 31);
}

/** Bitset per vnode: which event types have a handler. */
const eventHandlersPresent = new Map<number, Uint32Array>();
/** Vnodes with a handler, per event type. */
const handlerCounts = new Uint32Array(256);

/** Uncount the handlers in `set`; detach high-freq listeners no vnode needs any more. */
function releaseHandlers(set: Uint32Array): void {
    for (let w = 0; w < EVENT_WORDS; w++) {
        for (let bits = set[w]!; bits !== 0; bits &= bits - 1) {
            const id = w * 32 + 31 - Math.clz32(bits & -bits);
            if (--handlerCounts[id]! === 0 && (HIGH_FREQ_WORDS[w]! & (1 << (id & 31)))) detachListener(id);
        }
    }
}

export function addHandler(id: number, eventTypeId: number): void {
    let present = eventHandlersPresent.get(id);
    if (!present) eventHandlersPresent.set(id, present = new Uint32Array(EVENT_WORDS));
    const bit = 1 << (eventTypeId & 31);
    if (present[eventTypeId >>> 5]! & bit) return;
    present[eventTypeId >>> 5]! |= bit;
    handlerCounts[eventTypeId]!++;
    ensureDelegatedListener(eventTypeId);
}

function hasHandler(id: number, eventTypeId: number): boolean {
    const present = eventHandlersPresent.get(id);
    return present !== undefined && (present[eventTypeId >>> 5]! & (1 << (eventTypeId & 31))) !== 0;
}

export function removeHandlers(id: number): void {
    const present = eventHandlersPresent.get(id);
    if (!present) return;
    eventHandlersPresent.delete(id);
    releaseHandlers(present);
}

export function resetHandlers(): void {
    eventHandlersPresent.clear();
    handlerCounts.fill(0);
}

/** Remove a detached DOM subtree from domNodes + handler bitsets */
export function cleanupDomNodes(node: Node): void {
    // Pre-order walk via sibling links: no stack array or NodeList access.
    let n: Node | null = node;
    while (n !== null) {
        const ref = (n as any).__zx$ref;
        if (typeof ref === "number") {
            removeHandlers(ref);
            domNodes.delete(ref);
        }
        if (n.firstChild !== null) {
            n = n.firstChild;
            continue;
        }
        while (n !== node && n!.nextSibling === null) n = n!.parentNode;
        n = n === node ? null : n!.nextSibling;
    }
}

type DelegatedListenerState = {
    root: Element;
    bridge: ZxBridge;
    attached: Map<number, { listener: EventListener; options: AddEventListenerOptions }>;
};

let delegationState: DelegatedListenerState | null = null;

function makeDelegatedListener(bridge: ZxBridge, eventTypeId: number, targetOnly: boolean): EventListener {
    return (event: Event) => {
        let eventRef: number | undefined;
        const pending: Promise<unknown>[] = [];
        let target = event.target as HTMLElement | null;
        while (target && target !== document.body) {
            const zxRef = (target as any).__zx$ref;
            if (typeof zxRef === "number" && hasHandler(zxRef, eventTypeId)) {
                if (eventRef === undefined) eventRef = ref(event);
                // `currentTarget` is the delegation root; handlers mean the element they're on.
                (event as { __zx_currentTarget?: Element }).__zx_currentTarget = target;
                const result = bridge.dispatchEvent(zxRef, eventTypeId, eventRef);
                if (result && typeof (result as Promise<unknown>).then === "function") {
                    pending.push(result as Promise<unknown>);
                }
                if (event.cancelBubble) break;
            }
            // Non-bubbling events fire separately on each element that wants them.
            if (targetOnly) break;
            target = target.parentElement;
        }
        if (eventRef !== undefined) {
            const handle = eventRef;
            if (pending.length > 0) {
                Promise.all(pending).finally(() => unref(handle));
            } else {
                unref(handle);
            }
        }
    };
}

function ensureDelegatedListener(eventTypeId: number): void {
    const state = delegationState;
    if (!state || state.attached.has(eventTypeId)) return;
    const domType = eventNames[eventTypeId];
    if (!domType) return;
    const flags = eventFlags[eventTypeId]!;
    const capture = (flags & F_CAPTURE) !== 0;
    const options: AddEventListenerOptions = { passive: (flags & F_PASSIVE) !== 0, capture };
    const listener = makeDelegatedListener(state.bridge, eventTypeId, capture);
    state.root.addEventListener(domType, listener, options);
    state.attached.set(eventTypeId, { listener, options });
}

function detachListener(eventTypeId: number): void {
    const entry = delegationState?.attached.get(eventTypeId);
    if (!entry) return;
    delegationState!.root.removeEventListener(eventNames[eventTypeId]!, entry.listener, entry.options);
    delegationState!.attached.delete(eventTypeId);
}

/** Initialize event delegation */
export function initEventDelegation(bridge: ZxBridge, rootSelector: string = 'body'): () => void {
    const root = document.querySelector(rootSelector);
    if (!root) return () => {};

    // Listeners attach on the first handler of each type (`addHandler`).
    delegationState = { root, bridge, attached: new Map() };

    return () => {
        if (!delegationState) return;
        for (const [eventTypeId, entry] of delegationState.attached) {
            const domType = eventNames[eventTypeId]!;
            delegationState.root.removeEventListener(domType, entry.listener, entry.options);
        }
        delegationState.attached.clear();
        delegationState = null;
    };
}
