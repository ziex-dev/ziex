import { bytesIn, type Link } from "./link";

type Win = Window & typeof globalThis;

const CONNECTING = 0, OPEN = 1, CLOSING = 2, CLOSED = 3;

/** `WebSocket`, with the app's own (`ownUrl` returns them, null for others) going to its server. */
export function webSocketIn(win: Win, link: Link, ownUrl: (raw: string) => URL | null): typeof WebSocket {
    const Real = win.WebSocket;

    class AppSocket extends win.EventTarget {
        readonly url: string;
        readonly protocol = "";
        readonly extensions = "";
        readonly bufferedAmount = 0;
        readonly CONNECTING = CONNECTING;
        readonly OPEN = OPEN;
        readonly CLOSING = CLOSING;
        readonly CLOSED = CLOSED;
        binaryType: BinaryType = "blob";
        readyState = CONNECTING;
        onopen: ((event: Event) => void) | null = null;
        onmessage: ((event: MessageEvent) => void) | null = null;
        onerror: ((event: Event) => void) | null = null;
        onclose: ((event: CloseEvent) => void) | null = null;
        private id: number;
        // Blobs are read before they are sent, and what comes after waits for them.
        private sending: Promise<void> | null = null;

        constructor(url: URL, protocols: string | string[] = []) {
            super();
            this.url = url.href.replace(/^http/, "ws");
            this.id = link.listen((message) => {
                switch (message.type) {
                    case "open":
                        this.readyState = OPEN;
                        this.emit("open", new win.Event("open"));
                        break;
                    case "message": {
                        if (this.readyState !== OPEN) break;
                        const data = typeof message.data === "string" ? message.data : this.binary(message.data);
                        this.emit("message", new win.MessageEvent("message", { data, origin: url.origin }));
                        break;
                    }
                    case "close": {
                        link.drop(this.id);
                        this.readyState = CLOSED;
                        const { code, reason, clean } = message;
                        if (!clean) this.emit("error", new win.Event("error"));
                        this.emit("close", new win.CloseEvent("close", { code, reason, wasClean: clean }));
                        break;
                    }
                }
            });
            link.send({ type: "connect", id: this.id, path: url.pathname + url.search, protocols: [protocols].flat().join(", ") });
        }

        send(data: string | ArrayBufferLike | Blob | ArrayBufferView): void {
            if (this.readyState === CONNECTING) throw new win.DOMException("Still in CONNECTING state.", "InvalidStateError");
            if (this.readyState !== OPEN) return;
            const post = (payload: string | Uint8Array) => link.send({ type: "message", id: this.id, data: payload });
            const isBlob = data instanceof win.Blob;
            if (!isBlob && !this.sending) return post(payloadOf(data));
            // Copied now: the caller may reuse its buffer.
            const payload = isBlob ? data.arrayBuffer().then((buffer) => new Uint8Array(buffer)) : payloadOf(data);
            const turn: Promise<void> = (this.sending ?? Promise.resolve()).then(async () => post(await payload)).finally(() => {
                if (this.sending === turn) this.sending = null;
            });
            this.sending = turn;
        }

        close(code = 1000, reason = ""): void {
            if (code !== 1000 && !(code >= 3000 && code <= 4999)) {
                throw new win.DOMException("The code must be either 1000, or between 3000 and 4999.", "InvalidAccessError");
            }
            if (this.readyState >= CLOSING) return;
            this.readyState = CLOSING;
            const post = () => link.send({ type: "close", id: this.id, code, reason });
            if (this.sending) void this.sending.then(post);
            else post();
        }

        private binary(data: Uint8Array): ArrayBuffer | Blob {
            const bytes = bytesIn(win, data);
            return this.binaryType === "arraybuffer" ? bytes.buffer : new win.Blob([bytes]);
        }

        private emit(type: "open" | "message" | "error" | "close", event: Event): void {
            (this[`on${type}`] as ((event: Event) => void) | null)?.(event);
            this.dispatchEvent(event);
        }
    }

    return new Proxy(Real, {
        construct(_, [raw, protocols]: [string | URL, (string | string[])?]) {
            const url = ownUrl(String(raw));
            return url ? new AppSocket(url, protocols) : new Real(raw, protocols);
        },
    });
}

function payloadOf(data: string | ArrayBufferLike | ArrayBufferView): string | Uint8Array {
    // By shape: the data is from the preview's realm, whose classes aren't this one's.
    if (typeof data === "object" && "byteLength" in data) {
        return ("buffer" in data ? new Uint8Array(data.buffer, data.byteOffset, data.byteLength) : new Uint8Array(data)).slice();
    }
    return String(data);
}

/** `EventSource`, with the app's own read through the preview's `fetch`. */
export function eventSourceIn(win: Win, isOwn: (raw: string) => boolean): typeof EventSource {
    const Real = win.EventSource;

    class AppEventSource extends win.EventTarget {
        readonly url: string;
        readonly withCredentials = false;
        readonly CONNECTING = CONNECTING;
        readonly OPEN = OPEN;
        readonly CLOSED = 2;
        readyState = CONNECTING;
        onopen: ((event: Event) => void) | null = null;
        onmessage: ((event: MessageEvent) => void) | null = null;
        onerror: ((event: Event) => void) | null = null;
        private abort = new win.AbortController();
        private lastEventId = "";
        private retryMs = 3000;

        constructor(url: string) {
            super();
            this.url = url;
            void this.run();
        }

        close(): void {
            this.readyState = 2;
            this.abort.abort();
        }

        private async run(): Promise<void> {
            while (this.readyState !== this.CLOSED) {
                try {
                    const headers: Record<string, string> = { accept: "text/event-stream" };
                    if (this.lastEventId) headers["last-event-id"] = this.lastEventId;
                    const response = await win.fetch(this.url, { headers, signal: this.abort.signal });
                    if (response.status !== 200 || !response.headers.get("content-type")?.startsWith("text/event-stream")) {
                        this.readyState = 2;
                        return this.emit("error", new win.Event("error"));
                    }
                    this.readyState = OPEN;
                    this.emit("open", new win.Event("open"));
                    await this.read(response.body!.getReader());
                } catch {
                    // Aborted, or the server failed: as for a lost connection.
                }
                if (this.readyState === this.CLOSED) return;
                this.readyState = CONNECTING;
                this.emit("error", new win.Event("error"));
                await new Promise((resolve) => win.setTimeout(resolve, this.retryMs));
            }
        }

        private async read(reader: ReadableStreamDefaultReader<Uint8Array>): Promise<void> {
            const decoder = new TextDecoder();
            let text = "";
            for (;;) {
                const { done, value } = await reader.read();
                if (done) return;
                text += decoder.decode(value, { stream: true });
                const blocks = text.split(/\r\n\r\n|\n\n|\r\r/);
                text = blocks.pop()!;
                for (const block of blocks) this.event(block);
            }
        }

        private event(block: string): void {
            let type = "message";
            const data: string[] = [];
            for (const line of block.split(/\r\n|\n|\r/)) {
                const colon = line.indexOf(":");
                const field = colon < 0 ? line : line.slice(0, colon);
                const value = colon < 0 ? "" : line.slice(colon + 1).replace(/^ /, "");
                if (field === "data") data.push(value);
                else if (field === "event") type = value || "message";
                else if (field === "id") this.lastEventId = value;
                else if (field === "retry" && /^\d+$/.test(value)) this.retryMs = Number(value);
            }
            if (data.length === 0) return;
            this.emit(type, new win.MessageEvent(type, { data: data.join("\n"), lastEventId: this.lastEventId }));
        }

        private emit(type: string, event: Event): void {
            if (type === "open") this.onopen?.(event);
            else if (type === "error") this.onerror?.(event);
            else if (type === "message") this.onmessage?.(event as MessageEvent);
            this.dispatchEvent(event);
        }
    }

    return new Proxy(Real, {
        construct: (_, [raw, init]: [string | URL, EventSourceInit?]) =>
            isOwn(String(raw)) ? new AppEventSource(String(raw)) : new Real(raw, init),
    });
}
