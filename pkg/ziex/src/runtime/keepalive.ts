// Proxies such as nginx close a quiet connection after 60s by default.
const QUIET_MS = 45_000;
const ANSWER_MS = 15_000;

/** Sends `request` after a quiet while and calls `onDead` when nothing comes back. */
export function keepAlive(ws: { send(data: string): void }, request: string, response: string, onDead: () => void) {
    let timer: ReturnType<typeof setTimeout>;

    const wait = () => {
        timer = setTimeout(() => {
            timer = setTimeout(onDead, ANSWER_MS);
            ws.send(request);
        }, QUIET_MS);
    };
    wait();

    return {
        stop: () => clearTimeout(timer),
        /** Call with every message. True for a `response`, which isn't for the app. */
        received(data: unknown): boolean {
            clearTimeout(timer);
            wait();
            return data === response;
        },
    };
}
