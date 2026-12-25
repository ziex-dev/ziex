import { type WasmAllocRef, writeBytesOut } from "../../wasm/mem";
import { Suspending } from "../jspi";
import type { Handlers } from "../host";
import {
    BatchKind,
    decodeBatchRequest,
    decodeBindings,
    encodeBatchResponse,
    encodeRun,
    encodeTable,
    encodeTableFromRaw,
    encodeTableFromRecord,
    encodeValues,
} from "./wire";

export type { WasmAllocRef };

export type DbValue =
    | null
    | string
    | number
    | boolean
    | ArrayBuffer
    | ArrayBufferView;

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

/** Host ops for SQL database bindings. */
export function createDbHandlers(
    bindings: Record<string, Database>,
    getMemory: () => WebAssembly.Memory,
    allocRef: WasmAllocRef,
): Handlers {
    const decoder = new TextDecoder();

    function readStr(ptr: number, len: number): string {
        if (len === 0) return "";
        return decoder.decode(new Uint8Array(getMemory().buffer, ptr >>> 0, len >>> 0));
    }

    function readBindings(ptr: number, len: number): DbValue[] {
        if (len === 0) return [];
        return decodeBindings(new Uint8Array(getMemory().buffer, ptr >>> 0, len >>> 0));
    }

    // D1 sessions, addressed like bindings by the name `db_session_open` returns.
    const sessions = new Map<string, Database & { getBookmark?(): string | null }>();
    let nextSession = 0;

    function binding(ns: string): Database | null {
        return sessions.get(ns) ?? bindings[ns] ?? null;
    }

    function tablePayload(records: Record<string, unknown>[]): Uint8Array | null {
        if (records.length === 0) return null;
        const columns = Object.keys(records[0]!);
        return encodeTable(columns, records.map((record) => columns.map((col) => record[col])));
    }

    function batchPayload(kind: number, result: { results?: unknown[] } & ExecResult): Uint8Array | null {
        if (kind === BatchKind.run) return encodeRun(result.meta?.last_row_id ?? 0, result.meta?.changes ?? 0);
        const records = (result.results ?? []) as Record<string, unknown>[];
        return tablePayload(kind === BatchKind.row ? records.slice(0, 1) : records);
    }

    async function runOne(stmt: PreparedStatement, kind: number): Promise<Uint8Array | null> {
        if (kind === BatchKind.run) {
            const result = await stmt.run();
            return encodeRun(result.meta?.last_row_id ?? 0, result.meta?.changes ?? 0);
        }
        if (kind === BatchKind.row) {
            const row = await stmt.first<Record<string, unknown>>();
            return row ? encodeTableFromRecord(row) : null;
        }
        return tablePayload((await stmt.all<Record<string, unknown>>()).results ?? []);
    }

    async function statement(
        ns_ptr: number,
        ns_len: number,
        sql_ptr: number,
        sql_len: number,
        bindings_ptr: number,
        bindings_len: number,
    ): Promise<PreparedStatement | null> {
        const database = binding(readStr(ns_ptr, ns_len));
        if (!database) return null;

        const sql = readStr(sql_ptr, sql_len);
        const values = readBindings(bindings_ptr, bindings_len);
        return database.prepare(sql).bind(...values);
    }

    if (!Suspending) {
        const fail = () => -1;
        return { db_open: fail, db_run: fail, db_get: fail, db_all: fail, db_values: fail, db_batch: fail };
    }

    // A thrown query error returns `-2 - len` with `out_ptr` set to `len` bytes: the SQL offset
    // (i32 LE, -1 if unknown) followed by the message.
    type Handler = (...args: number[]) => Promise<number>;
    const guarded = (fn: Handler, outArg = 6): Handler => async (...args) => {
        try {
            return await fn(...args);
        } catch (e) {
            const { message, offset } = queryError(e);
            const text = new TextEncoder().encode(message);
            const payload = new Uint8Array(4 + text.length);
            new DataView(payload.buffer).setInt32(0, offset, true);
            payload.set(text, 4);
            const n = writeBytesOut(getMemory, allocRef, args[outArg]!, payload);
            return n < 0 ? -1 : -2 - n;
        }
    };

    return {
        db_open: (ns_ptr, ns_len) => binding(readStr(ns_ptr, ns_len)) ? 0 : -1,

        db_session_open: (ns_ptr, ns_len, c_ptr, c_len, out_ptr) => {
            const database = binding(readStr(ns_ptr, ns_len));
            if (!database) return -1;
            // Without the Sessions API, the session is the binding itself.
            const session = database.withSession?.(readStr(c_ptr, c_len)) ?? database;
            const name = `\0session:${nextSession++}`;
            sessions.set(name, session);
            return writeBytesOut(getMemory, allocRef, out_ptr, new TextEncoder().encode(name));
        },

        db_session_bookmark: (ns_ptr, ns_len, out_ptr) => {
            const session = sessions.get(readStr(ns_ptr, ns_len));
            if (!session) return -1;
            const bookmark = session.getBookmark?.();
            return writeBytesOut(getMemory, allocRef, out_ptr, new TextEncoder().encode(bookmark ?? ""));
        },

        db_session_close: (ns_ptr, ns_len) => {
            sessions.delete(readStr(ns_ptr, ns_len));
            return 0;
        },

        db_batch: guarded(async (
            ns_ptr: number, ns_len: number,
            req_ptr: number, req_len: number,
            out_ptr: number,
        ): Promise<number> => {
            const database = binding(readStr(ns_ptr, ns_len));
            if (!database) return -1;
            // Copied before any await: memory may grow meanwhile.
            const items = decodeBatchRequest(new Uint8Array(getMemory().buffer, req_ptr >>> 0, req_len >>> 0).slice());
            const stmts = items.map((item) => database.prepare(item.sql).bind(...decodeBindings(item.bindings)));
            const payloads: Array<Uint8Array | null> = [];
            if (database.batch) {
                const results = await database.batch(stmts);
                for (let i = 0; i < items.length; i++) payloads.push(batchPayload(items[i]!.kind, results[i] ?? {}));
            } else {
                for (let i = 0; i < items.length; i++) payloads.push(await runOne(stmts[i]!, items[i]!.kind));
            }
            const response = encodeBatchResponse(items.map((item, i) => ({ kind: item.kind, payload: payloads[i]! })));
            return writeBytesOut(getMemory, allocRef, out_ptr, response);
        }, 4),

        db_run: guarded(async (
            ns_ptr: number, ns_len: number,
            sql_ptr: number, sql_len: number,
            bindings_ptr: number, bindings_len: number,
            out_ptr: number,
        ): Promise<number> => {
            const stmt = await statement(ns_ptr, ns_len, sql_ptr, sql_len, bindings_ptr, bindings_len);
            if (!stmt) return -1;
            const result = await stmt.run();
            return writeBytesOut(
                getMemory,
                allocRef,
                out_ptr,
                encodeRun(result.meta?.last_row_id ?? 0, result.meta?.changes ?? 0),
            );
        }),

        db_get: guarded(async (
            ns_ptr: number, ns_len: number,
            sql_ptr: number, sql_len: number,
            bindings_ptr: number, bindings_len: number,
            out_ptr: number,
        ): Promise<number> => {
            const stmt = await statement(ns_ptr, ns_len, sql_ptr, sql_len, bindings_ptr, bindings_len);
            if (!stmt) return -1;
            const row = await stmt.first<Record<string, unknown>>();
            if (!row) {
                new DataView(getMemory().buffer).setUint32(out_ptr, 0, true);
                return 0;
            }
            return writeBytesOut(getMemory, allocRef, out_ptr, encodeTableFromRecord(row));
        }),

        db_all: guarded(async (
            ns_ptr: number, ns_len: number,
            sql_ptr: number, sql_len: number,
            bindings_ptr: number, bindings_len: number,
            out_ptr: number,
        ): Promise<number> => {
            const stmt = await statement(ns_ptr, ns_len, sql_ptr, sql_len, bindings_ptr, bindings_len);
            if (!stmt) return -1;
            try {
                const raw = await stmt.raw({ columnNames: true });
                const encoded = encodeTableFromRaw(raw);
                if (!encoded) {
                    new DataView(getMemory().buffer).setUint32(out_ptr, 0, true);
                    return 0;
                }
                return writeBytesOut(getMemory, allocRef, out_ptr, encoded);
            } catch {
                const result = await stmt.all<Record<string, unknown>>();
                const records = result.results ?? [];
                if (records.length === 0) {
                    new DataView(getMemory().buffer).setUint32(out_ptr, 0, true);
                    return 0;
                }
                const columns = Object.keys(records[0]!);
                const rows = records.map((record) => columns.map((col) => record[col]));
                return writeBytesOut(getMemory, allocRef, out_ptr, encodeTable(columns, rows));
            }
        }),

        db_values: guarded(async (
            ns_ptr: number, ns_len: number,
            sql_ptr: number, sql_len: number,
            bindings_ptr: number, bindings_len: number,
            out_ptr: number,
        ): Promise<number> => {
            const stmt = await statement(ns_ptr, ns_len, sql_ptr, sql_len, bindings_ptr, bindings_len);
            if (!stmt) return -1;
            const rows = await stmt.raw();
            if (rows.length === 0) {
                new DataView(getMemory().buffer).setUint32(out_ptr, 0, true);
                return 0;
            }
            return writeBytesOut(getMemory, allocRef, out_ptr, encodeValues(rows as unknown[][]));
        }),
    };
}
