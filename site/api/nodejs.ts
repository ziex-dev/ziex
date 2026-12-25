import { fileURLToPath } from "node:url";
import { readFileSync } from "node:fs";
import { Ziex } from "../zig-out/pkg/ziex/index.js";

export default new Ziex({
    module: readFileSync(fileURLToPath(new URL("../zig-out/bin/ziex_dev.wasm", import.meta.url).href)),
});
