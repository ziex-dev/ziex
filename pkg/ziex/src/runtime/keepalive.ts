/** `zx.websocket.ping` and `pong` in `src/runtime/core/websocket.zig`. */
export const PING = "zx:ping";
export const PONG = "zx:pong";

// Proxies such as nginx close a quiet connection after 60s by default.
const QUIET_MS = 45_000;
const ANSWER_MS = 15_000;

type Socket = { url: string; protocol: string; send(data: string): void };

/** The page's own server is Ziex; a subprotocol may not allow our messages. */
export function ownServer(ws: Pick<Socket, "url">, protocols: string[] | undefined, pageHost: string | undefined): boolean {
    return !protocols?.length && new URL(ws.url).host === pageHost;
}

/**
 * Pings after a quiet while and calls `onDead` when no answer comes. The first ping goes out
 * at once: a server that doesn't answer it isn't Ziex, and is left alone.
 */
export function keepAlive(ws: Socket, onDead: () => void) {
    let answers = false;
    let timer: ReturnType<typeof setTimeout> | undefined;

    const stop = () => clearTimeout(timer);
    const ping = () => {
        timer = setTimeout(() => { if (answers) onDead(); }, ANSWER_MS);
        ws.send(PING);
    };
    ping();

    return {
        stop,
        /** Call with every message. True for a pong, which isn't for the app. */
        received(data: unknown): boolean {
            const pong = data === PONG;
            answers ||= pong;
            if (answers) {
                clearTimeout(timer);
                timer = setTimeout(ping, QUIET_MS);
            }
            return pong;
        },
    };
}
