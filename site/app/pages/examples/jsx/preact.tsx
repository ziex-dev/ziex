/** @jsxImportSource preact */
import { useState } from "preact/hooks";

export function PreactCounter({ initial }: { initial: number }) {
    const [count, setCount] = useState(initial);

    return (
        <form>
            <button type="button" onClick={() => setCount(count - 1)}>Decrement</button>
            <button class="example-primary" type="button" onClick={() => setCount(count + 1)}>Increment</button>
            <p class="example-status">Count: {count}</p>
        </form>
    );
}
