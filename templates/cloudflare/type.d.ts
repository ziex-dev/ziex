declare module "*.wasm" {
    /** Compiled Ziex WebAssembly binary */
    const module: WebAssembly.Module;
    export default module;
}

