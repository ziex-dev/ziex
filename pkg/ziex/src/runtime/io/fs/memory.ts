import {
    EBADF, EEXIST, EINVAL, EISDIR, ENOENT, ENOTDIR, ENOTEMPTY,
    O_ALLOW_DIRECTORY, O_CREATE, O_DIRECTORY, O_EXCLUSIVE, O_READ, O_TRUNCATE, O_WRITE, ROOT_FD,
} from "./constants";
import type { FileSystem, Kind, Listing, Stat } from "./handlers";
import { basename, isUnder, join, parent } from "./path";

// Guest file ops run sync against an in-memory tree; a Store persists it in the background.

type FileNode = { kind: "file"; path: string | null; data: Uint8Array; size: number; mtime: number };
type DirNode = { kind: "dir"; path: string | null; mtime: number };
type Node = FileNode | DirNode;

type Handle = { node: Node; read: boolean; write: boolean; pos: number; listing?: Listing };

/** Persists the in-memory file system. Paths are absolute, like `/a/b.txt`. */
export interface Store {
    load(): Promise<{ path: string; data?: Uint8Array }[]>;
    write(path: string, data: Uint8Array): Promise<void>;
    mkdir(path: string): Promise<void>;
    /** Removes a file or directory tree; missing paths are fine. */
    remove(path: string): Promise<void>;
}

type Op = { kind: "write" | "mkdir" | "remove"; path: string };

export class MemoryFs implements FileSystem {
    private nodes = new Map<string, Node>();
    private handles = new Map<number, Handle>();
    private nextFd = ROOT_FD + 1;
    private ops: Op[] = [];
    // Writes queued since the last structural op; later writes to the same file coalesce.
    private queuedWrites = new Set<string>();
    private draining: Promise<void> | null = null;
    private store: Store | null;

    constructor(store: Store | null = null) {
        this.store = store;
        const root: DirNode = { kind: "dir", path: "/", mtime: Date.now() };
        this.nodes.set("/", root);
        this.handles.set(ROOT_FD, { node: root, read: true, write: false, pos: 0 });
    }

    async load(): Promise<void> {
        if (!this.store) return;
        for (const { path, data } of await this.store.load()) {
            const now = Date.now();
            this.nodes.set(path, data
                ? { kind: "file", path, data, size: data.length, mtime: now }
                : { kind: "dir", path, mtime: now });
        }
    }

    async flush(): Promise<void> {
        this.drain();
        while (this.draining) await this.draining;
    }

    open(dirFd: number, sub: string, flags: number): number {
        const path = this.resolve(dirFd, sub);
        if (typeof path === "number") return path;
        let node = this.nodes.get(path);
        if (node && flags & O_CREATE && flags & O_EXCLUSIVE) return EEXIST;
        if (!node) {
            if (!(flags & O_CREATE) || flags & O_DIRECTORY) return ENOENT;
            const dir = this.nodes.get(parent(path));
            if (!dir) return ENOENT;
            if (dir.kind !== "dir") return ENOTDIR;
            node = { kind: "file", path, data: new Uint8Array(0), size: 0, mtime: Date.now() };
            this.nodes.set(path, node);
            this.queue("write", path);
        }
        if (node.kind === "dir") {
            if (flags & O_WRITE) return EISDIR;
            if (!(flags & (O_DIRECTORY | O_ALLOW_DIRECTORY))) return EISDIR;
        } else if (flags & O_DIRECTORY) {
            return ENOTDIR;
        }
        if (node.kind === "file" && flags & O_TRUNCATE && flags & O_WRITE && node.size > 0) {
            node.size = 0;
            node.mtime = Date.now();
            this.queue("write", path);
        }
        const fd = this.nextFd++;
        this.handles.set(fd, { node, read: !!(flags & O_READ), write: !!(flags & O_WRITE), pos: 0 });
        return fd;
    }

    close(fd: number): number {
        if (fd === ROOT_FD) return 0;
        return this.handles.delete(fd) ? 0 : EBADF;
    }

    read(fd: number, out: Uint8Array, offset: number): number {
        const h = this.handles.get(fd);
        if (!h || !h.read) return EBADF;
        if (h.node.kind !== "file") return EISDIR;
        const at = offset < 0 ? h.pos : offset;
        const n = Math.max(0, Math.min(out.length, h.node.size - at));
        out.set(h.node.data.subarray(at, at + n));
        if (offset < 0) h.pos += n;
        return n;
    }

    write(fd: number, bytes: Uint8Array, offset: number): number {
        const h = this.handles.get(fd);
        if (!h || !h.write) return EBADF;
        const node = h.node;
        if (node.kind !== "file") return EISDIR;
        const at = offset < 0 ? h.pos : offset;
        this.resize(node, Math.max(node.size, at + bytes.length));
        // Copies out of `bytes`, which may be a view into guest memory.
        node.data.set(bytes, at);
        node.mtime = Date.now();
        if (offset < 0) h.pos = at + bytes.length;
        if (node.path) this.queue("write", node.path);
        return bytes.length;
    }

    stat(dirFd: number, sub: string): Stat | number {
        let node: Node | undefined;
        if (sub === "") {
            node = this.handles.get(dirFd)?.node;
            if (!node) return EBADF;
        } else {
            const path = this.resolve(dirFd, sub);
            if (typeof path === "number") return path;
            node = this.nodes.get(path);
            if (!node) return ENOENT;
        }
        return { kind: node.kind, size: node.kind === "file" ? node.size : 0, mtime: node.mtime };
    }

    setLength(fd: number, length: number): number {
        const h = this.handles.get(fd);
        if (!h || !h.write) return EBADF;
        if (h.node.kind !== "file") return EISDIR;
        this.resize(h.node, length);
        h.node.mtime = Date.now();
        if (h.node.path) this.queue("write", h.node.path);
        return 0;
    }

    seek(fd: number, offset: number, whence: number): number {
        const h = this.handles.get(fd);
        if (!h) return EBADF;
        if (h.node.kind !== "file") return EINVAL;
        const pos = whence === 1 ? h.pos + offset : offset;
        if (pos < 0) return EINVAL;
        h.pos = pos;
        return 0;
    }

    mkdir(dirFd: number, sub: string, recursive: boolean): number {
        const path = this.resolve(dirFd, sub);
        if (typeof path === "number") return path;
        const existing = this.nodes.get(path);
        if (existing) {
            if (!recursive) return EEXIST;
            return existing.kind === "dir" ? 1 : ENOTDIR;
        }
        const missing: string[] = [];
        for (let p = path; !this.nodes.has(p); p = parent(p)) missing.push(p);
        const above = this.nodes.get(parent(missing[missing.length - 1]!))!;
        if (above.kind !== "dir") return ENOTDIR;
        if (!recursive && missing.length > 1) return ENOENT;
        for (const p of missing.reverse()) {
            this.nodes.set(p, { kind: "dir", path: p, mtime: Date.now() });
        }
        this.queue("mkdir", path);
        return 0;
    }

    remove(dirFd: number, sub: string, dir: boolean): number {
        const path = this.resolve(dirFd, sub);
        if (typeof path === "number") return path;
        const node = this.nodes.get(path);
        if (!node) return ENOENT;
        if (path === "/") return EINVAL;
        if (dir) {
            if (node.kind !== "dir") return ENOTDIR;
            for (const p of this.nodes.keys()) if (isUnder(p, path)) return ENOTEMPTY;
        } else if (node.kind === "dir") {
            return EISDIR;
        }
        this.nodes.delete(path);
        node.path = null;
        this.queue("remove", path);
        return 0;
    }

    rename(oldFd: number, oldSub: string, newFd: number, newSub: string, replace: boolean): number {
        const from = this.resolve(oldFd, oldSub);
        if (typeof from === "number") return from;
        const to = this.resolve(newFd, newSub);
        if (typeof to === "number") return to;
        const node = this.nodes.get(from);
        if (!node) return ENOENT;
        if (from === to) return 0;
        if (isUnder(to, from)) return EINVAL;
        const dest = this.nodes.get(parent(to));
        if (!dest) return ENOENT;
        if (dest.kind !== "dir") return ENOTDIR;
        const target = this.nodes.get(to);
        if (target) {
            if (!replace) return EEXIST;
            if (target.kind === "dir") {
                if (node.kind !== "dir") return EISDIR;
                for (const p of this.nodes.keys()) if (isUnder(p, to)) return ENOTEMPTY;
            } else if (node.kind === "dir") {
                return ENOTDIR;
            }
            target.path = null;
        }

        const moved: [string, Node][] = [];
        for (const [p, n] of this.nodes) if (p === from || isUnder(p, from)) moved.push([p, n]);
        for (const [p] of moved) this.nodes.delete(p);
        for (const [p, n] of moved) {
            const next = to + p.slice(from.length);
            n.path = next;
            this.nodes.set(next, n);
        }
        this.queue("remove", from);
        this.queue("remove", to);
        for (const [, n] of moved) this.queue(n.kind === "dir" ? "mkdir" : "write", n.path!);
        return 0;
    }

    readdir(fd: number, reset: boolean): Listing | number {
        const h = this.handles.get(fd);
        if (!h) return EBADF;
        if (h.node.kind !== "dir") return ENOTDIR;
        if (reset || !h.listing) {
            const dir = h.node.path;
            const entries: [string, Kind][] = [];
            if (dir) {
                for (const [p, n] of this.nodes) {
                    if (p !== "/" && parent(p) === dir) entries.push([basename(p), n.kind]);
                }
                entries.sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0));
            }
            h.listing = { entries, cursor: 0 };
        }
        return h.listing;
    }

    sync(fd: number): number {
        if (!this.handles.has(fd)) return EBADF;
        this.drain();
        return 0;
    }

    private resolve(dirFd: number, sub: string): string | number {
        const h = this.handles.get(dirFd);
        if (!h) return EBADF;
        if (h.node.kind !== "dir") return ENOTDIR;
        if (!h.node.path) return ENOENT;
        return join(h.node.path, sub);
    }

    private resize(node: FileNode, size: number): void {
        if (size > node.data.length) {
            const grown = new Uint8Array(Math.max(size, node.data.length * 2, 64));
            grown.set(node.data.subarray(0, node.size));
            node.data = grown;
        } else if (size > node.size) {
            node.data.fill(0, node.size, size);
        }
        node.size = size;
    }

    private queue(kind: Op["kind"], path: string): void {
        if (!this.store) return;
        if (kind === "write") {
            if (this.queuedWrites.has(path)) return;
            this.queuedWrites.add(path);
        } else {
            this.queuedWrites.clear();
        }
        this.ops.push({ kind, path });
        if (!this.draining) queueMicrotask(() => this.drain());
    }

    private drain(): void {
        if (this.draining || !this.store) return;
        const store = this.store;
        this.draining = (async () => {
            while (this.ops.length > 0) {
                const op = this.ops.shift()!;
                if (op.kind === "write") this.queuedWrites.delete(op.path);
                try {
                    await this.apply(store, op);
                } catch (err) {
                    console.error(`zx: persisting ${op.path} failed:`, err);
                }
            }
        })().finally(() => {
            this.draining = null;
        });
    }

    // Ops read the tree when they run, so the latest state wins.
    private async apply(store: Store, op: Op): Promise<void> {
        const node = this.nodes.get(op.path);
        switch (op.kind) {
            case "remove":
                return store.remove(op.path);
            case "mkdir":
                if (node?.kind === "dir") return store.mkdir(op.path);
                return;
            case "write":
                if (node?.kind === "file") return store.write(op.path, node.data.slice(0, node.size));
                return;
        }
    }
}
