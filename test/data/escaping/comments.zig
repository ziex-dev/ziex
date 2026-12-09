pub fn Page(allocator: zx.Allocator) zx.Component {
    var _zx = @import("zx").x.allocInit(allocator, .{ .src = @src() });
    return _zx.ele(
        .section,
        .{
            .allocator = allocator,
            .attributes = _zx.attrs(.{
                _zx.attr(@src(), "data-src", @src().file),
            }),
            .children = _zx.chs(.{}),
        },
    );
}

pub fn Comments() zx.Component {
    var _zx = @import("zx").x.init(.{ .src = @src() });
    return _zx.ele(
        .div,
        .{
            .children = _zx.chs(.{
                _zx.ele(
                    .section,
                    .{
                        .children = _zx.chs(.{}),
                    },
                ),
            }),
        },
    );
}

pub fn EmptyComments() zx.Element {
    var _zx = @import("zx").x.init(.{ .src = @src() });
    return _zx.ele(
        .div,
        .{
            .children = _zx.chs(.{
                _zx.ele(
                    .p,
                    .{
                        .children = _zx.chs(.{
                            _zx.txt("Content after empty comments"),
                        }),
                    },
                ),
            }),
        },
    );
}

pub fn CommentsWithSpecialChars() zx.Element {
    var _zx = @import("zx").x.init(.{ .src = @src() });
    return _zx.ele(
        .div,
        .{
            .children = _zx.chs(.{
                _zx.ele(
                    .p,
                    .{
                        .children = _zx.chs(.{
                            _zx.txt("After special char comments"),
                        }),
                    },
                ),
            }),
        },
    );
}

pub fn CommentsWithExpressions() zx.Element {
    const value = "test";
    var _zx = @import("zx").x.init(.{ .src = @src() });
    return _zx.ele(
        .div,
        .{
            .children = _zx.chs(.{
                _zx.ele(
                    .p,
                    .{
                        .attributes = _zx.attrs(.{
                            _zx.attr(@src(), "data-value", value),
                        }),
                        .children = _zx.chs(.{
                            _zx.txt("Actual content"),
                        }),
                    },
                ),
            }),
        },
    );
}

pub fn NestedComments() zx.Element {
    var _zx = @import("zx").x.init(.{ .src = @src() });
    return _zx.ele(
        .div,
        .{
            .children = _zx.chs(.{
                _zx.ele(
                    .section,
                    .{
                        .children = _zx.chs(.{
                            _zx.ele(
                                .article,
                                .{
                                    .children = _zx.chs(.{
                                        _zx.ele(
                                            .p,
                                            .{
                                                .children = _zx.chs(.{
                                                    _zx.txt("Deep content"),
                                                }),
                                            },
                                        ),
                                    }),
                                },
                            ),
                        }),
                    },
                ),
            }),
        },
    );
}

pub fn CommentsWithAttributes() zx.Element {
    var _zx = @import("zx").x.init(.{ .src = @src() });
    return _zx.ele(
        .div,
        .{
            .children = _zx.chs(.{
                _zx.ele(
                    .p,
                    .{
                        .children = _zx.chs(.{
                            _zx.txt("After attribute comments"),
                        }),
                    },
                ),
            }),
        },
    );
}

pub fn MixedCommentsAndContent() zx.Element {
    var _zx = @import("zx").x.init(.{ .src = @src() });
    return _zx.ele(
        .ul,
        .{
            .children = _zx.chs(.{
                _zx.ele(
                    .li,
                    .{
                        .children = _zx.chs(.{
                            _zx.txt("Visible item 1"),
                        }),
                    },
                ),
                _zx.ele(
                    .li,
                    .{
                        .children = _zx.chs(.{
                            _zx.txt("Visible item 2"),
                        }),
                    },
                ),
                _zx.ele(
                    .li,
                    .{
                        .children = _zx.chs(.{
                            _zx.txt("Visible item 3"),
                        }),
                    },
                ),
            }),
        },
    );
}

pub fn CommentsWithZigCode() zx.Element {
    var _zx = @import("zx").x.init(.{ .src = @src() });
    return _zx.ele(
        .div,
        .{
            .children = _zx.chs(.{
                _zx.ele(
                    .p,
                    .{
                        .children = _zx.chs(.{
                            _zx.txt("After zig code comments"),
                        }),
                    },
                ),
            }),
        },
    );
}

pub fn CommentsOnlyComponent() zx.Element {
    var _zx = @import("zx").x.init(.{ .src = @src() });
    return _zx.ele(
        .div,
        .{
            .children = _zx.chs(.{}),
        },
    );
}

pub fn CommentsBetweenSiblings() zx.Element {
    var _zx = @import("zx").x.init(.{ .src = @src() });
    return _zx.ele(
        .div,
        .{
            .children = _zx.chs(.{
                _zx.ele(
                    .header,
                    .{
                        .children = _zx.chs(.{
                            _zx.txt("Header"),
                        }),
                    },
                ),
                _zx.ele(
                    .main,
                    .{
                        .children = _zx.chs(.{
                            _zx.txt("Main content"),
                        }),
                    },
                ),
                _zx.ele(
                    .footer,
                    .{
                        .children = _zx.chs(.{
                            _zx.txt("Footer"),
                        }),
                    },
                ),
            }),
        },
    );
}

const zx = @import("zx");
