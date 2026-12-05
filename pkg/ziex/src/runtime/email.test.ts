import assert from "node:assert/strict";
import { describe, test } from "node:test";
import { createEmailHandlers, decodeMessage, type EmailBinding, type EmailMessage } from "./email";
import { type Scalar, decodeArgs, encodeRows } from "./wire";

const enc = new TextEncoder();
const dec = new TextDecoder();

// Drives `email_send` the way `Email.Wasm` does, against fake guest memory.
function guest(bindings: Record<string, EmailBinding> | undefined) {
    const memory = new WebAssembly.Memory({ initial: 2 });
    let top = 8;
    const alloc = (n: number) => {
        const p = top;
        top += (n + 7) & ~7;
        return p;
    };
    const h = createEmailHandlers(bindings, () => memory, [alloc]);
    const put = (s: string | Uint8Array) => {
        const b = typeof s === "string" ? enc.encode(s) : s;
        const p = alloc(Math.max(b.length, 1));
        new Uint8Array(memory.buffer, p, b.length).set(b);
        return [p, b.length] as const;
    };
    return {
        send: async (rows: Scalar[][]) => {
            const out = alloc(4);
            const n = (await h.email_send!(...put("default"), ...put(encodeRows(rows)), out)) as number;
            if (n < 0) return n;
            const ptr = new DataView(memory.buffer).getUint32(out, true);
            return decodeArgs(new Uint8Array(memory.buffer, ptr, n));
        },
    };
}

// Every byte value, so any text decoding along the way would show.
const binary = Uint8Array.from({ length: 256 }, (_, i) => i);

// Rows as `Email.Wasm.Message.encode` writes them.
const wireMessage: Scalar[][] = [
    ["from", "hello@acme.test", "Acme"],
    ["to", "a@acme.test", null],
    ["subject", "Your payslip"],
    ["attachment", binary, "payslip.pdf", "application/pdf", "attachment", null],
    ["attachment", enc.encode("logo"), "logo.png", "image/png", "inline", "logo"],
];

describe("email host op", () => {
    test("bindings get attachment bytes, not base64 text", async () => {
        let got: EmailMessage | undefined;
        const g = guest({ default: { send: (m) => void (got = m) } });

        assert.deepEqual(await g.send(wireMessage), [true, null]);
        const [pdf, logo] = got!.attachments!;
        assert.ok(pdf!.content instanceof Uint8Array);
        assert.deepEqual(Array.from(pdf!.content), Array.from(binary));
        assert.equal(pdf!.filename, "payslip.pdf");
        assert.equal(pdf!.disposition, "attachment");
        assert.equal(dec.decode(logo!.content), "logo");
        assert.equal(logo!.contentId, "logo");
        assert.equal(got!.subject, "Your payslip");
        assert.deepEqual(got!.from, { email: "hello@acme.test", name: "Acme" });
        assert.deepEqual(got!.to, ["a@acme.test"]);
    });

    test("decodes into send()'s shape", () => {
        const rows: Scalar[][] = [
            ["from", "a@acme.test", null],
            ["to", "b@acme.test", null],
            ["cc", "c@acme.test", "C"],
            ["replyTo", "\"S\" <s@acme.test>, h@acme.test", null],
            ["subject", "Hi"],
            ["text", "Hello"],
            ["header", "X-Tag", "welcome"],
        ];
        assert.deepEqual(decodeMessage(encodeRows(rows)), {
            from: "a@acme.test",
            to: ["b@acme.test"],
            cc: [{ email: "c@acme.test", name: "C" }],
            replyTo: "\"S\" <s@acme.test>, h@acme.test",
            subject: "Hi",
            text: "Hello",
            headers: { "X-Tag": "welcome" },
        });
    });

    test("returns the binding's message id and reports its errors", async () => {
        const sent = guest({ default: { send: async () => ({ messageId: "m-1" }) } });
        assert.deepEqual(await sent.send(wireMessage), [true, "m-1"]);

        const failing = guest({
            default: {
                send: async () => {
                    throw Object.assign(new Error("slow down"), { code: "E_RATE_LIMIT_EXCEEDED" });
                },
            },
        });
        assert.deepEqual(await failing.send(wireMessage), [false, "E_RATE_LIMIT_EXCEEDED", "slow down"]);
    });

    test("a missing binding is reported", async () => {
        assert.equal(await guest(undefined).send(wireMessage), -2);
    });
});
