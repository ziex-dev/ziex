import {
    EBADF, EBUSY, EEXIST, EINVAL, EISDIR, ENOENT, ENOSPC, ENOTDIR, ENOTEMPTY,
    O_ALLOW_DIRECTORY, O_CREATE, O_DIRECTORY, O_EXCLUSIVE, O_READ, O_TRUNCATE, O_WRITE, ROOT_FD,
} from "./constants";
import type { FileSystem, Kind, Listing, Stat } from "./handlers";
import type { Store } from "./memory";
import { basename, join, parent } from "./path";

// Origin Private File System. Directory ops are async on every thread; file data has
// sync access handles only in Workers. Everything lives under one subdirectory.
export const DIR = "zx";

function storage(): StorageManager | undefined {
    return (globalThis as { navigator?: Navigator }).navigator?.storage;
}

const notFound = (err: unknown) => (err as DOMException)?.name === "NotFoundError";

/** Whether OPFS accepts writes; Safari's Private Browsing exposes it but rejects them. */
export async function opfsWritable(): Promise<boolean> {
    const s = storage();
    if (!s?.getDirectory) return false;
    // Multi worker collission when starts together, the random nam e soolves it
    const name = `.zx-probe-${Math.random().toString(36).slice(2)}`;
    const root = await s.getDirectory().catch(() => null);
    if (!root) return false;
    try {
        await root.getFileHandle(name, { create: true });
    } catch {
        return false;
    }
    await root.removeEntry(name).catch(() => {});
    return true;
}

/** Whether this thread has sync access handles (dedicated Workers). */
export function hasSyncAccessHandles(): boolean {
    return typeof FileSystemFileHandle !== "undefined" && "createSyncAccessHandle" in FileSystemFileHandle.prototype;
}

/** Persists a `MemoryFs` under the OPFS subdirectory `dir`. */
export function opfsStore(dir = DIR): Store | null {
    const s = storage();
    if (!s?.getDirectory) return null;

    // Created on first write, so apps that never use files leave nothing behind.
    const walk = async (path: string, create: boolean): Promise<FileSystemDirectoryHandle | null> => {
        let handle = await s.getDirectory();
        for (const seg of [dir, ...path.split("/").filter(Boolean)]) {
            try {
                handle = await handle.getDirectoryHandle(seg, { create });
            } catch (err) {
                if (!create && notFound(err)) return null;
                throw err;
            }
        }
        return handle;
    };

    return {
        async load() {
            const out: { path: string; data?: Uint8Array }[] = [];
            const visit = async (handle: FileSystemDirectoryHandle, path: string): Promise<void> => {
                for await (const [name, child] of (handle as unknown as AsyncIterable<[string, FileSystemHandle]>)) {
                    const p = `${path}/${name}`;
                    if (child.kind === "directory") {
                        out.push({ path: p });
                        await visit(child as FileSystemDirectoryHandle, p);
                    } else {
                        const file = await (child as FileSystemFileHandle).getFile();
                        out.push({ path: p, data: new Uint8Array(await file.arrayBuffer()) });
                    }
                }
            };
            const root = await walk("/", false);
            if (root) await visit(root, "");
            return out.sort((a, b) => a.path.split("/").length - b.path.split("/").length);
        },
        async write(path, data) {
            const dirHandle = (await walk(parent(path), true))!;
            const file = await dirHandle.getFileHandle(basename(path), { create: true });
            const w = await file.createWritable();
            await w.write(data as Uint8Array<ArrayBuffer>);
            await w.close();
        },
        async mkdir(path) {
            await walk(path, true);
        },
        async remove(path) {
            const dirHandle = await walk(parent(path), false);
            try {
                await dirHandle?.removeEntry(basename(path), { recursive: true });
            } catch (err) {
                if (!notFound(err)) throw err;
            }
        },
    };
}

// Worker-only OPFS API, missing from the DOM typings.
interface FileSystemSyncAccessHandle {
    read(buffer: Uint8Array, options?: { at?: number }): number;
    write(buffer: Uint8Array, options?: { at?: number }): number;
    truncate(size: number): void;
    getSize(): number;
    flush(): void;
    close(): void;
}

type SyncFileHandle = FileSystemFileHandle & { createSyncAccessHandle(): Promise<FileSystemSyncAccessHandle> };

// A file takes one sync handle at a time. A reloading page's worker can still hold it
// for a moment, so a busy file is retried for about 3s before giving up.
async function syncAccess(handle: SyncFileHandle): Promise<FileSystemSyncAccessHandle> {
    for (let wait = 50; ; wait *= 2) {
        try {
            return await handle.createSyncAccessHandle();
        } catch (err) {
            if ((err as DOMException)?.name !== "NoModificationAllowedError" || wait > 1600) throw err;
            await new Promise((resolve) => setTimeout(resolve, wait));
        }
    }
}

type OpenFile = {
    access: FileSystemSyncAccessHandle;
    refs: number;
    // Unlinked while open: removed at the last close, like POSIX.
    unlinked: boolean;
};

type Fd =
    | { kind: "file"; path: string; file: OpenFile; read: boolean; write: boolean; pos: number }
    | { kind: "dir"; path: string; listing?: Listing };

function errno(err: unknown, typeMismatch = ENOTDIR): number {
    switch ((err as DOMException)?.name) {
        case "NotFoundError": return ENOENT;
        case "TypeMismatchError": return typeMismatch;
        case "NoModificationAllowedError": return EBUSY;
        case "InvalidModificationError": return ENOTEMPTY;
        case "QuotaExceededError": return ENOSPC;
        default:
            console.error("zx: opfs:", err);
            return EINVAL;
    }
}

/**
 * OPFS through sync access handles (Workers only): file data is never held in memory and
 * writes are durable once `sync` returns. Path ops are async and need JSPI.
 * A file has one sync access handle at a time, shared by every fd open on it here;
 * another tab holding it makes `open` fail with EBUSY.
 */
export class OpfsFs implements FileSystem {
    private fds = new Map<number, Fd>([[ROOT_FD, { kind: "dir", path: "/" }]]);
    private openFiles = new Map<string, OpenFile>();
    private nextFd = ROOT_FD + 1;
    private root: Promise<FileSystemDirectoryHandle>;

    constructor(dir = DIR) {
        this.root = storage()!.getDirectory().then((r) => r.getDirectoryHandle(dir, { create: true }));
    }

    private resolve(dirFd: number, sub: string): string | number {
        const fd = this.fds.get(dirFd);
        if (!fd) return EBADF;
        if (fd.kind !== "dir") return ENOTDIR;
        return join(fd.path, sub);
    }

    private async dir(path: string, create = false): Promise<FileSystemDirectoryHandle> {
        let handle = await this.root;
        for (const seg of path.split("/").filter(Boolean)) handle = await handle.getDirectoryHandle(seg, { create });
        return handle;
    }

    // The entry at `path`, or null when it doesn't exist.
    private async entry(path: string): Promise<{ kind: Kind; handle: FileSystemHandle } | null> {
        if (path === "/") return { kind: "dir", handle: await this.root };
        let parentDir: FileSystemDirectoryHandle;
        try {
            parentDir = await this.dir(parent(path));
        } catch {
            return null;
        }
        const name = basename(path);
        try {
            return { kind: "file", handle: await parentDir.getFileHandle(name) };
        } catch (err) {
            if ((err as DOMException).name !== "TypeMismatchError") return null;
        }
        return { kind: "dir", handle: await parentDir.getDirectoryHandle(name) };
    }

    private add(fd: Fd): number {
        const n = this.nextFd++;
        this.fds.set(n, fd);
        return n;
    }

    async open(dirFd: number, sub: string, flags: number): Promise<number> {
        const path = this.resolve(dirFd, sub);
        if (typeof path === "number") return path;
        try {
            const existing = await this.entry(path);
            if (existing && flags & O_CREATE && flags & O_EXCLUSIVE) return EEXIST;
            if (existing?.kind === "dir") {
                if (flags & O_WRITE || !(flags & (O_DIRECTORY | O_ALLOW_DIRECTORY))) return EISDIR;
                return this.add({ kind: "dir", path });
            }
            if (flags & O_DIRECTORY) return existing ? ENOTDIR : ENOENT;
            if (!existing && !(flags & O_CREATE)) return ENOENT;

            let file = this.openFiles.get(path);
            if (!file) {
                const handle = (existing
                    ? existing.handle
                    : await (await this.dir(parent(path))).getFileHandle(basename(path), { create: true })) as SyncFileHandle;
                file = { access: await syncAccess(handle), refs: 0, unlinked: false };
                this.openFiles.set(path, file);
            }
            file.refs += 1;
            if (flags & O_TRUNCATE && flags & O_WRITE) file.access.truncate(0);
            return this.add({ kind: "file", path, file, read: !!(flags & O_READ), write: !!(flags & O_WRITE), pos: 0 });
        } catch (err) {
            return errno(err);
        }
    }

    close(n: number): number {
        if (n === ROOT_FD) return 0;
        const fd = this.fds.get(n);
        if (!fd) return EBADF;
        this.fds.delete(n);
        if (fd.kind === "file") this.release(fd.path, fd.file);
        return 0;
    }

    private release(path: string, file: OpenFile): void {
        file.refs -= 1;
        if (file.refs > 0) return;
        file.access.close();
        if (this.openFiles.get(path) === file) this.openFiles.delete(path);
        if (file.unlinked) void this.removeEntry(path).catch((err) => console.error("zx: opfs unlink:", err));
    }

    private file(n: number): Extract<Fd, { kind: "file" }> | number {
        const fd = this.fds.get(n);
        if (!fd) return EBADF;
        return fd.kind === "file" ? fd : EISDIR;
    }

    read(n: number, out: Uint8Array, offset: number): number {
        const fd = this.file(n);
        if (typeof fd === "number") return fd;
        if (!fd.read) return EBADF;
        const at = offset < 0 ? fd.pos : offset;
        const got = fd.file.access.read(out, { at });
        if (offset < 0) fd.pos += got;
        return got;
    }

    write(n: number, bytes: Uint8Array, offset: number): number {
        const fd = this.file(n);
        if (typeof fd === "number") return fd;
        if (!fd.write) return EBADF;
        const at = offset < 0 ? fd.pos : offset;
        const wrote = fd.file.access.write(bytes, { at });
        if (offset < 0) fd.pos = at + wrote;
        return wrote;
    }

    setLength(n: number, length: number): number {
        const fd = this.file(n);
        if (typeof fd === "number") return fd;
        if (!fd.write) return EBADF;
        fd.file.access.truncate(length);
        return 0;
    }

    seek(n: number, offset: number, whence: number): number {
        const fd = this.file(n);
        if (typeof fd === "number") return fd === EISDIR ? EINVAL : fd;
        const pos = whence === 1 ? fd.pos + offset : offset;
        if (pos < 0) return EINVAL;
        fd.pos = pos;
        return 0;
    }

    sync(n: number): number {
        const fd = this.fds.get(n);
        if (!fd) return EBADF;
        if (fd.kind === "file") fd.file.access.flush();
        return 0;
    }

    async stat(dirFd: number, sub: string): Promise<Stat | number> {
        let path: string;
        if (sub === "") {
            const fd = this.fds.get(dirFd);
            if (!fd) return EBADF;
            if (fd.kind === "file") return { kind: "file", size: fd.file.access.getSize(), mtime: 0 };
            path = fd.path;
        } else {
            const resolved = this.resolve(dirFd, sub);
            if (typeof resolved === "number") return resolved;
            path = resolved;
        }
        const open = this.openFiles.get(path);
        if (open) return { kind: "file", size: open.access.getSize(), mtime: 0 };
        try {
            const entry = await this.entry(path);
            if (!entry) return ENOENT;
            if (entry.kind === "dir") return { kind: "dir", size: 0, mtime: 0 };
            const f = await (entry.handle as FileSystemFileHandle).getFile();
            return { kind: "file", size: f.size, mtime: f.lastModified };
        } catch (err) {
            return errno(err);
        }
    }

    async mkdir(dirFd: number, sub: string, recursive: boolean): Promise<number> {
        const path = this.resolve(dirFd, sub);
        if (typeof path === "number") return path;
        try {
            const existing = await this.entry(path);
            if (existing) return !recursive ? EEXIST : existing.kind === "dir" ? 1 : ENOTDIR;
            if (recursive) {
                await this.dir(path, true);
            } else {
                await (await this.dir(parent(path))).getDirectoryHandle(basename(path), { create: true });
            }
            return 0;
        } catch (err) {
            return errno(err);
        }
    }

    private async removeEntry(path: string): Promise<void> {
        await (await this.dir(parent(path))).removeEntry(basename(path));
    }

    async remove(dirFd: number, sub: string, isDir: boolean): Promise<number> {
        const path = this.resolve(dirFd, sub);
        if (typeof path === "number") return path;
        if (path === "/") return EINVAL;
        const open = this.openFiles.get(path);
        if (open) {
            if (isDir) return ENOTDIR;
            open.unlinked = true;
            this.openFiles.delete(path);
            return 0;
        }
        try {
            const entry = await this.entry(path);
            if (!entry) return ENOENT;
            if (isDir && entry.kind !== "dir") return ENOTDIR;
            if (!isDir && entry.kind === "dir") return EISDIR;
            await this.removeEntry(path);
            return 0;
        } catch (err) {
            return errno(err);
        }
    }

    // Files only; `move()` where the browser has it, copying otherwise.
    async rename(oldFd: number, oldSub: string, newFd: number, newSub: string, replace: boolean): Promise<number> {
        const from = this.resolve(oldFd, oldSub);
        if (typeof from === "number") return from;
        const to = this.resolve(newFd, newSub);
        if (typeof to === "number") return to;
        if (from === to) return 0;
        if (this.openFiles.has(from) || this.openFiles.has(to)) return EBUSY;
        try {
            const src = await this.entry(from);
            if (!src) return ENOENT;
            if (src.kind === "dir") return EINVAL;
            const dest = await this.entry(to);
            if (dest) {
                if (!replace) return EEXIST;
                if (dest.kind === "dir") return EISDIR;
                await this.removeEntry(to);
            }
            const destDir = await this.dir(parent(to));
            const handle = src.handle as FileSystemFileHandle & { move?: (dir: FileSystemDirectoryHandle, name: string) => Promise<void> };
            if (handle.move) {
                await handle.move(destDir, basename(to));
                return 0;
            }
            const data = new Uint8Array(await (await handle.getFile()).arrayBuffer());
            const target = await ((await destDir.getFileHandle(basename(to), { create: true })) as SyncFileHandle).createSyncAccessHandle();
            try {
                target.truncate(0);
                target.write(data, { at: 0 });
                target.flush();
            } finally {
                target.close();
            }
            await this.removeEntry(from);
            return 0;
        } catch (err) {
            return errno(err);
        }
    }

    // Async only on reset; later calls continue the cached listing.
    readdir(n: number, reset: boolean): Listing | number | Promise<Listing | number> {
        const fd = this.fds.get(n);
        if (!fd) return EBADF;
        if (fd.kind !== "dir") return ENOTDIR;
        if (!reset && fd.listing) return fd.listing;
        return (async () => {
            try {
                const entries: [string, Kind][] = [];
                const dir = await this.dir(fd.path);
                for await (const [name, handle] of (dir as unknown as AsyncIterable<[string, FileSystemHandle]>)) {
                    entries.push([name, handle.kind === "directory" ? "dir" : "file"]);
                }
                entries.sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0));
                fd.listing = { entries, cursor: 0 };
                return fd.listing;
            } catch (err) {
                return errno(err);
            }
        })();
    }
}
