const std = @import("std");

/// Directory containing package.json; node_modules is installed here.
cwd: std.Build.LazyPath,

/// `auto` runs `ci` when a lockfile exists, otherwise `install`.
command: Command = .auto,

/// `--omit=<type>` for each entry.
omit: []const Omit = &.{},

/// `--ignore-scripts`
ignore_scripts: bool = false,

/// Extra args appended to the npm command.
args: []const []const u8 = &.{},

pub const Command = enum { auto, ci, install };
pub const Omit = enum { dev, optional, peer };
