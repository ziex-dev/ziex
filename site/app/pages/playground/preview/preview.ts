import type { FromApp, ToApp } from "../../../../../pkg/ziex/src/runtime/sandbox/protocol";
import { bytesIn, type Link } from "./link";
import { eventSourceIn, webSocketIn } from "./sockets";
import { workerIn } from "./worker";

/**
 * The preview is a `srcdoc` iframe, so the app's own requests (`fetch`, as server actions
 * and events use; WebSockets; links; form posts) would go to the real site. `install` sends
 * them to the app's server instead: navigations through the playground page (see page.zx),
 * the rest straight to the sandbox in the engine worker (`pkg/ziex/src/runtime/sandbox.ts`).
 */

/** A navigation; `headers` are `Name: value` lines. */
export type Target = { path: string; method: string; headers: string; body: Uint8Array | null };

/**
 * Set by the page (`PlaygroundHooks`): `navigate` opens a request in the preview, `log` puts a
 * line of the app's client logs in the Terminal, `serverLog` the server's, and `access` a
 * request it answered.
 */
type Hooks = {
    navigate(target: Target): void;
    log(level: string, text: string): void;
    serverLog(text: string, failed: boolean): void;
    access(request: { method: string; path: string; status: number; ms: number }): void;
};

const hooks = (): Hooks => (globalThis as unknown as { PlaygroundHooks: Hooks }).PlaygroundHooks;

// This tab's own, which the engine worker is told (see `serve` in worker.zig).
const channelName = `ziex-playground-${crypto.randomUUID()}`;
const channel = new BroadcastChannel(channelName);
const listeners = new Map<number, (message: FromApp) => void>();
let lastId = 0;

channel.onmessage = ({ data }: MessageEvent<FromApp>) => {
    if (data.type === "log") hooks().serverLog(data.text, data.failed);
    else if (data.type === "access") hooks().access(data);
    else listeners.get(data.id)?.(data);
};

const link: Link = {
    send: (message: ToApp) => channel.postMessage(message),
    listen(listener) {
        listeners.set(++lastId, listener);
        return lastId;
    },
    drop: (id) => void listeners.delete(id),
};

// The app's built files by path, as blob URLs: nothing serves them.
let assets: Record<string, string> = {};

function setAssets(json: string): void {
    assets = JSON.parse(json);
}

// The path of the page in the preview, for requests to `""` (the current page).
let currentPath = "/";

function setPath(path: string): void {
    currentPath = path;
}

/** Called by `bridge.js` in the preview, before the app's scripts run. */
function install(win: Window & typeof globalThis): void {
    // The document before is gone, with its requests and sockets.
    listeners.clear();
    link.send({ type: "reset" });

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

    const isOwnSocket = (url: URL) => url.host === location.host || url.host === "";
    win.fetch = async (input: RequestInfo | URL, init?: RequestInit): Promise<Response> => {
        const isRequest = input instanceof win.Request;
        const raw = isRequest ? (input as Request).url : String(input);
        const asset = assets[pathOf(raw)];
        if (asset) return realFetch(asset);
        const url = local(raw);
        if (!url) return realFetch(input, init);
        const req = isRequest ? new win.Request(input as Request, init) : new win.Request(url, init);
        return request(win, await targetOf(url, req), req.signal);
    };
    win.WebSocket = webSocketIn(win, link, (raw) => {
        const url = new URL(raw, new URL(currentPath, location.origin));
        return isOwnSocket(url) ? url : null;
    });
    win.EventSource = eventSourceIn(win, (raw) => local(raw) !== null);
    win.Worker = workerIn(win, () => assets);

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

const nullBodyStatuses = [204, 205, 304];

// Resolves once the head arrives; the body streams in as the server writes it.
function request(win: Window & typeof globalThis, target: Target, signal: AbortSignal): Promise<Response> {
    return new Promise((resolve, reject) => {
        if (signal.aborted) return reject(signal.reason);
        let body: ReadableStreamDefaultController<Uint8Array>;
        const stop = () => {
            link.drop(id);
            link.send({ type: "abort", id });
        };
        const stream = new win.ReadableStream<Uint8Array>({
            start: (controller) => { body = controller; },
            cancel: stop,
        });
        const onAbort = () => {
            stop();
            body.error(signal.reason);
            reject(signal.reason);
        };
        const id = link.listen((message) => {
            switch (message.type) {
                case "head": {
                    const status = message.status >= 200 && message.status <= 599 ? message.status : 200;
                    const init = { status, headers: parseHeaders(message.headers) };
                    resolve(new win.Response(nullBodyStatuses.includes(status) ? null : stream, init));
                    break;
                }
                case "chunk": if (message.data.length > 0) body.enqueue(bytesIn(win, message.data)); break;
                case "end":
                    link.drop(id);
                    signal.removeEventListener("abort", onAbort);
                    body.close();
                    break;
            }
        });
        signal.addEventListener("abort", onAbort);
        link.send({ type: "fetch", id, ...target });
    });
}

function pathOf(raw: string): string {
    try {
        const url = new URL(raw, new URL(currentPath, location.origin));
        return url.origin === location.origin ? url.pathname : "";
    } catch {
        return "";
    }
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

(globalThis as { PlaygroundPreview?: unknown }).PlaygroundPreview = { channel: channelName, setPath, setAssets, install };
