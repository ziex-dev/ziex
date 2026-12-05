import { type WasmAllocRef, textDecoder, writeBytesOut } from "../wasm/core";
import type { Handlers } from "./host";
import { type Scalar, decodeRows, encodeArgsList } from "./wire";

export type { WasmAllocRef };

export type EmailAddress = string | { email: string; name: string };

export type EmailAttachment = {
    /** The file's bytes. */
    content: Uint8Array;
    filename: string;
    /** MIME type. */
    type: string;
    disposition: "attachment" | "inline";
    /** Set when inline: the html references it as `cid:<contentId>`. */
    contentId?: string;
};

/**
 * The message `zx.email` sends; the same shape as Cloudflare Email Service's
 * `send()`, so a `send_email` binding takes it as is. Attachment content is
 * raw bytes: Cloudflare reads a string `content` as the file's literal text.
 */
export type EmailMessage = {
    from: EmailAddress;
    to?: EmailAddress[];
    cc?: EmailAddress[];
    bcc?: EmailAddress[];
    replyTo?: EmailAddress;
    subject: string;
    text?: string;
    html?: string;
    headers?: Record<string, string>;
    attachments?: EmailAttachment[];
};

/**
 * Email binding behind `zx.email` with the wasm provider. A Cloudflare
 * `send_email` binding is one as is; on other runtimes provide an object with
 * this `send`. Throw an `Error` with a `code` (e.g. `E_RATE_LIMIT_EXCEEDED`) to
 * report a typed failure.
 */
export interface EmailBinding {
    send(message: EmailMessage): Promise<{ messageId?: string } | void> | { messageId?: string } | void;
}

/** No such binding. */
const missing = -2;

/**
 * Turns the guest's `Wire` rows (`Email.Wasm.Message`) into the message bindings take:
 * ["from" | "to" | "cc" | "bcc" | "replyTo", email, name], ["subject" | "text" | "html", value],
 * ["header", name, value], ["attachment", bytes, filename, type, disposition, contentId].
 */
export function decodeMessage(bytes: Uint8Array): EmailMessage {
    const m: EmailMessage = { from: "", subject: "" };
    const address = (email: Scalar, name: Scalar): EmailAddress =>
        typeof name === "string" ? { email: String(email), name } : String(email);
    for (const [kind, a, b, c, d, e] of decodeRows(bytes)) {
        switch (kind) {
            case "from": m.from = address(a!, b!); break;
            case "replyTo": m.replyTo = address(a!, b!); break;
            case "to": case "cc": case "bcc": (m[kind] ??= []).push(address(a!, b!)); break;
            case "subject": case "text": case "html": m[kind] = String(a); break;
            case "header": (m.headers ??= {})[String(a)] = String(b); break;
            case "attachment": {
                const att: EmailAttachment = {
                    content: a as Uint8Array,
                    filename: String(b),
                    type: String(c),
                    disposition: d === "inline" ? "inline" : "attachment",
                };
                if (typeof e === "string") att.contentId = e;
                (m.attachments ??= []).push(att);
                break;
            }
        }
    }
    return m;
}

/** Host op `email_send`: sends a message through the named binding; replies `[true, messageId]` or `[false, code, message]`. */
export function createEmailHandlers(
    bindings: Record<string, EmailBinding> | undefined,
    getMemory: () => WebAssembly.Memory,
    allocRef: WasmAllocRef,
): Handlers {
    const readStr = (ptr: number, len: number): string =>
        len === 0 ? "" : textDecoder.decode(new Uint8Array(getMemory().buffer, ptr >>> 0, len >>> 0));
    // `decodeRows` copies, so attachments outlive the guest's buffer.
    const readBytes = (ptr: number, len: number): Uint8Array =>
        new Uint8Array(getMemory().buffer, ptr >>> 0, len >>> 0);

    const reply = (out: number, values: Scalar[]) => writeBytesOut(getMemory, allocRef, out, encodeArgsList(values));
    const ok = (out: number, result: { messageId?: string } | void) => reply(out, [true, result?.messageId ?? null]);
    const fail = (out: number, err: unknown) => {
        const e = err as { code?: unknown; message?: unknown } | null;
        return reply(out, [
            false,
            typeof e?.code === "string" ? e.code : null,
            typeof e?.message === "string" ? e.message : String(err),
        ]);
    };

    return {
        email_send: (name_ptr, name_len, msg_ptr, msg_len, out) => {
            const name = readStr(name_ptr, name_len);
            const binding = bindings?.[name] ?? bindings?.["default"];
            if (typeof binding?.send !== "function") return missing;

            try {
                const result = binding.send(decodeMessage(readBytes(msg_ptr, msg_len)));
                if (typeof (result as Promise<unknown> | undefined)?.then !== "function") return ok(out, result as { messageId?: string } | void);
                return Promise.resolve(result).then((r) => ok(out, r), (err) => fail(out, err));
            } catch (err) {
                return fail(out, err);
            }
        },
    };
}
