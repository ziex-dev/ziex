// Runs in the inspected page through `inspectedWindow.eval`; panel.zig prefixes
// every call with this expression, so it installs itself once per page load.
// Elements are located as `querySelectorAll(selector)[occurrence]`, matching
// data.zig's `buildSelector` and document-order counting.
(window.__ZX_DEVTOOL__ ??= (() => {
    let overlay = null;
    let picking = false;
    let picked = null;
    let cancelled = false;
    let prevCursor = null;

    const draw = (el) => {
        const rect = el && el.nodeType === 1 ? el.getBoundingClientRect() : null;
        if (!rect || (rect.width <= 0 && rect.height <= 0)) return hide();
        if (!overlay || !overlay.isConnected) {
            overlay = document.createElement('div');
            // Outline sits outside the box, so it wraps the element's exact bounds.
            overlay.style.cssText = 'position:fixed;z-index:2147483647;pointer-events:none;' +
                'outline:2px solid #41b883;background:rgba(65,184,131,0.18);box-sizing:border-box';
            document.documentElement.appendChild(overlay);
        }
        Object.assign(overlay.style, {
            display: 'block',
            left: rect.left + 'px',
            top: rect.top + 'px',
            width: Math.max(1, rect.width) + 'px',
            height: Math.max(1, rect.height) + 'px',
        });
        return true;
    };
    const hide = () => {
        if (overlay) overlay.style.display = 'none';
        return false;
    };
    const all = (selector) => {
        try {
            return selector ? document.querySelectorAll(selector) : [];
        } catch {
            return [];
        }
    };
    const find = (selector, occurrence) => all(selector)[occurrence];

    const selectorOf = (el) => {
        const tag = el.tagName.toLowerCase();
        const id = el.getAttribute('id');
        if (id) return tag + '[id="' + id + '"]';
        const cls = el.getAttribute('class');
        return cls ? tag + '[class="' + cls + '"]' : tag;
    };
    // Clicked element up to <html>, deepest first; the panel selects the deepest
    // one that is in its tree.
    const chainOf = (el) => {
        const chain = [];
        for (let node = el; node && node.nodeType === 1 && node !== document.documentElement; node = node.parentElement) {
            const selector = selectorOf(node);
            const occurrence = Array.prototype.indexOf.call(all(selector), node);
            if (occurrence >= 0) chain.push({ selector, occurrence });
        }
        return chain;
    };

    const stopPicking = () => {
        picking = false;
        hide();
        if (prevCursor !== null) document.body.style.cursor = prevCursor;
        prevCursor = null;
    };
    document.addEventListener('mousemove', (e) => picking && draw(e.target), true);
    document.addEventListener('click', (e) => {
        if (!picking) return;
        e.preventDefault();
        e.stopPropagation();
        picked = e.target && e.target.nodeType === 1 ? chainOf(e.target) : [];
        stopPicking();
    }, true);
    document.addEventListener('keydown', (e) => {
        if (!picking || e.key !== 'Escape') return;
        e.preventDefault();
        e.stopPropagation();
        cancelled = true;
        stopPicking();
    }, true);

    return {
        highlight: (selector, occurrence) => draw(find(selector, occurrence)),

        // Scrolls into view when not fully visible, keeping the overlay on the
        // element until the smooth scroll settles.
        focus(selector, occurrence) {
            const el = find(selector, occurrence);
            if (!el) return false;
            const rect = el.getBoundingClientRect();
            const visible = rect.top >= 0 && rect.left >= 0 &&
                rect.bottom <= window.innerHeight && rect.right <= window.innerWidth;
            draw(el);
            if (visible) return true;
            el.scrollIntoView({ behavior: 'smooth', block: 'center', inline: 'nearest' });
            const start = Date.now();
            let last = null;
            let still = 0;
            const tick = () => {
                draw(el);
                const r = el.getBoundingClientRect();
                still = last && Math.abs(r.top - last.top) < 0.5 && Math.abs(r.left - last.left) < 0.5 ? still + 1 : 0;
                last = r;
                if (still < 5 && Date.now() - start < 2000) requestAnimationFrame(tick);
            };
            requestAnimationFrame(tick);
            return true;
        },

        pick(enable) {
            if (!enable) return stopPicking();
            picking = true;
            picked = null;
            cancelled = false;
            prevCursor ??= document.body.style.cursor || '';
            document.body.style.cursor = 'crosshair';
        },

        // JSON so the panel reads one string.
        poll() {
            if (cancelled) {
                cancelled = false;
                return JSON.stringify({ cancelled: true });
            }
            const chain = picked;
            picked = null;
            return chain ? JSON.stringify({ chain }) : null;
        },

        location() {
            const hook = window.__ZIEX_DEVTOOLS_GLOBAL_HOOK__;
            return hook && hook.location ? JSON.stringify(hook.location) : null;
        },
    };
})())
