import { i64, type Handlers } from "../../host";
import { EINVAL } from "./constants";

export type Kind = "file" | "dir";
export type Stat = { kind: Kind; size: number; mtime: number };
/** A directory listing being read; `cursor` advances across `readdir` calls. */
export type Listing = { entries: [string, Kind][]; cursor: number };

type Result<T> = T | Promise<T>;

/** A backend for `io/Web/fs.zig`. Async results suspend the guest through JSPI. */
export interface FileSystem {
    open(dirFd: number, sub: string, flags: number): Result<number>;
    close(fd: number): number;
    /** `offset` -1 uses and advances the fd's position. */
    read(fd: number, out: Uint8Array, offset: number): number;
    write(fd: number, bytes: Uint8Array, offset: number): number;
    /** Empty `sub` stats the open fd itself. */
    stat(dirFd: number, sub: string): Result<Stat | number>;
    setLength(fd: number, length: number): number;
    /** `whence` 0 from the start, 1 from the current position. */
    seek(fd: number, offset: number, whence: number): number;
    /** 1 when it already existed (`recursive` only). */
    mkdir(dirFd: number, sub: string, recursive: boolean): Result<number>;
    remove(dirFd: number, sub: string, dir: boolean): Result<number>;
    rename(oldFd: number, oldSub: string, newFd: number, newSub: string, replace: boolean): Result<number>;
    /** The fd's listing, re-read from the start when `reset`. */
    readdir(fd: number, reset: boolean): Result<Listing | number>;
    sync(fd: number): number;
}

const then = <T>(result: Result<T>, f: (value: T) => number): Result<number> =>
    result instanceof Promise ? result.then(f) : f(result);

/** Packs `[kind: u8 (1 = dir)][len: u16 le][name]` records; 0 at the end. */
export function packListing(listing: Listing, out: Uint8Array): number {
    const encoder = new TextEncoder();
    let off = 0;
    while (listing.cursor < listing.entries.length) {
        const [name, kind] = listing.entries[listing.cursor]!;
        const bytes = encoder.encode(name);
        if (off + 3 + bytes.length > out.length) return off === 0 ? EINVAL : off;
        out[off] = kind === "dir" ? 1 : 0;
        out[off + 1] = bytes.length & 0xff;
        out[off + 2] = bytes.length >> 8;
        out.set(bytes, off + 3);
        off += 3 + bytes.length;
        listing.cursor += 1;
    }
    return off;
}

/**
 * Host ops backing `io/Web/fs.zig`. Memory views are taken after any await, since
 * wasm memory can grow while the guest is suspended.
 */
export function createFsHandlers(fs: FileSystem, getMemory: () => WebAssembly.Memory): Handlers {
    const bytes = (ptr: number, len: number) => new Uint8Array(getMemory().buffer, ptr >>> 0, len >>> 0);
    const decoder = new TextDecoder();
    const str = (ptr: number, len: number) => (len === 0 ? "" : decoder.decode(bytes(ptr, len)));

    return {
        fs_open: (dir, p, l, flags) => fs.open(dir, str(p, l), flags),
        fs_close: (fd) => fs.close(fd),
        fs_read: (fd, p, l, lo, hi) => fs.read(fd, bytes(p, l), i64(lo, hi)),
        fs_write: (fd, p, l, lo, hi) => fs.write(fd, bytes(p, l), i64(lo, hi)),
        fs_stat: (dir, p, l, out) => then(fs.stat(dir, str(p, l)), (st) => {
            if (typeof st === "number") return st;
            const view = new DataView(getMemory().buffer, out >>> 0, 24);
            view.setUint32(0, st.kind === "dir" ? 1 : 0, true);
            view.setBigUint64(8, BigInt(st.size), true);
            view.setBigInt64(16, BigInt(st.mtime) * 1_000_000n, true);
            return 0;
        }),
        fs_set_len: (fd, lo, hi) => fs.setLength(fd, i64(lo, hi)),
        fs_seek: (fd, lo, hi, whence) => fs.seek(fd, i64(lo, hi), whence),
        fs_mkdir: (dir, p, l, recursive) => fs.mkdir(dir, str(p, l), recursive !== 0),
        fs_remove: (dir, p, l, isDir) => fs.remove(dir, str(p, l), isDir !== 0),
        fs_rename: (od, op, ol, nd, np, nl, replace) => fs.rename(od, str(op, ol), nd, str(np, nl), replace !== 0),
        fs_readdir: (fd, reset, p, l) => then(fs.readdir(fd, reset !== 0), (listing) => typeof listing === "number" ? listing : packListing(listing, bytes(p, l))),
        fs_sync: (fd) => fs.sync(fd),
    };
}
