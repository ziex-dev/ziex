/// Code shown in the docs, cut from files that compile. A missing section fails the build.
const Snippet = @This();

const zx = @import("zx");
const share = @import("../home/share.zig");
const symbols = @import("symbols.zig");
const util = @import("util.zig");

source: []const u8,
section: []const u8 = "",
extract: *const fn (zx.Allocator, []const u8, []const u8) []const u8 = &whole,

pub fn text(self: Snippet, allocator: zx.Allocator) []const u8 {
    return self.extract(allocator, self.source, self.section);
}

pub fn example(comptime name: []const u8) Snippet {
    return .{ .source = examples_src, .section = symbols.section("feature_examples.zx", name), .extract = &util.extractSection };
}

pub fn body(comptime name: []const u8) Snippet {
    return .{ .source = examples_src, .section = symbols.section("feature_examples.zx", name), .extract = &util.extractUnwrapSection };
}

pub fn signatures(comptime name: []const u8) Snippet {
    return .{ .source = examples_src, .section = symbols.section("feature_examples.zx", name), .extract = &util.extractSignatures };
}

pub fn conventions(comptime name: []const u8) Snippet {
    return .{ .source = @embedFile("file_conventions.zx"), .section = symbols.section("file_conventions.zx", name), .extract = &util.extractSignatures };
}

pub fn api(comptime name: []const u8) Snippet {
    return .{ .source = @embedFile("api_examples.zx"), .section = symbols.section("api_examples.zx", name), .extract = &util.extractSection };
}

pub fn build(comptime name: []const u8) Snippet {
    return .{ .source = build_src, .section = symbols.section("build_examples.zig", name), .extract = &util.extractBody };
}

pub const build_file: Snippet = .{ .source = build_src, .section = symbols.section("build_examples.zig", "build manual"), .extract = &util.extractSection };

pub const shop_page: Snippet = .{ .source = util.withoutImports(@embedFile("snippets/shop/page.zx")) };
pub const shop_style: Snippet = .{ .source = util.withoutImports(shop_style_src) };
pub const about: Snippet = .{ .source = @embedFile("snippets/about.mdzx") };
pub const greeting: Snippet = .{ .source = @embedFile("snippets/greeting.mdzx") };
pub const queue_jobs: Snippet = .{ .source = @embedFile("snippets/signup/queue.zig") };
pub const queue_send: Snippet = .{ .source = @embedFile("snippets/signup/send.zig") };
pub const worker: Snippet = .{ .source = @embedFile("../examples/worker/worker.zig") };
pub const worker_call: Snippet = .{ .source = @embedFile("../examples/worker/page.zx"), .section = symbols.section("page.zx", "call the worker"), .extract = &util.extractSection };

pub const shop_files = [_]share.Entry{.{ .filename = "shop/style.zig", .code = shop_style_src, .companion = true }};
pub const about_files = [_]share.Entry{.{ .filename = "about/card.zx", .code = card_src, .companion = true }};
pub const greeting_files = [_]share.Entry{.{ .filename = "page.zx", .code = @embedFile("snippets/greeting_page.zx"), .companion = true }};

pub const File = struct { filename: []const u8, snippet: Snippet };
pub const import_files = [_]File{
    .{ .filename = "import_demo.zx", .snippet = .{ .source = util.withoutImports(@embedFile("snippets/import_demo.zx")) } },
    .{ .filename = "card.zx", .snippet = .{ .source = util.withoutImports(card_src) } },
};
pub const layout_files = [_]File{
    .{ .filename = "layout.zx", .snippet = example("File System Routing: layout") },
    .{ .filename = "page.zx", .snippet = example("File System Routing: page") },
};
pub const learn_layout_files = [_]File{
    .{ .filename = "layout.zx", .snippet = example("Learn: layout") },
    .{ .filename = "page.zx", .snippet = example("Learn: page") },
};

fn whole(_: zx.Allocator, source: []const u8, _: []const u8) []const u8 {
    return source;
}

const examples_src = @embedFile("../examples/feature_examples.zx");
const build_src = @embedFile("build_examples.zig");
const shop_style_src = @embedFile("snippets/shop/style.zig");
const card_src = @embedFile("snippets/card.zx");
