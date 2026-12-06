/**
 * Loaded first in the preview (a `srcdoc` iframe), before the app's scripts: hands the
 * app's own requests to the playground page (see preview.ts).
 */
(parent as unknown as { PlaygroundPreview?: { install(win: Window): void } }).PlaygroundPreview?.install(window);
