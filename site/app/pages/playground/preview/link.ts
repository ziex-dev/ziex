import type { FromApp, ToApp } from "../../../../../pkg/ziex/src/runtime/sandbox/protocol";

/** The preview's line to the app's server. */
export type Link = {
    send(message: ToApp): void;
    /** Returns the id whose messages `listener` gets. */
    listen(listener: (message: FromApp) => void): number;
    drop(id: number): void;
};

/** A copy made in `win`, whose code may check `instanceof ArrayBuffer`. */
export function bytesIn(win: Window & typeof globalThis, data: Uint8Array): Uint8Array<ArrayBuffer> {
    const copy = new win.Uint8Array(data.length);
    copy.set(data);
    return copy;
}
