/**
 * The preview is a `srcdoc` iframe, so the app's own requests (`fetch`, as server actions
 * and events use; links; form posts) would go to the real site. `install` sends them to
 * the playground page instead, which answers with the app's server (see page.zx).
 */

/** A request; `headers` are `Name: value` lines. */
export type Target = { path: string; method: string; headers: string; body: Uint8Array | null };

export type Served = { status: number; headers: string; body: Uint8Array };

/**
 * Set by the page (`PlaygroundHooks`): `serve` answers a request through `reply`,
 * `navigate` opens one in the preview, `log` puts a line of the app's client logs in the Terminal.
 */
type Hooks = {
    serve(target: Target, reply: (served: Served) => void): void;
    navigate(target: Target): void;
    log(level: string, text: string): void;
};

const hooks = (): Hooks => (globalThis as unknown as { PlaygroundHooks: Hooks }).PlaygroundHooks;

// The path of the page in the preview, for requests to `""` (the current page).
let currentPath = "/";

function setPath(path: string): void {
    currentPath = path;
}

/** Called by `bridge.js` in the preview, before the app's scripts run. */
function install(win: Window & typeof globalThis): void {
    const realFetch = win.fetch.bind(win);

    // The app's console (ziex's client logs land there) also goes to the Terminal,
    // with the level names server logs use.
    const levels = { error: "error", warn: "warning", info: "info", log: "info", debug: "debug" } as const;
    for (const [method, level] of Object.entries(levels) as [keyof typeof levels, string][]) {
        const original = win.console[method].bind(win.console);
        win.console[method] = (...args: unknown[]) => {
            original(...args);
            hooks().log(level, args.map(show).join(" "));
        };
    }

    // The app's own URL, or null for anything else: other sites, the playground's assets,
    // and `blob:` URLs (the client wasm), whose origin is the page's too.
    const local = (raw: string): URL | null => {
        if (raw === "" || raw.startsWith("about:")) return new URL(currentPath, location.origin);
        const url = new URL(raw, new URL(currentPath, location.origin));
        if (url.protocol !== "http:" && url.protocol !== "https:") return null;
        return url.origin === location.origin && !url.pathname.startsWith("/assets/") ? url : null;
    };

    win.fetch = async (input: RequestInfo | URL, init?: RequestInit): Promise<Response> => {
        const isRequest = input instanceof win.Request;
        const url = local(isRequest ? (input as Request).url : String(input));
        if (!url) return realFetch(input, init);
        const req = isRequest ? (input as Request) : new win.Request(url, init);
        const target = await targetOf(url, req);
        const served = await new Promise<Served>((reply) => hooks().serve(target, reply));
        const status = served.status >= 200 && served.status <= 599 ? served.status : 200;
        const empty = status === 204 || status === 205 || status === 304;
        return new win.Response(empty ? null : served.body, { status, headers: parseHeaders(served.headers) });
    };

    // On window, so the app's own handlers (delegated on the body) run first.
    win.addEventListener("click", (e) => {
        if (e.defaultPrevented || e.button !== 0 || e.metaKey || e.ctrlKey || e.shiftKey || e.altKey) return;
        const link = e.target instanceof win.Element ? e.target.closest("a[href]") : null;
        if (!link || (link.getAttribute("target") ?? "_self") !== "_self" || link.hasAttribute("download")) return;
        const href = link.getAttribute("href") ?? "";
        const url = href.startsWith("#") ? null : local(href);
        if (!url) return;
        e.preventDefault();
        navigate({ path: url.pathname + url.search, method: "GET", headers: "", body: null });
    });

    win.addEventListener("submit", async (e) => {
        if (e.defaultPrevented) return;
        const form = e.target as HTMLFormElement;
        const submitter = (e as SubmitEvent).submitter;
        const url = local(submitter?.getAttribute("formaction") ?? form.getAttribute("action") ?? "");
        if (!url) return;
        e.preventDefault();
        const method = (submitter?.getAttribute("formmethod") ?? form.getAttribute("method") ?? "GET").toUpperCase();
        const data = new win.FormData(form, submitter);
        const params = new win.URLSearchParams(data as unknown as Record<string, string>);
        if (method === "GET") {
            url.search = params.toString();
            return navigate({ path: url.pathname + url.search, method, headers: "", body: null });
        }
        const multipart = (form.getAttribute("enctype") ?? "").toLowerCase() === "multipart/form-data";
        navigate(await targetOf(url, new win.Request(url, { method, body: multipart ? data : params })));
    });
}

function navigate(target: Target): void {
    hooks().navigate(target);
}

async function targetOf(url: URL, req: Request): Promise<Target> {
    const hasBody = req.method !== "GET" && req.method !== "HEAD";
    return {
        path: url.pathname + url.search,
        method: req.method,
        headers: [...req.headers].map(([name, value]) => `${name}: ${value}`).join("\n"),
        body: hasBody ? new Uint8Array(await req.arrayBuffer()) : null,
    };
}

function show(value: unknown): string {
    if (typeof value === "string") return value;
    if (value instanceof Error) return value.stack ?? String(value);
    try {
        return JSON.stringify(value) ?? String(value);
    } catch {
        return String(value);
    }
}

function parseHeaders(text: string): [string, string][] {
    return text.split("\n").flatMap((line): [string, string][] => {
        const i = line.indexOf(":");
        return i > 0 ? [[line.slice(0, i).trim(), line.slice(i + 1).trim()]] : [];
    });
}

(globalThis as { PlaygroundPreview?: unknown }).PlaygroundPreview = { setPath, install };
