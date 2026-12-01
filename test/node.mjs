// `node --test` reporter for test/all.zig, in test/runner.zig's `--report` format: tests are
// listed live on stderr, results go to stdout as `<status>\t<ns>\t<scope>\t<name>` lines.
// ZX_TEST_SCOPE prefixes every test's scope; TEST_VERBOSE=false prints dots.
import { relative, sep } from "node:path";

const BORDER = "=".repeat(80);
const color = { pass: "\x1b[32m", fail: "\x1b[31m", skip: "\x1b[33m", todo: "\x1b[36m" };
const mark = { pass: "✓", fail: "✗", skip: "⚠", todo: "○" };
const verbose = !/^(0|false|no)$/i.test(process.env.TEST_VERBOSE ?? "");
const prefix = process.env.ZX_TEST_SCOPE;

// `src/runtime/db.test.ts` -> `runtime > db`, like a Zig test's file scope.
function fileScope(file) {
    const path = relative(process.cwd(), file).split(sep).join("/").replace(/^(src|test)\//, "").replace(/\.test\.[cm]?[jt]s$/, "");
    return path.split("/");
}

function pretty(parts) {
    return parts.join(" \x1b[90m>\x1b[0m ");
}

export default async function* report(source) {
    // Names of the running tests and suites, per file, by nesting.
    const stacks = new Map();
    for await (const { type, data } of source) {
        if (type === "test:stderr" || type === "test:stdout") {
            process.stderr.write(data.message);
            continue;
        }
        if (type === "test:start") {
            const stack = stacks.get(data.file) ?? [];
            stack.length = data.nesting;
            stack.push(data.name);
            stacks.set(data.file, stack);
            continue;
        }
        if (type !== "test:pass" && type !== "test:fail") continue;

        const { details } = data;
        const status = data.todo ? "todo" : data.skip ? "skip" : type === "test:pass" ? "pass" : "fail";
        // A suite counts only when skipped, or failed by itself (a hook, or the file throwing).
        if (details.type === "suite" && status !== "skip" && (status !== "fail" || details.error?.failureType === "subtestsFailed")) continue;

        const ancestors = (stacks.get(data.file) ?? []).slice(0, data.nesting);
        const scope = [prefix, ...(data.file ? fileScope(data.file) : []), ...ancestors].filter(Boolean);
        const ns = Math.round((details.duration_ms ?? 0) * 1e6);

        if (status === "fail") {
            const err = details.error?.cause ?? details.error;
            process.stderr.write(`${color.fail}\n${BORDER}\n"${data.name}" - ${err?.message ?? err}\n${BORDER}\x1b[0m\n`);
            if (err?.stack) process.stderr.write(`${err.stack}\n`);
        }
        if (verbose) {
            process.stderr.write(`${color[status]}${mark[status]}\x1b[0m ${pretty([...scope, data.name])} \x1b[90m[${(ns / 1e6).toFixed(2)}ms]\x1b[0m\n`);
        } else {
            process.stderr.write(`${color[status]}.\x1b[0m`);
        }
        yield `${status}\t${ns}\t${scope.join(" > ")}\t${data.name}\n`;
    }
    yield "leak\t0\n";
}
