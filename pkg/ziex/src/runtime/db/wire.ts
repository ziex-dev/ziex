import type { DbValue } from "./extern";
import {
    decodeArgs,
    encodePair,
    encodeRecords,
    encodeRows,
    type Scalar,
} from "../wire";

export function encodeTable(columns: string[], rows: unknown[][]): Uint8Array {
    return encodeRecords(columns, rows);
}

export function encodeTableFromRecord(record: Record<string, unknown>): Uint8Array {
    const entries = Object.entries(record);
    return encodeRecords(
        entries.map(([name]) => name),
        [entries.map(([, value]) => value)],
    );
}

export function encodeTableFromRaw(raw: unknown[][]): Uint8Array | null {
    if (raw.length === 0) return null;
    const headerRow = raw[0];
    if (!Array.isArray(headerRow) || headerRow.length === 0) return null;
    if (typeof headerRow[0] !== "string") return null;
    const columns = headerRow as string[];
    const rows = raw.slice(1) as unknown[][];
    if (rows.length === 0) return null;
    return encodeRecords(columns, rows);
}

export function encodeValues(rows: unknown[][]): Uint8Array {
    return encodeRows(rows);
}

export function encodeRun(lastInsertRowid: number, changes: number): Uint8Array {
    return encodePair(lastInsertRowid, changes);
}

export function decodeBindings(bytes: Uint8Array): DbValue[] {
    return decodeArgs(bytes) as DbValue[];
}

/** Statement kinds of `db_batch`; match `Db.Batch.Kind`. */
export const BatchKind = { rows: 0, row: 1, run: 2 } as const;

export type BatchItem = { kind: number; sql: string; bindings: Uint8Array };

/** count u32, then per item: kind u8, sql (u32 len + bytes), bindings (u32 len + bytes). */
export function decodeBatchRequest(bytes: Uint8Array): BatchItem[] {
    const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
    const decoder = new TextDecoder();
    let pos = 0;
    const take = (n: number) => {
        if (pos + n > bytes.length) throw new Error("db_batch: truncated request");
        const at = pos;
        pos += n;
        return at;
    };
    const u32 = () => view.getUint32(take(4), true);
    const count = u32();
    const items: BatchItem[] = [];
    for (let i = 0; i < count; i++) {
        const kind = bytes[take(1)]!;
        const sqlLen = u32();
        const sql = decoder.decode(bytes.subarray(take(sqlLen), pos));
        const bindLen = u32();
        const bindings = bytes.subarray(take(bindLen), pos);
        items.push({ kind, sql, bindings });
    }
    return items;
}

/** count u32, then per item: kind u8, payload (u32 len + bytes; empty for no rows). */
export function encodeBatchResponse(items: Array<{ kind: number; payload: Uint8Array | null }>): Uint8Array {
    let size = 4;
    for (const item of items) size += 5 + (item.payload?.length ?? 0);
    const out = new Uint8Array(size);
    const view = new DataView(out.buffer);
    view.setUint32(0, items.length, true);
    let pos = 4;
    for (const item of items) {
        const payload = item.payload ?? new Uint8Array(0);
        out[pos] = item.kind;
        view.setUint32(pos + 1, payload.length, true);
        out.set(payload, pos + 5);
        pos += 5 + payload.length;
    }
    return out;
}

export type { Scalar };
