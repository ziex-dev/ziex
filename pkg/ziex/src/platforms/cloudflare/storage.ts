import type { Database, DbValue, ExecResult, PreparedStatement } from "../../runtime/db";

type Row = Record<string, unknown>;

export type ObjectStorage = {
    sql: {
        exec(query: string, ...bindings: unknown[]): {
            toArray(): Row[];
            raw(): Iterable<unknown[]>;
            columnNames: string[];
        };
    };
    transactionSync<T>(run: () => T): T;
};

class Statement implements PreparedStatement {
    readonly storage: ObjectStorage;
    readonly query: string;
    readonly values: DbValue[];

    constructor(storage: ObjectStorage, query: string, values: DbValue[] = []) {
        this.storage = storage;
        this.query = query;
        this.values = values;
    }

    bind(...values: DbValue[]): Statement {
        return new Statement(this.storage, this.query, values);
    }

    async first<T = Row>(): Promise<T | null> {
        return (this.exec().toArray()[0] as T | undefined) ?? null;
    }

    async all<T = Row>(): Promise<{ results: T[] }> {
        return { results: this.exec().toArray() as T[] };
    }

    async raw(options?: { columnNames?: boolean }): Promise<unknown[][]> {
        const cursor = this.exec();
        const rows = [...cursor.raw()];
        return options?.columnNames ? [cursor.columnNames, ...rows] : rows;
    }

    async run(): Promise<ExecResult> {
        return this.runSync();
    }

    runSync(): { results: Row[] } & ExecResult {
        const results = this.exec().toArray();
        const [meta] = this.storage.sql.exec("SELECT changes() AS changes, last_insert_rowid() AS last_row_id").toArray();
        return { results, meta };
    }

    exec() {
        // Unlike D1, `exec` would store a boolean as the text "true".
        return this.storage.sql.exec(this.query, ...this.values.map((v) => typeof v === "boolean" ? Number(v) : v));
    }
}

/** A Durable Object's own SQLite, in the shape of a D1 binding. */
export function objectDatabase(storage: ObjectStorage): Database {
    return {
        prepare: (query) => new Statement(storage, query),
        batch: async (statements) => storage.transactionSync(() => (statements as Statement[]).map((s) => s.runSync())),
    };
}
