function Item({ v, i }) {
  return <div>SSR {v}-{i}</div>;
}

export default async function HelloSsr({ searchParams }) {
  const n = Number.parseInt((await searchParams).n, 10) || 0;
  const arr = new Array(50).fill(n);

  return (
    <main>
      {arr.map((v, i) => (
        <Item v={v} i={i} />
      ))}
    </main>
  );
}

export const dynamic = "force-dynamic";
