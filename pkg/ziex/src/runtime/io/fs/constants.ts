// Negative results; mapped back in `io/Web/fs.zig`.
export const ENOENT = -2;
export const EBADF = -9;
export const EBUSY = -16;
export const EEXIST = -17;
export const ENOTDIR = -20;
export const EISDIR = -21;
export const EINVAL = -22;
export const ENOSPC = -28;
export const ENOTEMPTY = -39;

// Mirrored in `io/Web/fs.zig`.
export const O_READ = 1;
export const O_WRITE = 2;
export const O_CREATE = 4;
export const O_EXCLUSIVE = 8;
export const O_TRUNCATE = 16;
export const O_DIRECTORY = 32;
export const O_ALLOW_DIRECTORY = 64;

export const ROOT_FD = 3;
