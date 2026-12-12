// Tutorial mode's recorder: captures this tab, crops it to `target` and downloads the video.
// Announces itself with `pg-record-start`, `pg-record-stop` and `pg-record-error`.

type Session = {
    display: MediaStream;
    mic: MediaStream | null;
    recorder: MediaRecorder;
    video: HTMLVideoElement;
    timer: number;
    stopped: boolean;
    cleanup: () => void;
};

// Auto zoom: how long after the last key or click the view stays zoomed.
const zoomHoldMs = 3000;

export type Smoothness = "snappy" | "smooth" | "cinematic";

// `spring` is how stiffly the view follows (a critically damped spring, so it never
// overshoots); `deadzone` is how far, as a share of the view's half size, the focus may
// wander from the centre before the view moves.
const smoothness: Record<Smoothness, { spring: number; deadzone: number }> = {
    snappy: { spring: 9, deadzone: 0.4 },
    smooth: { spring: 5, deadzone: 0.55 },
    cinematic: { spring: 2.8, deadzone: 0.7 },
};

let session: Session | null = null;

const mimeTypes = [
    "video/mp4;codecs=avc1.640028,mp4a.40.2",
    "video/mp4",
    "video/webm;codecs=vp9,opus",
    "video/webm;codecs=vp8,opus",
    "video/webm",
];

/**
 * `width`/`height` give the output size; 0 records `target` at its captured size.
 * `zoom` above 1 zooms in on typing and clicks, moving as `smooth` says.
 */
export async function startRecording(target: HTMLElement, width: number, height: number, withMic: boolean, zoom = 1, smooth: Smoothness = "smooth"): Promise<void> {
    if (session) return;
    let display: MediaStream | null = null;
    let mic: MediaStream | null = null;
    try {
        const dpr = devicePixelRatio || 1;
        display = await navigator.mediaDevices.getDisplayMedia({
            video: { displaySurface: "browser", frameRate: 30, width: { ideal: innerWidth * dpr }, height: { ideal: innerHeight * dpr } },
            audio: false,
            preferCurrentTab: true,
            selfBrowserSurface: "include",
        } as DisplayMediaStreamOptions);
        if (withMic) mic = await navigator.mediaDevices.getUserMedia({ audio: true }).catch(() => null);
    } catch (err) {
        display?.getTracks().forEach((t) => t.stop());
        // Canceling the picker isn't an error.
        dispatchEvent(new Event((err as Error).name === "NotAllowedError" ? "pg-record-stop" : "pg-record-error"));
        return;
    }

    const video = document.createElement("video");
    video.muted = true;
    video.playsInline = true;
    video.srcObject = display;
    // In the page, but unseen: a detached video may not decode frames.
    video.style.cssText = "position:fixed;left:0;top:0;width:2px;height:2px;opacity:0;pointer-events:none";
    document.body.appendChild(video);
    await video.play().catch(() => {});

    const follow = zoom > 1 ? autoZoom(target, zoom, smoothness[smooth] ?? smoothness.smooth) : null;
    const crop = () => {
        // The capture is the viewport, possibly scaled.
        const scale = video.videoWidth / innerWidth;
        const r = follow ? follow.view() : target.getBoundingClientRect();
        return { x: r.left * scale, y: r.top * scale, w: r.width * scale, h: r.height * scale };
    };
    const even = (n: number) => Math.max(2, Math.round(n / 2) * 2);
    const first = crop();
    const canvas = document.createElement("canvas");
    canvas.width = even(width || first.w);
    canvas.height = even(height || first.h);
    const ctx = canvas.getContext("2d")!;

    // A timer, not requestVideoFrameCallback, which may never fire for a hidden video and
    // left the recording without frames.
    const draw = () => {
        const c = crop();
        if (video.videoWidth > 0 && c.w > 0 && c.h > 0) {
            // Fit, so a frame that changed shape mid-recording isn't stretched.
            const s = Math.min(canvas.width / c.w, canvas.height / c.h);
            const w = c.w * s;
            const h = c.h * s;
            ctx.fillStyle = "#000";
            ctx.fillRect(0, 0, canvas.width, canvas.height);
            ctx.drawImage(video, c.x, c.y, c.w, c.h, (canvas.width - w) / 2, (canvas.height - h) / 2, w, h);
        }
    };

    const stream = new MediaStream([...canvas.captureStream(30).getVideoTracks(), ...(mic?.getAudioTracks() ?? [])]);
    const mimeType = mimeTypes.find((t) => MediaRecorder.isTypeSupported(t)) ?? "";
    const recorder = new MediaRecorder(stream, { mimeType, videoBitsPerSecond: 8_000_000 });
    const chunks: Blob[] = [];
    recorder.ondataavailable = (e) => e.data.size > 0 && chunks.push(e.data);
    recorder.onstop = () => {
        stream.getTracks().forEach((t) => t.stop());
        const blob = new Blob(chunks, { type: recorder.mimeType || "video/webm" });
        if (blob.size > 0) download(blob);
        dispatchEvent(new Event("pg-record-stop"));
    };

    draw();
    session = { display, mic, recorder, video, timer: window.setInterval(draw, 1000 / 30), stopped: false, cleanup: () => follow?.stop() };
    // The browser's own "Stop sharing" ends the recording too.
    display.getVideoTracks()[0]?.addEventListener("ended", stopRecording);
    recorder.start(1000);
    dispatchEvent(new Event("pg-record-start"));
}

export function stopRecording(): void {
    const s = session;
    if (!s || s.stopped) return;
    s.stopped = true;
    session = null;
    clearInterval(s.timer);
    s.cleanup();
    s.display.getTracks().forEach((t) => t.stop());
    s.mic?.getTracks().forEach((t) => t.stop());
    s.video.srcObject = null;
    s.video.remove();
    if (s.recorder.state !== "inactive") s.recorder.stop();
}

type View = { left: number; top: number; width: number; height: number };

// Follows the caret while typing and the pointer on clicks; Run zooms back out to show the result.
function autoZoom(target: HTMLElement, zoom: number, feel: { spring: number; deadzone: number }) {
    const r0 = target.getBoundingClientRect();
    let focus = { x: r0.left + r0.width / 2, y: r0.top + r0.height / 2 };
    // Where the view is headed, and where it is; `v*` are its velocities.
    const goal = { ...focus, z: 1 };
    const cur = { ...focus, z: 1, vx: 0, vy: 0, vz: 0 };
    let active = 0;
    let caret = false;
    let wasOn = false;
    let last = performance.now();

    const isRun = (el: EventTarget | null) => el instanceof Element && !!el.closest("#pg-run-btn, .pg-browser-run, .pg-http-send");
    const onKey = (e: KeyboardEvent) => {
        if ((e.metaKey || e.ctrlKey) && e.key === "Enter") {
            active = 0;
            return;
        }
        if (e.key === "Shift" || e.key === "Meta" || e.key === "Control" || e.key === "Alt") return;
        active = performance.now();
        caret = true;
    };
    const onPointer = (e: PointerEvent) => {
        if (isRun(e.target)) {
            active = 0;
            return;
        }
        focus = { x: e.clientX, y: e.clientY };
        active = performance.now();
        caret = e.target instanceof Element && !!e.target.closest(".cm-editor");
    };
    addEventListener("keydown", onKey, true);
    addEventListener("pointerdown", onPointer, true);

    const caretPoint = () => {
        const editor = document.activeElement?.closest(".cm-editor");
        const rect = editor?.querySelector(".cm-cursor-primary, .cm-cursor")?.getBoundingClientRect();
        return rect && rect.height > 0 ? { x: rect.left, y: rect.top + rect.height / 2 } : null;
    };

    const clamp = (v: number, lo: number, hi: number) => Math.min(Math.max(v, lo), Math.max(lo, hi));

    // Semi-implicit Euler in small steps keeps the spring stable at any frame gap.
    const step = (dt: number) => {
        const w = feel.spring;
        const pull = (p: number, v: number, g: number) => v + (w * w * (g - p) - 2 * w * v) * dt;
        cur.vx = pull(cur.x, cur.vx, goal.x);
        cur.vy = pull(cur.y, cur.vy, goal.y);
        cur.vz = pull(cur.z, cur.vz, goal.z);
        cur.x += cur.vx * dt;
        cur.y += cur.vy * dt;
        cur.z += cur.vz * dt;
    };

    return {
        view(): View {
            const t = performance.now();
            let dt = Math.min(0.1, (t - last) / 1000);
            last = t;
            const r = target.getBoundingClientRect();
            const on = active > 0 && t - active < zoomHoldMs;
            if (on && caret) focus = caretPoint() ?? focus;

            goal.z = on ? zoom : 1;
            const halfW = r.width / goal.z / 2;
            const halfH = r.height / goal.z / 2;
            if (!on) {
                goal.x = r.left + r.width / 2;
                goal.y = r.top + r.height / 2;
            } else if (!wasOn || Math.abs(focus.x - goal.x) > halfW * feel.deadzone || Math.abs(focus.y - goal.y) > halfH * feel.deadzone) {
                // Re-centre only when the focus leaves the middle of the shot, so small moves don't pan.
                goal.x = focus.x;
                goal.y = focus.y;
            }
            wasOn = on;
            // Clamped before easing, so the view never chases a point it can't reach.
            goal.x = clamp(goal.x, r.left + halfW, r.right - halfW);
            goal.y = clamp(goal.y, r.top + halfH, r.bottom - halfH);

            while (dt > 0) {
                const h = Math.min(dt, 1 / 120);
                step(h);
                dt -= h;
            }

            const z = Math.max(1, cur.z);
            const width = r.width / z;
            const height = r.height / z;
            const cx = clamp(cur.x, r.left + width / 2, r.right - width / 2);
            const cy = clamp(cur.y, r.top + height / 2, r.bottom - height / 2);
            return { left: cx - width / 2, top: cy - height / 2, width, height };
        },
        stop() {
            removeEventListener("keydown", onKey, true);
            removeEventListener("pointerdown", onPointer, true);
        },
    };
}

function download(blob: Blob): void {
    const ext = blob.type.includes("mp4") ? "mp4" : "webm";
    const stamp = new Date().toISOString().slice(0, 19).replace(/[T:]/g, "-");
    const a = document.createElement("a");
    a.href = URL.createObjectURL(blob);
    a.download = `ziex-playground-${stamp}.${ext}`;
    a.click();
    setTimeout(() => URL.revokeObjectURL(a.href), 10_000);
}
