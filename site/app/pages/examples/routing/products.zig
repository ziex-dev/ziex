pub const Product = struct {
    slug: []const u8,
    href: []const u8,
    name: []const u8,
    price: []const u8,
    summary: []const u8,
};

pub const all = [_]Product{
    product("keyboard", "Keyboard", "$89", "Low-profile mechanical keyboard with hot-swappable switches."),
    product("monitor", "Monitor", "$329", "27-inch 4K display with USB-C power delivery."),
    product("headphones", "Headphones", "$149", "Closed-back headphones with active noise cancelling."),
};

pub fn find(slug: []const u8) ?Product {
    for (all) |p| if (std.mem.eql(u8, p.slug, slug)) return p;
    return null;
}

fn product(comptime slug: []const u8, name: []const u8, price: []const u8, summary: []const u8) Product {
    return .{ .slug = slug, .href = "/examples/routing/" ++ slug, .name = name, .price = price, .summary = summary };
}

const std = @import("std");
