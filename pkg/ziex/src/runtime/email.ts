import { type WasmAllocRef, guestIO } from "./mem";
import { type Handlers, missing, settle } from "./host";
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
    const mem = guestIO(getMemory, allocRef);
    const reply = (out: number, values: Scalar[]) => mem.writeOut(out, encodeArgsList(values));

    return {
        email_send: (name_ptr, name_len, msg_ptr, msg_len, out) => {
            const name = mem.readString(name_ptr, name_len);
            const binding = bindings?.[name] ?? bindings?.["default"];
            if (typeof binding?.send !== "function") return missing;
            return settle(
                // `decodeRows` copies, so attachments outlive the guest's buffer.
                () => binding.send(decodeMessage(mem.bytes(msg_ptr, msg_len))),
                (result) => reply(out, [true, result?.messageId ?? null]),
                (err) => {
                    const e = err as { code?: unknown; message?: unknown } | null;
                    return reply(out, [
                        false,
                        typeof e?.code === "string" ? e.code : null,
                        typeof e?.message === "string" ? e.message : String(err),
                    ]);
                },
            );
        },
    };
}
