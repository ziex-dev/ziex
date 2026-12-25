declare module "*.wasm?module" {
    /** Compiled Ziex WebAssembly binary */
    const module: WebAssembly.Module;
    export default module;
}

