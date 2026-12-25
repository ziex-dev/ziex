import { type WasmAllocRef, guestIO, textEncoder } from "./mem";
import { type Handlers, missing, settle } from "./host";

/** `secret_get`: the secret is null. */
const notFound = -1;

/**
 * Host op `env_call`: calls `env[binding][method](...args)` with JSON-encoded
 * arguments, awaits it and writes the result as JSON. Lets the guest use any
 * Worker binding (Flagship, Queues, ...) without a dedicated import.
 */
export function createEnvHandlers(
    getEnv: () => unknown,
    getMemory: () => WebAssembly.Memory,
    allocRef: WasmAllocRef,
): Handlers {
    const { readString, writeOut } = guestIO(getMemory, allocRef);
    const binding = (name: string) => (getEnv() as Record<string, any> | undefined)?.[name];
    const writeText = (out: number, text: string) => writeOut(out, textEncoder.encode(text));
    const failed = (name: string, method: string) => (err: unknown): number => {
        console.error(`zx: env.${name}.${method} failed:`, err);
        return -1;
    };

    return {
        /** Host op `env_vars`: string bindings as NUL-terminated `KEY=value` entries. */
        env_vars: (out) => writeText(out, environOf(getEnv()).map((e) => e + "\0").join("")),
        /** Host op `secret_get`: `await env[binding].get()` (a Secrets Store binding), as raw bytes. */
        secret_get: (name_ptr, name_len, out) => {
            const name = readString(name_ptr, name_len);
            const target = binding(name);
            if (typeof target?.get !== "function") return missing;
            return settle<unknown>(
                () => target.get(),
                (value) => (value == null ? notFound : writeText(out, String(value))),
                failed(name, "get"),
            );
        },
        env_call: (name_ptr, name_len, method_ptr, method_len, args_ptr, args_len, out) => {
            const name = readString(name_ptr, name_len);
            const method = readString(method_ptr, method_len);
            const target = binding(name);
            if (typeof target?.[method] !== "function") return missing;
            return settle<unknown>(
                () => {
                    const args = args_len > 0 ? JSON.parse(readString(args_ptr, args_len)) : [];
                    // Call through `target`: on RPC stubs `fn.apply` is itself a remote method.
                    return target[method](...(Array.isArray(args) ? args : [args]));
                },
                (value) => writeText(out, JSON.stringify(value ?? null)),
                failed(name, method),
            );
        },
    };
}

// String-valued bindings (vars and secrets) as `KEY=value`; KV, D1 and other objects are skipped.
function environOf(env: unknown): string[] {
    if (!env || typeof env !== "object") return [];
    return Object.entries(env)
        .filter((entry): entry is [string, string] => typeof entry[1] === "string")
        .map(([key, value]) => `${key}=${value}`);
}
