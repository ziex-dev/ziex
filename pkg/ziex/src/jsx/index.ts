/**
 * EXPERIMENTAL: mounts the JSX components used in `.zx` files with any library.
 *
 * `zx.client.jsx("Counter", Props)` renders a bare `<jsx-counter>`. When its island hydrates,
 * the wasm leaves the props on `globalThis` and sets their key as the element's `jsxProps`.
 */

export type Props = Record<string, unknown>;

/** The components by name, e.g. `import * as components from "./components"`. */
export type Components = Record<string, any>;

/** One mounted component. `render` runs again whenever the island renders. */
export type Root = {
    render(component: any, props: Props): void;
    unmount(): void;
};

export function define(components: Components, createRoot: (element: HTMLElement) => Root): void {
    const tags: string[] = [];
    for (const [name, component] of Object.entries(components)) {
        const tag = `jsx-${name.toLowerCase()}`;
        // Client navigation may run the page's script again.
        if (customElements.get(tag)) continue;
        customElements.define(tag, island(component, createRoot));
        tags.push(tag);
    }
    if (tags.length === 0) return;
    // No box of their own, without a style attribute on each.
    const sheet = new CSSStyleSheet();
    sheet.replaceSync(`${tags.join()}{display:contents}`);
    document.adoptedStyleSheets = [...document.adoptedStyleSheets, sheet];
}

// Nested objects and arrays are new each time, so those always count as changed.
function same(a: Props, b: Props): boolean {
    const keys = Object.keys(b);
    return keys.length === Object.keys(a).length && keys.every((key) => Object.hasOwn(a, key) && Object.is(a[key], b[key]));
}

const island = (component: any, createRoot: (element: HTMLElement) => Root) =>
    class extends HTMLElement {
        #props: Props | null = null;
        #root: Root | null = null;
        #queued = false;

        set jsxProps(key: string) {
            const props = (globalThis as any)[key];
            delete (globalThis as any)[key];
            // The island around it renders for its own reasons too.
            if (this.#props && same(this.#props, props)) return;
            this.#props = props;
            this.#update();
        }

        connectedCallback() {
            // Set before this class was defined, it hides the setter.
            if (Object.hasOwn(this, "jsxProps")) {
                const key = (this as any).jsxProps;
                delete (this as any).jsxProps;
                this.jsxProps = key;
            }
            this.#update();
        }

        disconnectedCallback() {
            this.#update();
        }

        // Once, after the current DOM changes: the wasm is still hydrating around this
        // element, and a move disconnects and connects it again.
        #update() {
            if (this.#queued) return;
            this.#queued = true;
            queueMicrotask(() => {
                this.#queued = false;
                if (!this.isConnected) {
                    this.#root?.unmount();
                    this.#root = null;
                } else if (this.#props) {
                    this.#root ??= createRoot(this);
                    this.#root.render(component, this.#props);
                }
            });
        }
    };
