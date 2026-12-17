//! Home page design A/B switch: true serves the framed redesign, false the classic page.
pub const redesign = true;

pub const css_href = if (redesign) asset.url("/assets/home.css") else asset.url("/assets/home-classic.css");
const asset = @import("../asset.zig");
