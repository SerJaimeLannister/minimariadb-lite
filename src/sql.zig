//! Quoting names and values into the SQL minimariadb writes: statements it
//! sends its server, and the file mariadb-install-db runs on a first start.
//! Both run with MariaDB's default sql_mode, where a backslash escapes the
//! character after it in a string.

const std = @import("std");

/// Quotes an SQL identifier: backticks, with a backtick inside doubled.
pub fn ident(arena: std.mem.Allocator, name: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '`');
    for (name) |ch| {
        if (ch == '`') try out.append(arena, '`');
        try out.append(arena, ch);
    }
    try out.append(arena, '`');
    return out.items;
}

/// Quotes an SQL string literal: single quotes, with a quote inside doubled,
/// and backslashes and control characters escaped.
pub fn literal(arena: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '\'');
    for (s) |ch| {
        switch (ch) {
            '\'' => try out.appendSlice(arena, "''"),
            '\\' => try out.appendSlice(arena, "\\\\"),
            '\n' => try out.appendSlice(arena, "\\n"),
            '\r' => try out.appendSlice(arena, "\\r"),
            0 => try out.appendSlice(arena, "\\0"),
            26 => try out.appendSlice(arena, "\\Z"),
            else => try out.append(arena, ch),
        }
    }
    try out.append(arena, '\'');
    return out.items;
}

test ident {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectEqualStrings("`app`", try ident(a, "app"));
    try std.testing.expectEqualStrings("`a``b`", try ident(a, "a`b"));
}

test literal {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectEqualStrings("'pw'", try literal(a, "pw"));
    try std.testing.expectEqualStrings("'it''s'", try literal(a, "it's"));
    try std.testing.expectEqualStrings("'a\\\\b'", try literal(a, "a\\b"));
    try std.testing.expectEqualStrings("'x\\ny'", try literal(a, "x\ny"));
}
