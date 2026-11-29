import { hasJspi } from "../../jspi";
import type { FileSystem } from "./handlers";
import { MemoryFs, type Store } from "./memory";
import { hasSyncAccessHandles, OpfsFs, opfsStore, opfsWritable } from "./opfs";

export * from "./constants";
export { createFsHandlers, type FileSystem, type Kind, type Listing, type Stat } from "./handlers";
export { MemoryFs, type Store } from "./memory";
export { OpfsFs, opfsStore, opfsWritable } from "./opfs";

/**
 * Mounts `Io.Web`'s file system with the best backend this thread has:
 * - OPFS sync access handles (Workers with JSPI): durable, nothing held in memory
 * - memory, persisted to OPFS in the background (the page, or no JSPI)
 * - memory only, when OPFS is missing or read-only (e.g. Private Browsing)
 * A given `store` (or `null` for memory only) skips the detection.
 */
export async function mountFs(store?: Store | null): Promise<FileSystem> {
    if (store === undefined) {
        if (!(await opfsWritable())) {
            console.warn("zx: OPFS unavailable, files will not persist");
            return new MemoryFs(null);
        }
        if (hasSyncAccessHandles() && hasJspi) return new OpfsFs();
        store = opfsStore();
    }
    const fs = new MemoryFs(store);
    try {
        await fs.load();
    } catch (err) {
        console.warn("zx: OPFS unavailable, files will not persist:", err);
        return new MemoryFs(null);
    }
    return fs;
}
