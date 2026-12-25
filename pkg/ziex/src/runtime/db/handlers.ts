import { type WasmAllocRef, guestIO, textEncoder } from "../mem";
import { Suspending } from "../jspi";
import type { Handlers } from "../host";
import { type Scalar, decodeArgs, encodePair, encodeRecords, encodeRows } from "../wire";
import { BatchKind, decodeBatchRequest, encodeBatchResponse } from "./batch";

export type { WasmAllocRef };

export type DbValue = Scalar;

/** Result of a mutating statement (`INSERT`/`UPDATE`/`DELETE`). */
export interface ExecResult {
    meta?: {
        changes?: number;
        last_row_id?: number;
    };
}

/** Prepared statement - Cloudflare D1–shaped; Postgres/SQLite adapters implement the same. */
export interface PreparedStatement {
    bind(...values: DbValue[]): PreparedStatement;
    first<T = Record<string, unknown>>(): Promise<T | null>;
    all<T = Record<string, unknown>>(): Promise<{ results?: T[] }>;
    raw(options?: { columnNames?: boolean }): Promise<unknown[][]>;
    run(): Promise<ExecResult>;
}

/**
 * SQL database binding for the `db_*` host ops.
 * Shape matches Cloudflare D1 so Workers bindings work as-is; Postgres and other
 * drivers adapt to this interface.
 */
export interface Database {
    prepare(query: string): PreparedStatement;
    /** One round trip, all-or-nothing (D1). Without it, `db_batch` runs statements in turn. */
    batch?(statements: PreparedStatement[]): Promise<Array<{ results?: unknown[] } & ExecResult>>;
    /** D1 Sessions API: `first-unconstrained`, `first-primary` or a bookmark. */
    withSession?(constraint: string): Database & { getBookmark?(): string | null };
}

export function isDatabase(value: unknown): value is Database {
    const binding = value as { prepare?: unknown; fetch?: unknown } | null | undefined;
    // A Workers service binding has every method, `fetch` included.
    return typeof binding?.prepare === "function" && typeof binding.fetch !== "function";
}

/**
 * A query error's message and SQL byte offset (-1 if unknown). Drivers may set a numeric
 * `offset` on the error; otherwise D1's `D1_ERROR: <message> at offset <n>: SQLITE_<code>`
 * shape is unwrapped, which Durable Objects use without the prefix.
 */
export function queryError(e: unknown): { message: string; offset: number } {
    const raw = e instanceof Error ? e.message : String(e);
    const own = (e as { offset?: unknown } | null)?.offset;
    const d1 = /^(?:D1_\w+: )?(.*?)(?: at offset (\d+))?(?:: SQLITE_\w+)?$/s.exec(raw);
    const message = d1 ? d1[1]! : raw;
    if (typeof own === "number") return { message, offset: own };
    return { message, offset: d1?.[2] ? Number(d1[2]) : -1 };
}

type Row = Record<string, unknown>;
type Session = Database & { getBookmark?(): string | null };
type Result = { results?: unknown[] } & ExecResult;

const nothing = new Uint8Array(0);

const encodeRun = ({ meta }: ExecResult) => encodePair(meta?.last_row_id ?? 0, meta?.changes ?? 0);

function encodeTable(records: Row[]): Uint8Array {
    if (records.length === 0) return nothing;
    const columns = Object.keys(records[0]!);
    return encodeRecords(columns, records.map((record) => columns.map((col) => record[col])));
}

/** `raw({ columnNames: true })`: the column names, then the rows. */
function encodeRaw([columns, ...rows]: unknown[][]): Uint8Array {
    if (rows.length === 0 || typeof columns?.[0] !== "string") return nothing;
    return encodeRecords(columns as string[], rows);
}

function encodeResult(kind: number, result: Result): Uint8Array {
    if (kind === BatchKind.run) return encodeRun(result);
    const records = (result.results ?? []) as Row[];
    return encodeTable(kind === BatchKind.row ? records.slice(0, 1) : records);
}

async function encodeFirst(stmt: PreparedStatement): Promise<Uint8Array> {
    const row = await stmt.first<Row>();
    return row ? encodeTable([row]) : nothing;
}

async function runOne(stmt: PreparedStatement, kind: number): Promise<Uint8Array> {
    if (kind === BatchKind.row) return encodeFirst(stmt);
    return encodeResult(kind, kind === BatchKind.run ? await stmt.run() : await stmt.all());
}

/** Host ops for SQL database bindings. */
export function createDbHandlers(
    bindings: Record<string, Database>,
    getMemory: () => WebAssembly.Memory,
    allocRef: WasmAllocRef,
): Handlers {
    if (!Suspending) {
        const fail = () => -1;
        return { db_open: fail, db_run: fail, db_get: fail, db_all: fail, db_values: fail, db_batch: fail };
    }

    const mem = guestIO(getMemory, allocRef);
    // D1 sessions, addressed like bindings by the name `db_session_open` returns.
    const sessions = new Map<string, Session>();
    let nextSession = 0;

    const binding = (ptr: number, len: number): Database | undefined => {
        const name = mem.readString(ptr, len);
        return sessions.get(name) ?? bindings[name];
    };
    const values = (bytes: Uint8Array) => (bytes.length > 0 ? decodeArgs(bytes) : []);

    // Writes what `encode` returns. A query error returns `-2 - len` with `out` set to `len`
    // bytes: the SQL offset (i32 LE, -1 if unknown) followed by the message.
    async function reply(out: number, encode: () => Promise<Uint8Array>): Promise<number> {
        try {
            return mem.writeOut(out, await encode());
        } catch (e) {
            const { message, offset } = queryError(e);
            const text = textEncoder.encode(message);
            const payload = new Uint8Array(4 + text.length);
            new DataView(payload.buffer).setInt32(0, offset, true);
            payload.set(text, 4);
            const n = mem.writeOut(out, payload);
            return n < 0 ? -1 : -2 - n;
        }
    }

    // One prepared statement: (binding, sql, values, out).
    const query = (encode: (stmt: PreparedStatement) => Promise<Uint8Array>) =>
        (np: number, nl: number, sp: number, sl: number, vp: number, vl: number, out: number) => {
            const database = binding(np, nl);
            if (!database) return -1;
            return reply(out, async () =>
                encode(database.prepare(mem.readString(sp, sl)).bind(...values(mem.bytes(vp, vl)))));
        };

    return {
        db_open: (np, nl) => (binding(np, nl) ? 0 : -1),

        db_session_open: (np, nl, cp, cl, out) => {
            const database = binding(np, nl);
            if (!database) return -1;
            // Without the Sessions API, the session is the binding itself.
            const session = database.withSession?.(mem.readString(cp, cl)) ?? database;
            const name = `\0session:${nextSession++}`;
            sessions.set(name, session);
            return mem.writeOut(out, textEncoder.encode(name));
        },

        db_session_bookmark: (np, nl, out) => {
            const session = sessions.get(mem.readString(np, nl));
            if (!session) return -1;
            return mem.writeOut(out, textEncoder.encode(session.getBookmark?.() ?? ""));
        },

        db_session_close: (np, nl) => {
            sessions.delete(mem.readString(np, nl));
            return 0;
        },

        db_batch: (np, nl, rp, rl, out) => {
            const database = binding(np, nl);
            if (!database) return -1;
            return reply(out, async () => {
                // Copied before any await: memory may grow meanwhile.
                const items = decodeBatchRequest(mem.copy(rp, rl));
                const stmts = items.map((item) => database.prepare(item.sql).bind(...decodeArgs(item.bindings)));
                const payloads: Uint8Array[] = [];
                if (database.batch) {
                    const results = await database.batch(stmts);
                    items.forEach(({ kind }, i) => payloads.push(encodeResult(kind, results[i] ?? {})));
                } else {
                    for (let i = 0; i < items.length; i++) payloads.push(await runOne(stmts[i]!, items[i]!.kind));
                }
                return encodeBatchResponse(items.map(({ kind }, i) => ({ kind, payload: payloads[i]! })));
            });
        },

        db_run: query(async (stmt) => encodeRun(await stmt.run())),
        db_get: query(encodeFirst),
        db_all: query(async (stmt) => {
            try {
                return encodeRaw(await stmt.raw({ columnNames: true }));
            } catch {
                return encodeTable((await stmt.all<Row>()).results ?? []);
            }
        }),
        db_values: query(async (stmt) => {
            const rows = await stmt.raw();
            return rows.length > 0 ? encodeRows(rows) : nothing;
        }),
    };
}
