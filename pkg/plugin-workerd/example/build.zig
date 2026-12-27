const std = @import("std");
const workerd = @import("workerd");

pub fn build(b: *std.Build) !void {
    const runner = workerd.addRunner(b, .{ .config = b.path("wrangler.json") });
    b.installArtifact(runner);

    const run = b.addRunArtifact(runner);
    run.addPassthruArgs();
    b.step("serve", "Serve the Worker").dependOn(&run.step);

    // A self-contained server: workerd with the Worker inside.
    if (workerd.workerdPath(b)) |path| {
        const compile = std.Build.Step.Run.create(b, "workerd compile");
        compile.addFileArg(path);
        compile.addArg("compile");
        compile.addFileArg(b.path("wrangler.json"));
        compile.addFileInput(b.path("index.js"));
        const install = b.addInstallBinFile(compile.captureStdOut(.{}), "hello");
        b.package.default_step.dependOn(&install.step);
    }
}
