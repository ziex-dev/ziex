type Cookie = { value: string; path: string; expiresAt: number };

/** The app's cookies: the preview has the site's origin, so the browser can't keep them. */
export class CookieJar {
    private cookies = new Map<string, Cookie>();

    /** Takes what a response's `Set-Cookie` headers say. */
    store(headers: Headers): void {
        for (const line of headers.getSetCookie()) {
            const [pair = "", ...attributes] = line.split(";");
            const eq = pair.indexOf("=");
            if (eq <= 0) continue;
            const cookie: Cookie = { value: pair.slice(eq + 1).trim(), path: "/", expiresAt: Infinity };
            let maxAge: number | undefined;
            for (const attribute of attributes) {
                const [name = "", ...rest] = attribute.split("=");
                const value = rest.join("=").trim();
                switch (name.trim().toLowerCase()) {
                    case "path": if (value.startsWith("/")) cookie.path = value; break;
                    case "max-age": maxAge = Number(value); break;
                    case "expires": cookie.expiresAt = Date.parse(value) || Infinity; break;
                }
            }
            // Max-Age wins over Expires.
            if (maxAge !== undefined && !Number.isNaN(maxAge)) cookie.expiresAt = Date.now() + maxAge * 1000;
            const name = pair.slice(0, eq).trim();
            const key = `${name};${cookie.path}`;
            if (cookie.expiresAt <= Date.now()) this.cookies.delete(key);
            else this.cookies.set(key, cookie);
        }
    }

    /** The `Cookie` header for `path`; empty without any. */
    header(path: string): string {
        const sent: string[] = [];
        for (const [key, { value, path: under, expiresAt }] of this.cookies) {
            if (expiresAt <= Date.now()) this.cookies.delete(key);
            else if (covers(under, path)) sent.push(`${key.slice(0, key.indexOf(";"))}=${value}`);
        }
        return sent.join("; ");
    }
}

function covers(under: string, path: string): boolean {
    return path === under || path.startsWith(under.endsWith("/") ? under : `${under}/`);
}
