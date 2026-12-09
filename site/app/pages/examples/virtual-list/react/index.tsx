import React, { useEffect, useState } from "react";
import { flushSync } from "react-dom";
import { createRoot } from "react-dom/client";

const ROW_COUNT = 1_000_000 * 2;
const DOM_ROWS = 2000;
const ROW_H = 32;
const VIEWPORT_H = 480;

const SPACER_PX = 8_000_000;
const SCROLL_SCALE = (ROW_COUNT * ROW_H - VIEWPORT_H) / (SPACER_PX - VIEWPORT_H);

type Sort = "id" | "amount_asc" | "amount_desc";
const SORT_LABELS: Record<Sort, string> = { id: "By ID", amount_asc: "Amount ↑", amount_desc: "Amount ↓" };

function VirtualGrid() {
    const [sort, setSort] = useState<Sort>("id");
    const [sortMs, setSortMs] = useState(-1);
    const [tick, setTick] = useState(0);
    useEffect(() => startLoop(setTick), []);

    const virtualTop = scrollPx * SCROLL_SCALE;
    const first = Math.floor(virtualTop / ROW_H);
    const start = Math.min(Math.max(first - (DOM_ROWS - VIEWPORT_H / ROW_H) / 2, 0), ROW_COUNT - DOM_ROWS) | 0;
    const shift = start * ROW_H - virtualTop;

    const onSort = (next: Sort) => {
        const t0 = performance.now();
        sortRows(next);
        setSortMs(performance.now() - t0);
        setSort(next);
    };

    const rows = [];
    for (let pos = start; pos < start + DOM_ROWS; pos++) {
        rows.push(<Row key={pos - start} index={rowAt(pos)} tick={tick} />);
    }

    return (
        <div className="vg">
            <div className="vg-sort" role="group" aria-label="Sort">
                {(Object.keys(SORT_LABELS) as Sort[]).map((s) => (
                    <button key={s} className={sort === s ? "demo-button demo-button-primary" : "demo-button"} onClick={() => onSort(s)}>{SORT_LABELS[s]}</button>
                ))}
            </div>

            <div className="vg-stats">
                <span>{ROW_COUNT} rows · {DOM_ROWS} in DOM · from #{first + 1}</span>
                {sortMs >= 0 && <span>sort {sortMs.toFixed(1)}ms</span>}
                <output id="vg-meter" className="vg-live"></output>
            </div>

            <div className="vg-grid">
                <div className="vg-row vg-head">
                    <span>#</span>
                    <span>Name</span>
                    <span>City</span>
                    <span>Status</span>
                    <span className="vg-num">Amount</span>
                </div>
                <div className="vg-scroll" onScroll={(e) => (scrollPx = e.currentTarget.scrollTop)}>
                    <div style={{ height: `${SPACER_PX}px` }}>
                        <div className="vg-window">
                            <div style={{ transform: `translateY(${shift.toFixed(2)}px)` }}>{rows}</div>
                        </div>
                    </div>
                </div>
            </div>
        </div>
    );
}

function Row({ index, tick }: { index: number; tick: number }) {
    const h = hash(index);
    const c = liveCents(h, tick);
    const status = STATUSES[(h >>> 12) & 3];

    return (
        <div className={index % 2 === 0 ? "vg-row" : "vg-row vg-odd"}>
            <span className="vg-id">{index + 1}</span>
            <span>{FIRST_NAMES[h & 15]} {LAST_NAMES[(h >>> 4) & 15]}</span>
            <span>{CITIES[(h >>> 8) % CITIES.length]}</span>
            <span><i className={`vg-status vg-status-${status}`}>{status}</i></span>
            <span className="vg-num">${Math.floor(c / 100)}.{String(c % 100).padStart(2, "0")}</span>
        </div>
    );
}

const FIRST_NAMES = ["Ada", "Linus", "Grace", "Ken", "Barbara", "Dennis", "Margaret", "Alan", "Frances", "Edsger", "Radia", "Niklaus", "Hedy", "Donald", "Katherine", "Bjarne"];
const LAST_NAMES = ["Lovelace", "Torvalds", "Hopper", "Thompson", "Liskov", "Ritchie", "Hamilton", "Turing", "Allen", "Dijkstra", "Perlman", "Wirth", "Lamarr", "Knuth", "Johnson", "Stroustrup"];
const CITIES = ["Dhaka", "Berlin", "Tokyo", "Lagos", "Lima", "Oslo", "Austin", "Seoul", "Nairobi", "Lisbon", "Hanoi", "Toronto"];
const STATUSES = ["active", "pending", "paused", "churned"];

function hash(i: number): number {
    let x = (i + 0x9e3779b9) >>> 0;
    x = Math.imul(x ^ (x >>> 16), 0x85ebca6b) >>> 0;
    x = Math.imul(x ^ (x >>> 13), 0xc2b2ae35) >>> 0;
    return (x ^ (x >>> 16)) >>> 0;
}

function liveCents(h: number, tick: number): number {
    const step = ((h >>> 20) & 255) + 1;
    return ((h % 1_000_000) + tick * step) % 1_000_000;
}

const keys = new Float64Array(ROW_COUNT);
let order: Uint32Array | null = null;

function rowAt(pos: number): number {
    return order ? order[pos] : pos;
}

function sortRows(sort: Sort) {
    for (let id = 0; id < ROW_COUNT; id++) {
        const amount = hash(id) % 1_000_000;
        keys[id] = sort === "id" ? id
            : sort === "amount_asc" ? amount * 1048576 + id
            : (999_999 - amount) * 1048576 + id;
    }
    keys.sort();
    order ??= new Uint32Array(ROW_COUNT);
    for (let i = 0; i < ROW_COUNT; i++) order[i] = keys[i] % 1048576;
}

let scrollPx = 0;

function startLoop(setTick: React.Dispatch<React.SetStateAction<number>>) {
    let id = 0;
    scrollPx = 0;
    meter.start = performance.now();
    const onFrame = () => {
        const t0 = performance.now();
        flushSync(() => setTick((t) => t + 1));
        meter.frame(t0, performance.now() - t0);
        id = requestAnimationFrame(onFrame);
    };
    id = requestAnimationFrame(onFrame);
    return () => cancelAnimationFrame(id);
}

const meter = {
    start: 0,
    last: 0,
    frames: 0,
    worst: 0,
    renderSum: 0,
    renderMax: 0,

    frame(t: number, render: number) {
        if (this.last > 0) this.worst = Math.max(this.worst, t - this.last);
        this.last = t;
        this.frames++;
        this.renderSum += render;
        this.renderMax = Math.max(this.renderMax, render);
        if (t - this.start < 500) return;

        const n = this.frames;
        document.getElementById("vg-meter")!.textContent =
            `${Math.round((n * 1000) / (t - this.start))} fps · worst frame ${this.worst.toFixed(1)}ms · render ${(this.renderSum / n).toFixed(2)}ms avg, ${this.renderMax.toFixed(2)}ms max`;
        Object.assign(this, { start: t, last: t, frames: 0, worst: 0, renderSum: 0, renderMax: 0 });
    },
};

const container = document.getElementById("vg-root")!;
const root = createRoot(container);
root.render(<VirtualGrid />);

// Segment navigation removes the page without unloading this module: unmount with it.
const watch = () => (container.isConnected ? requestAnimationFrame(watch) : root.unmount());
requestAnimationFrame(watch);
