import { Ziex } from "../../../../pkg/ziex/src";
import module from "../zig-out/bin/ziex_e2e.wasm";

export default new Ziex<Env>({ module, kv: "KV" });
