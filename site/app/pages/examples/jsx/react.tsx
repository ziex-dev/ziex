import { useState } from "react";

export function ReactCounter({ initial }: { initial: number }) {
    const [count, setCount] = useState(initial);

    return (
        <form>
            <button type="button" onClick={() => setCount(count - 1)}>Decrement</button>
            <button className="example-primary" type="button" onClick={() => setCount(count + 1)}>Increment</button>
            <p className="example-status">Count: {count}</p>
        </form>
    );
}

export function ReactDouble({ value }: { value: number }) {
    return <p className="example-status">Doubled in React: {value * 2}</p>;
}
