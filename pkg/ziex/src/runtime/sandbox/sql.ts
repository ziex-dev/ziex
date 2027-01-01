import type { Database, DbValue, ExecResult, PreparedStatement } from "../db";
import { decodeRows, encodeArgsList, type Scalar } from "../wire";

type Row = Record<string, unknown>;

/** `rows` is `Wire` rows: `[changes, last insert id]`, the column names, then the rows. */
export type QueryReply = { rows?: Uint8Array; error?: string | null; offset?: number };

/** Runs one statement in the host's SQLite; `args` is a `Wire` argument list. */
export type Query = (sql: string, args: Uint8Array, reply: (result: QueryReply) => void) => void;

type Result = { columns: string[]; rows: Scalar[][]; meta: NonNullable<ExecResult["meta"]> };

/** The host's SQLite, in the shape of a D1 binding. */
export class SqlDatabase implements Database {
    private query: Query;
    // One statement, or batch, at a time: they share a connection.
    private idle: Promise<unknown> = Promise.resolve();

    constructor(query: Query) {
        this.query = query;
    }

    prepare(sql: string): PreparedStatement {
        return new Statement(this, sql, []);
    }

    async batch(statements: PreparedStatement[]): Promise<Array<{ results: Row[] } & ExecResult>> {
        return this.alone(async () => {
            await this.send("BEGIN", []);
            try {
                const results = [];
                for (const { sql, values } of statements as Statement[]) {
                    const result = await this.send(sql, values);
                    results.push({ results: records(result), meta: result.meta });
                }
                await this.send("COMMIT", []);
                return results;
            } catch (e) {
                // SQLite may have rolled back already.
                await this.send("ROLLBACK", []).catch(() => {});
                throw e;
            }
        });
    }

    run(sql: string, values: DbValue[]): Promise<Result> {
        return this.alone(() => this.send(sql, values));
    }

    private alone<T>(f: () => Promise<T>): Promise<T> {
        const turn = this.idle.then(f);
        this.idle = turn.catch(() => {});
        return turn;
    }

    private send(sql: string, values: DbValue[]): Promise<Result> {
        return new Promise((resolve, reject) => {
            this.query(sql, encodeArgsList(values), ({ rows, error, offset }) => {
                if (!rows) return reject(Object.assign(new Error(error ?? "the database failed"), { offset: offset ?? -1 }));
                const [[changes, lastId] = [], columns = [], ...rest] = decodeRows(rows);
                resolve({
                    columns: columns as string[],
                    rows: rest,
                    meta: { changes: Number(changes ?? 0), last_row_id: Number(lastId ?? 0) },
                });
            });
        });
    }
}

class Statement implements PreparedStatement {
    private database: SqlDatabase;
    readonly sql: string;
    readonly values: DbValue[];

    constructor(database: SqlDatabase, sql: string, values: DbValue[]) {
        this.database = database;
        this.sql = sql;
        this.values = values;
    }

    bind(...values: DbValue[]): PreparedStatement {
        return new Statement(this.database, this.sql, values);
    }

    async first<T = Row>(): Promise<T | null> {
        return (records(await this.exec())[0] as T | undefined) ?? null;
    }

    async all<T = Row>(): Promise<{ results: T[] }> {
        return { results: records(await this.exec()) as T[] };
    }

    async raw(options?: { columnNames?: boolean }): Promise<unknown[][]> {
        const { columns, rows } = await this.exec();
        return options?.columnNames ? [columns, ...rows] : rows;
    }

    async run(): Promise<ExecResult> {
        return { meta: (await this.exec()).meta };
    }

    private exec(): Promise<Result> {
        return this.database.run(this.sql, this.values);
    }
}

function records({ columns, rows }: Result): Row[] {
    return rows.map((row) => Object.fromEntries(columns.map((column, i) => [column, row[i]])));
}
