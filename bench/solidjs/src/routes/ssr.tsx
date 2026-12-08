import { useSearchParams } from "@solidjs/router"

function Item(props: { v: number; i: number }) {
    return <div>SSR {props.v}-{props.i}</div>;
}

export default function Ssr() {
    const [params] = useSearchParams();
    const n = Number.parseInt(String(params.n ?? ""), 10) || 0;
    const arr = new Array(50).fill(n);

    return (
        <main>
            {arr.map((v, i) => <Item v={v} i={i} />)}
        </main>
    );
}

// Prevent static optimization
export const prerender = false;
