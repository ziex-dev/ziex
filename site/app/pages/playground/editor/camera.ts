// Tutorial mode's camera feed: beside the output, in its own tab or in a pane.

import { Ziggy, type ZiggyMood, type ZiggyPlace } from "./ziggy";

// stage (fills the host) > box (the frame's size) > frame (clips the video) + Ziggy
let stage: HTMLElement | null = null;
let box: HTMLElement | null = null;
let video: HTMLVideoElement | null = null;
let ziggy: Ziggy | null = null;
let stream: MediaStream | null = null;
// Bumped on hide, so a request still pending when the camera is turned off is dropped.
let gen = 0;
let pending = false;

/** Streams the camera into `host`; dispatches `pg-camera-error` when it can't. */
export function showCamera(host: HTMLElement, shape = "rounded", place: ZiggyPlace | "off" = "off"): void {
    if (!stage || !box || !video) {
        stage = document.createElement("div");
        box = document.createElement("div");
        box.className = "pg-camera-box";
        const frame = document.createElement("div");
        frame.className = "pg-camera-frame";
        video = document.createElement("video");
        video.className = "pg-camera-video";
        video.autoplay = true;
        video.muted = true;
        video.playsInline = true;
        frame.appendChild(video);
        box.appendChild(frame);
        stage.appendChild(box);
    }
    stage.className = `pg-camera-stage pg-camera--${shape} pg-camera-ziggy--${place}`;
    if (stage.parentNode !== host) host.appendChild(stage);

    if (place === "off") {
        ziggy?.destroy();
        ziggy = null;
    } else if (ziggy) ziggy.setPlace(place);
    else ziggy = new Ziggy(box, place);

    if (stream || pending) return;
    const id = gen;
    pending = true;
    navigator.mediaDevices
        .getUserMedia({ video: { width: { ideal: 1280 }, height: { ideal: 720 } }, audio: false })
        .then((s) => {
            pending = false;
            if (id !== gen) return s.getTracks().forEach((t) => t.stop());
            stream = s;
            if (video) video.srcObject = s;
        })
        .catch(() => {
            pending = false;
            if (id === gen) dispatchEvent(new Event("pg-camera-error"));
        });
}

export function hideCamera(): void {
    gen++;
    stream?.getTracks().forEach((t) => t.stop());
    stream = null;
    ziggy?.destroy();
    ziggy = null;
    if (video) video.srcObject = null;
    stage?.remove();
}

export function ziggyReact(mood: ZiggyMood, detail: string): void {
    ziggy?.react(mood, detail);
}
