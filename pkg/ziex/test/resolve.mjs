// Lets `node --test` load the TypeScript sources as written for the bundler:
// extensionless relative imports resolve to their `.ts` file. Node strips the types.
import { registerHooks } from "node:module";

registerHooks({
    resolve(specifier, context, next) {
        try {
            return next(specifier, context);
        } catch (err) {
            if (err?.code !== "ERR_MODULE_NOT_FOUND" || !/^\.{1,2}\//.test(specifier) || /\.[cm]?[jt]s$/.test(specifier)) throw err;
            return next(`${specifier}.ts`, context);
        }
    },
});
