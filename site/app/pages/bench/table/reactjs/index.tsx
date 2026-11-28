import React, { useState } from "react";
import { StrictMode } from "react";
import { createRoot } from "react-dom/client";

const ROW_COUNT = 100_000;
const rows = Array.from({ length: ROW_COUNT }, (_, i) => i);

export function TableBench() {
    const [text, setText] = useState("");

    return (
        <main>
            <h1>Table Benchmark</h1>
            <input onInput={(e) => setText(e.currentTarget.value)} placeholder="Type to re-render all rows" />
            <table>
                <tbody>
                    {rows.map((i) => (
                        <tr key={i}>
                            <td>{i}</td>
                            <td>Row {i} {text}</td>
                        </tr>
                    ))}
                </tbody>
            </table>
        </main>
    );
}



const elem = document.getElementById("root")!;
const app = (
  <StrictMode>
    <TableBench />
  </StrictMode>
);

if (import.meta.hot) {
  // With hot module reloading, `import.meta.hot.data` is persisted.
  const root = (import.meta.hot.data.root ??= createRoot(elem));
  root.render(app);
} else {
  // The hot module reloading API is not available in production.
  createRoot(elem).render(app);
}
