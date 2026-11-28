// React twin of bench/ziex/app/pages/js-framework-benchmark/csr/page.zx: same
// markup, ids, data and RNG, so test/e2e/specs/bench/csr-perf.spec.ts drives both.
// `?memo` wraps Row in React.memo (as the official js-framework-benchmark entry
// does); without it every row re-renders, like Ziex.
import React, { memo, useCallback, useState } from "react";
import { createRoot } from "react-dom/client";

type Item = { id: number; label: string };

const adjectives = ["pretty", "large", "big", "small", "tall", "short", "long", "handsome", "plain", "quaint", "clean", "elegant", "easy", "angry", "crazy", "helpful", "mushy", "odd", "unsightly", "adorable", "important", "inexpensive", "cheap", "expensive", "fancy"];
const colours = ["red", "yellow", "blue", "green", "pink", "brown", "purple", "brown", "white", "black", "orange"];
const nouns = ["table", "chair", "house", "bbq", "desk", "car", "pony", "cookie", "sandwich", "burger", "pizza", "mouse", "keyboard"];

// Same LCG as the Ziex page (u32 wrapping).
let seed = 12345;
const random = (max: number) => {
    seed = (Math.imul(seed, 1103515245) + 12345) >>> 0;
    return seed % max;
};

let nextId = 1;
const buildRows = (count: number): Item[] =>
    Array.from({ length: count }, () => ({
        id: nextId++,
        label: `${adjectives[random(adjectives.length)]} ${colours[random(colours.length)]} ${nouns[random(nouns.length)]}`,
    }));

type RowProps = { item: Item; selected: boolean; onSelect: (id: number) => void; onRemove: (id: number) => void };

function RowImpl({ item, selected, onSelect, onRemove }: RowProps) {
    return (
        <tr className={selected ? "danger" : ""}>
            <td className="col-md-1">{item.id}</td>
            <td className="col-md-4">
                <a onClick={() => onSelect(item.id)}>{item.label}</a>
            </td>
            <td className="col-md-1">
                <a onClick={() => onRemove(item.id)}>
                    <span className="glyphicon glyphicon-remove" aria-hidden="true"></span>
                </a>
            </td>
            <td className="col-md-6"></td>
        </tr>
    );
}

const Row = new URLSearchParams(location.search).has("memo") ? memo(RowImpl) : RowImpl;

function Button({ id, title, onClick }: { id: string; title: string; onClick: () => void }) {
    return (
        <div className="col-sm-6 smallpad">
            <button type="button" className="btn btn-primary btn-block" id={id} onClick={onClick}>
                {title}
            </button>
        </div>
    );
}

function App() {
    const [items, setItems] = useState<Item[]>([]);
    const [selected, setSelected] = useState(0);

    const onSelect = useCallback((id: number) => setSelected(id), []);
    const onRemove = useCallback((id: number) => setItems((xs) => xs.filter((x) => x.id !== id)), []);

    return (
        <div className="container">
            <div className="jumbotron">
                <div className="row">
                    <div className="col-md-6">
                        <h1>React Client-Side keyed</h1>
                    </div>
                    <div className="col-md-6">
                        <div className="row">
                            <Button id="run" title="Create 1,000 rows" onClick={() => { setItems(buildRows(1000)); setSelected(0); }} />
                            <Button id="runlots" title="Create 10,000 rows" onClick={() => { setItems(buildRows(10000)); setSelected(0); }} />
                            <Button id="add" title="Append 1,000 rows" onClick={() => setItems((xs) => xs.concat(buildRows(1000)))} />
                            <Button id="update" title="Update every 10th row" onClick={() => setItems((xs) => xs.map((x, i) => (i % 10 ? x : { ...x, label: x.label + " !!!" })))} />
                            <Button id="clear" title="Clear" onClick={() => { setItems([]); setSelected(0); }} />
                            <Button
                                id="swaprows"
                                title="Swap Rows"
                                onClick={() =>
                                    setItems((xs) => {
                                        if (xs.length <= 998) return xs;
                                        const next = xs.slice();
                                        [next[1], next[998]] = [next[998]!, next[1]!];
                                        return next;
                                    })
                                }
                            />
                        </div>
                    </div>
                </div>
            </div>
            <table className="table table-hover table-striped test-data">
                <tbody>
                    {items.map((item) => (
                        <Row key={item.id} item={item} selected={item.id === selected} onSelect={onSelect} onRemove={onRemove} />
                    ))}
                </tbody>
            </table>
            <span className="preloadicon glyphicon glyphicon-remove" aria-hidden="true"></span>
        </div>
    );
}

createRoot(document.getElementById("main")!).render(<App />);
