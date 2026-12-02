(() => {
document.currentScript?.remove();
const START = /^\??start\s+name="([^"]+)"/, END = /^\??end\b/;
const text = (n) => n.nodeType === 7 ? n.target + " " + n.data : n.data;
const range = (name) => {
  const w = document.createTreeWalker(document, 0xC0);
  let start = null, depth = 0;
  for (let n; (n = w.nextNode());) {
    const t = text(n);
    if (!start) { const m = START.exec(t); if (m && m[1] === name) start = n; }
    else if (START.test(t)) depth++;
    else if (END.test(t)) { if (!depth) return [start, n]; depth--; }
  }
  return start && [start, null];
};
const apply = (t) => {
  const r = range(t.getAttribute("for"));
  t.remove();
  if (!r) return;
  const g = document.createRange();
  g.setStartBefore(r[0]);
  if (r[1]) g.setEndAfter(r[1]); else g.setEndAfter(r[0].parentNode.lastChild);
  g.deleteContents();
  g.insertNode(t.content);
};
const run = (all) => { for (const t of document.querySelectorAll("body > template[for]")) if (all || t.nextSibling) apply(t); };
const mo = new MutationObserver(() => run(false));
mo.observe(document.body, { childList: true });
document.addEventListener("DOMContentLoaded", () => { mo.disconnect(); run(true); });
})();
