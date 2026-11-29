// Absolute paths like `/a/b.txt`.

export function parent(path: string): string {
    const i = path.lastIndexOf("/");
    return i <= 0 ? "/" : path.slice(0, i);
}

export function basename(path: string): string {
    return path.slice(path.lastIndexOf("/") + 1);
}

export function join(dir: string, sub: string): string {
    const parts = sub.startsWith("/") ? [] : dir.split("/").filter(Boolean);
    for (const seg of sub.split("/")) {
        if (seg === "" || seg === ".") continue;
        if (seg === "..") parts.pop();
        else parts.push(seg);
    }
    return `/${parts.join("/")}`;
}

export function isUnder(path: string, dir: string): boolean {
    return dir === "/" ? path !== "/" : path.startsWith(`${dir}/`);
}
