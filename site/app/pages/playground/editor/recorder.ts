// Tutorial mode's recorder: captures this tab, crops it to `target` and downloads the video.
// Announces itself with `pg-record-start`, `pg-record-stop` and `pg-record-error`.

type Session = {
    display: MediaStream;
    mic: MediaStream | null;
    recorder: MediaRecorder;
    video: HTMLVideoElement;
    timer: number;
    stopped: boolean;
};

let session: Session | null = null;

const mimeTypes = [
    "video/mp4;codecs=avc1.640028,mp4a.40.2",
    "video/mp4",
    "video/webm;codecs=vp9,opus",
    "video/webm;codecs=vp8,opus",
    "video/webm",
];

/** `width`/`height` give the output size; 0 records `target` at its captured size. */
export async function startRecording(target: HTMLElement, width: number, height: number, withMic: boolean): Promise<void> {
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

    const crop = () => {
        // The capture is the viewport, possibly scaled.
        const scale = video.videoWidth / innerWidth;
        const r = target.getBoundingClientRect();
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
    session = { display, mic, recorder, video, timer: window.setInterval(draw, 1000 / 30), stopped: false };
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
    s.display.getTracks().forEach((t) => t.stop());
    s.mic?.getTracks().forEach((t) => t.stop());
    s.video.srcObject = null;
    s.video.remove();
    if (s.recorder.state !== "inactive") s.recorder.stop();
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
