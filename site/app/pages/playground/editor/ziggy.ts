// Ziggy for the tutorial camera, after the home page's crawler (pages/home/mascots.zig):
// walks the frame's top edge from outside, or its bottom edge from inside.

export type ZiggyPlace = "top" | "bottom";
export type ZiggyMood = "building" | "success" | "failure" | "crash";

const src = "/assets/branding/mascots/ziggy/ziggy-animated.svg";
// Ziggy's artboard is 379 × 316; the feet touch the ground around (171, 294).
const aspect = 316 / 379;
const footX = 0.45;
const footY = 0.93;
const hug = 0.09;
const speed = 40;
const stopChance = 0.7;
const waveChance = 0.75;
// How far round each bottom corner Ziggy walks, so it stays on the floor.
const floorArc = Math.PI / 4;

type Pose = "ziggy" | "ziggy is-crawling" | "ziggy is-looking" | "ziggy is-looking is-waving";
type Mood = "happy" | "worried" | "thinking";
type Step = { pose: Pose; ms: number; mood?: Mood };

const lines: Record<ZiggyMood, ((detail: string) => string)[]> = {
    building: [() => "Building…", () => "Compiling…", () => "Hmm, let me see…"],
    success: [(d) => `Built in ${d}!`, (d) => `Woohoo! ${d}`, (d) => `Ship it! (${d})`, () => "Looking good!"],
    failure: [() => "Oops, it didn't build", () => "Uh oh, check the output", () => "Hmm, that's not right"],
    crash: [() => "The server crashed!", () => "Yikes, it crashed"],
};
const confettiColors = ["#f7a41d", "#00d9ff", "#7ee787", "#ff7b72", "#d2a8ff", "#ffffff"];

function pick<T>(xs: T[]): T {
    return xs[Math.floor(Math.random() * xs.length)]!;
}
type Point = { x: number; y: number; a: number; flat: boolean };
type Path = { total: number; flatStart: number; flatLen: number; at(s: number): Point };
type Layer = { el: HTMLElement; svg: Element };

let svgText: Promise<string> | null = null;

export class Ziggy {
    private layers: Layer[] = [];
    private bubble: HTMLElement | null = null;
    private bubbleTimer = 0;
    private at = { x: 0, y: 0 };
    private s = -1;
    private dir = 1;
    private facing = 1;
    private last = performance.now();
    private raf = 0;
    private routine: { steps: Step[]; i: number; start: number; turn?: { from: number; to: number } } | null = null;
    private stopAt: number | null = null;
    private wasFlat = true;
    private readonly reduced = matchMedia("(prefers-reduced-motion: reduce)").matches;
    private destroyed = false;

    constructor(private box: HTMLElement, private place: ZiggyPlace) {
        svgText ??= fetch(src).then((r) => (r.ok ? r.text() : ""));
        void svgText.then((svg) => {
            if (this.destroyed || !svg) return;
            this.build(svg);
            this.raf = requestAnimationFrame(this.frame);
        });
    }

    setPlace(place: ZiggyPlace): void {
        if (place === this.place) return;
        this.place = place;
        this.s = -1;
        void svgText?.then((svg) => !this.destroyed && svg && this.build(svg));
    }

    destroy(): void {
        this.destroyed = true;
        cancelAnimationFrame(this.raf);
        clearTimeout(this.bubbleTimer);
        this.layers.forEach((l) => l.el.remove());
        this.layers = [];
        this.bubble?.remove();
        this.bubble = null;
    }

    react(mood: ZiggyMood, detail: string): void {
        if (this.layers.length === 0) return;
        const line = pick(lines[mood])(detail);
        switch (mood) {
            // Until the build ends.
            case "building":
                this.run([{ pose: "ziggy is-looking", mood: "thinking", ms: 120_000 }]);
                this.say(line, 120_000);
                break;
            case "success":
                this.run([{ pose: "ziggy is-looking", mood: "happy", ms: 2400 }, { pose: "ziggy", ms: 250 }]);
                this.confetti();
                this.say(line, 2800);
                break;
            case "failure":
            case "crash":
                this.run([{ pose: "ziggy is-looking", mood: "worried", ms: 3000 }, { pose: "ziggy", ms: 250 }]);
                this.say(line, 3400);
                break;
        }
    }

    private say(text: string, ms: number): void {
        const b = this.bubble;
        if (!b) return;
        b.textContent = text;
        b.classList.add("is-shown");
        clearTimeout(this.bubbleTimer);
        this.bubbleTimer = window.setTimeout(() => b.classList.remove("is-shown"), ms);
        this.place_();
    }

    private confetti(): void {
        if (this.reduced) return;
        for (let i = 0; i < 18; i++) {
            const c = document.createElement("span");
            c.className = "pg-confetti";
            // Upward, from about Ziggy's middle: it stands upright in both places.
            const angle = -Math.PI / 2 + (Math.random() - 0.5) * Math.PI * 0.9;
            const dist = 30 + Math.random() * 50;
            c.style.cssText = `left:${this.at.x}px;top:${this.at.y - 20}px;background:${pick(confettiColors)};` +
                `--dx:${Math.cos(angle) * dist}px;--dy:${Math.sin(angle) * dist}px;--r:${(Math.random() - 0.5) * 720}deg;` +
                `animation-delay:${Math.random() * 120}ms`;
            this.box.appendChild(c);
            setTimeout(() => c.remove(), 1500);
        }
    }

    // On top, only the near legs are drawn over the frame; the rest of Ziggy stays behind it.
    private build(svg: string): void {
        this.layers.forEach((l) => l.el.remove());
        if (!this.bubble) {
            this.bubble = document.createElement("div");
            this.bubble.className = "pg-ziggy-bubble";
            this.bubble.setAttribute("role", "status");
            this.box.appendChild(this.bubble);
        }
        this.bubble.classList.toggle("is-below", this.place === "top");
        const names = this.place === "top" ? ["back", "front"] : ["whole"];
        this.layers = names.map((name) => {
            const el = document.createElement("div");
            el.className = `pg-ziggy pg-ziggy--${name}`;
            if (name === "front") el.setAttribute("aria-hidden", "true");
            else {
                el.setAttribute("role", "img");
                el.setAttribute("aria-label", "Ziggy the Ziguana");
            }
            el.innerHTML = svg;
            const svgEl = el.firstElementChild ?? el;
            svgEl.setAttribute("width", "100%");
            svgEl.setAttribute("height", "100%");
            el.addEventListener("click", () => this.greet(true));
            this.box.appendChild(el);
            return { el, svg: svgEl };
        });
        this.setPose(this.walkPose());
        this.place_();
    }

    private size(): number {
        return Math.round(Math.min(64, Math.max(40, this.box.clientWidth * 0.16)));
    }

    private path(): Path {
        const w = this.box.clientWidth;
        const h = this.box.clientHeight;
        const frame = this.box.querySelector<HTMLElement>(".pg-camera-frame");
        const raw = frame ? getComputedStyle(frame).borderTopLeftRadius : "0";
        const radius = raw.endsWith("%") ? (parseFloat(raw) / 100) * w : parseFloat(raw) || 0;
        const r = Math.min(radius, w / 2, h / 2);
        const flat = Math.max(0, w - 2 * r);
        const corner = (cx: number, cy: number, deg: number, a: number): Point => {
            const rad = (deg * Math.PI) / 180;
            return { x: cx + r * Math.cos(rad), y: cy + r * Math.sin(rad), a, flat: false };
        };

        if (this.place === "top") {
            // Over the top-left corner, along the top, down the top-right corner.
            const arc = (Math.PI / 2) * r;
            return {
                total: 2 * arc + flat,
                flatStart: arc,
                flatLen: flat,
                at(s) {
                    if (s < arc) {
                        const deg = 180 + (s / (arc || 1)) * 90;
                        return corner(r, r, deg, deg + 90);
                    }
                    if (s <= arc + flat) return { x: r + s - arc, y: 0, a: 0, flat: true };
                    const deg = -90 + ((s - arc - flat) / (arc || 1)) * 90;
                    return corner(w - r, r, deg, deg + 90);
                },
            };
        }

        // On the floor inside the frame: a little way round each bottom corner.
        const arc = floorArc * r;
        const span = (floorArc * 180) / Math.PI;
        return {
            total: 2 * arc + flat,
            flatStart: arc,
            flatLen: flat,
            at(s) {
                if (s < arc) {
                    const deg = 90 + span - (s / (arc || 1)) * span;
                    return corner(r, h - r, deg, deg - 90);
                }
                if (s <= arc + flat) return { x: r + s - arc, y: h, a: 0, flat: true };
                const deg = 90 - ((s - arc - flat) / (arc || 1)) * span;
                return corner(w - r, h - r, deg, deg - 90);
            },
        };
    }

    private setPose(pose: Pose, mood?: Mood): void {
        this.layers.forEach((l) => {
            l.svg.setAttribute("class", pose);
            for (const m of ["happy", "worried", "thinking"]) l.el.classList.toggle(`is-${m}`, m === mood);
        });
    }

    private walkPose(): Pose {
        return this.reduced ? "ziggy" : "ziggy is-crawling";
    }

    private run(steps: Step[], turn?: { from: number; to: number }): void {
        // An interrupted turn still ends facing the new way.
        const prev = this.routine?.turn;
        if (prev) {
            this.facing = prev.to;
            this.dir = prev.to;
        }
        this.routine = { steps, i: 0, start: performance.now(), turn };
        this.setPose(steps[0]!.pose, steps[0]!.mood);
    }

    private greet(wave: boolean): void {
        this.run(
            wave
                ? [{ pose: "ziggy is-looking", ms: 650 }, { pose: "ziggy is-looking is-waving", ms: 1650 }, { pose: "ziggy is-looking", ms: 500 }, { pose: "ziggy", ms: 250 }]
                : [{ pose: "ziggy is-looking", ms: 650 }, { pose: "ziggy is-looking", ms: 1100 }, { pose: "ziggy", ms: 250 }],
        );
    }

    // Pause, then ease round over 320ms while walking.
    private turnAround(): void {
        this.run([{ pose: "ziggy", ms: 300 }, { pose: "ziggy is-crawling", ms: 320 }], { from: this.facing, to: -this.dir });
    }

    private advance(t: number): void {
        const r = this.routine;
        if (!r) return;
        if (r.turn && r.i === 1) {
            const k = Math.min(1, (t - r.start) / 320);
            this.facing = r.turn.from + (r.turn.to - r.turn.from) * (0.5 - Math.cos(Math.PI * k) / 2);
        }
        if (t - r.start < r.steps[r.i]!.ms) return;
        r.i++;
        r.start = t;
        if (r.i < r.steps.length) return this.setPose(r.steps[r.i]!.pose, r.steps[r.i]!.mood);
        if (r.turn) {
            this.facing = r.turn.to;
            this.dir = r.turn.to;
            this.wasFlat = false;
        }
        this.routine = null;
        this.setPose(this.walkPose());
    }

    private frame = (t: number): void => {
        if (this.destroyed) return;
        const dt = Math.min(0.05, (t - this.last) / 1000);
        this.last = t;
        this.advance(t);
        const p = this.path();
        if (this.s < 0) this.s = p.flatStart + p.flatLen * (this.reduced ? 0.7 : 0.2);
        if (!this.reduced && !this.routine && p.total > 0) {
            this.s += speed * dt * this.dir;
            const onFlat = p.at(this.s).flat;
            // Stepping onto the flat part: maybe stop somewhere along it.
            if (onFlat && !this.wasFlat && Math.random() < stopChance) {
                const f = 0.25 + Math.random() * 0.5;
                this.stopAt = p.flatStart + p.flatLen * (this.dir > 0 ? f : 1 - f);
            }
            this.wasFlat = onFlat;
            if (this.stopAt !== null && (this.dir > 0 ? this.s >= this.stopAt : this.s <= this.stopAt)) {
                this.s = this.stopAt;
                this.stopAt = null;
                this.greet(Math.random() < waveChance);
            } else if (this.s >= p.total || this.s <= 0) {
                this.s = Math.min(Math.max(this.s, 0), p.total);
                this.turnAround();
            }
        }
        this.place_(p);
        this.raf = requestAnimationFrame(this.frame);
    };

    // Inside the frame: under the top edge, or over Ziggy on the floor.
    private placeBubble(x: number, y: number, height: number): void {
        const b = this.bubble;
        if (!b || !b.classList.contains("is-shown")) return;
        const w = this.box.clientWidth;
        const half = b.offsetWidth / 2;
        const left = Math.min(Math.max(x, half + 4), Math.max(half + 4, w - half - 4));
        const top = this.place === "top" ? y + 10 : y - height - 8;
        b.style.left = `${left}px`;
        b.style.top = `${top}px`;
        b.style.setProperty("--tail", `${x - left + half}px`);
    }

    private place_(p = this.path()): void {
        const size = this.size();
        const pt = p.at(Math.min(Math.max(this.s, 0), p.total));
        // Sink into the edge along Ziggy's own "down", so the feet tuck behind the frame.
        const sink = this.place === "top" ? size * hug : 0;
        const rad = (pt.a * Math.PI) / 180;
        const x = pt.x - Math.sin(rad) * sink;
        const y = pt.y + Math.cos(rad) * sink;
        this.at = { x: pt.x, y: pt.y };
        this.placeBubble(pt.x, pt.y, size * aspect);
        for (const l of this.layers) {
            const st = l.el.style;
            st.width = `${size}px`;
            st.height = `${size * aspect}px`;
            st.transformOrigin = `${size * footX}px ${size * aspect * footY}px`;
            st.transform = `translate(${x - size * footX}px, ${y - size * aspect * footY}px) rotate(${pt.a}deg) scaleX(${this.facing})`;
        }
    }
}
