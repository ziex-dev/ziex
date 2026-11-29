/**
 * Hydration: the first render of an island adopts its server-rendered nodes in
 * document order instead of building new ones. A node that doesn't match is
 * created in place and unclaimed server nodes are dropped, so the DOM always
 * ends up as the client render describes it.
 */

const ELEMENT_NODE = 1;
const TEXT_NODE = 3;

/** Server nodes of one parent, claimed front to back up to `end`. */
type Cursor = { parent: Node; next: Node | null; end: Node | null };

/** Survives a render's batches, like the render itself. */
const cursors: Cursor[] = [];

export function hydrating(): boolean {
    return cursors.length > 0;
}

/** Claim the nodes between an island's marker comments. */
export function enterRange(start: Node, end: Node): void {
    cursors.push({ parent: end.parentNode!, next: start.nextSibling, end });
}

/** Claim `parent`'s children. */
export function enter(parent: Node): void {
    cursors.push({ parent, next: parent.firstChild, end: null });
}

/** Drop the server nodes nothing claimed. */
export function exit(): void {
    const c = cursors.pop();
    if (!c) return;
    while (c.next !== null && c.next !== c.end) {
        const n = c.next;
        c.next = n.nextSibling;
        c.parent.removeChild(n);
    }
}

/** Element with `tag` at the cursor, or `create()` put in its place. */
export function claimElement(tag: string, create: () => Element): Element {
    return claim((n) => n.nodeType === ELEMENT_NODE && (n as Element).localName === tag, create) as Element;
}

/** Text node holding `text` at the cursor, or `create()` put in its place. */
export function claimText(text: string, create: () => Text): Text {
    const n = peek();
    // An empty text node never survives HTML parsing.
    if (text === "" || n?.nodeType !== TEXT_NODE) return claim(() => false, create) as Text;
    const t = n as Text;
    // SSR adjacent text vnodes reach the DOM merged into one node.
    if (t.data.length > text.length && t.data.startsWith(text)) t.splitText(text.length);
    else if (t.data !== text) t.data = text;
    return claim(() => true, create) as Text;
}

// The server adds this field for no-JS submits; the client tree has no vnode for it.
function isActionField(n: Node): boolean {
    return n.nodeType === ELEMENT_NODE && (n as Element).localName === "input" &&
        (n as Element).getAttribute("name") === "__$handler-id";
}

function peek(): Node | null {
    const c = cursors[cursors.length - 1]!;
    while (c.next !== null && c.next !== c.end && isActionField(c.next)) c.next = c.next.nextSibling;
    return c.next === c.end ? null : c.next;
}

function claim(matches: (n: Node) => boolean, create: () => Node): Node {
    const c = cursors[cursors.length - 1]!;
    const n = peek();
    if (n !== null && matches(n)) {
        c.next = n.nextSibling;
        return n;
    }
    const fresh = create();
    c.parent.insertBefore(fresh, n ?? c.end);
    return fresh;
}
