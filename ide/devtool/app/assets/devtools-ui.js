// Applied before the wasm loads, so the first paint has the saved theme and pane size.
(function () {
  try {
    var dark = (+(localStorage.getItem('zx-devtool-theme-dark') || 1)) >= 1;
    var root = document.documentElement;
    root.setAttribute('data-theme', dark ? 'dark' : 'light');
    root.style.colorScheme = dark ? 'dark' : 'light';
    var pct = parseFloat(localStorage.getItem('zx-devtool-tree-pane-pct'));
    if (isFinite(pct)) root.style.setProperty('--zx-tree-pane-pct', String(Math.max(15, Math.min(85, pct))));
  } catch (_) {}
})();
