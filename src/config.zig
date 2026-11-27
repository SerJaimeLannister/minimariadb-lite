//! minimariadb.toml: the .mariadb's settings, as flat `key = value` lines
//! with dotted keys (valid TOML). Only strings and integers occur, so this
//! reads and writes just those.

const std = @import("std");

/// The layout version this minimariadb writes and the newest it opens.
pub const format_version: u32 = 1;

pub const Config = struct {
    format: u32 = format_version,
    /// The major MariaDB names the series by: `11.8` in `11.8.10`.
    mariadb_major: []const u8 = "",
    mariadb_arch: []const u8 = "",
    mariadb_digest: []const u8 = "",
    mariadb_last_opened: []const u8 = "",
    /// The superuser: MariaDB's root.
    user: []const u8 = "root",
    password: []const u8 = "",
    database: []const u8 = "",
    port: u16 = 0,

    const Field = struct { key: []const u8, name: []const u8 };
    const fields = [_]Field{
        .{ .key = "format", .name = "format" },
        .{ .key = "mariadb.major", .name = "mariadb_major" },
        .{ .key = "mariadb.arch", .name = "mariadb_arch" },
        .{ .key = "mariadb.digest", .name = "mariadb_digest" },
        .{ .key = "mariadb.last_opened", .name = "mariadb_last_opened" },
        .{ .key = "user", .name = "user" },
        .{ .key = "password", .name = "password" },
        .{ .key = "database", .name = "database" },
        .{ .key = "port", .name = "port" },
    };

    pub const ParseError = error{ Syntax, OutOfMemory };

    /// Parses `text`; strings are allocated in `arena`. Unknown keys are
    /// ignored, so an older minimariadb reads a newer format's file far
    /// enough to see its `format` and refuse it.
    pub fn parse(arena: std.mem.Allocator, text: []const u8) ParseError!Config {
        var c: Config = .{ .format = 0 };
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse return error.Syntax;
            const key = std.mem.trim(u8, line[0..eq], " \t");
            const val = std.mem.trim(u8, line[eq + 1 ..], " \t");
            inline for (fields) |f| {
                if (std.mem.eql(u8, key, f.key)) {
                    const T = @FieldType(Config, f.name);
                    if (T == []const u8) {
                        @field(c, f.name) = try parseString(arena, val);
                    } else {
                        @field(c, f.name) = std.fmt.parseInt(T, val, 10) catch return error.Syntax;
                    }
                }
            }
        }
        return c;
    }

    pub fn write(c: Config, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll("# minimariadb settings for this .mariadb. The password is the MariaDB\n# superuser's (root); keep this file private.\n");
        inline for (fields) |f| {
            const v = @field(c, f.name);
            if (@TypeOf(v) == []const u8) {
                try w.print("{s} = ", .{f.key});
                try writeString(w, v);
                try w.writeByte('\n');
            } else try w.print("{s} = {d}\n", .{ f.key, v });
        }
    }
};

fn parseString(arena: std.mem.Allocator, v: []const u8) Config.ParseError![]const u8 {
    if (v.len < 2 or v[0] != '"' or v[v.len - 1] != '"') return error.Syntax;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 1;
    while (i < v.len - 1) : (i += 1) {
        var ch = v[i];
        if (ch == '\\') {
            i += 1;
            if (i >= v.len - 1) return error.Syntax;
            ch = switch (v[i]) {
                '"' => '"',
                '\\' => '\\',
                'n' => '\n',
                't' => '\t',
                else => return error.Syntax,
            };
        } else if (ch == '"') return error.Syntax;
        try out.append(arena, ch);
    }
    return out.items;
}

fn writeString(w: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
    try w.writeByte('"');
    for (s) |ch| switch (ch) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\t' => try w.writeAll("\\t"),
        else => try w.writeByte(ch),
    };
    try w.writeByte('"');
}

test "round trip" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const c: Config = .{
        .mariadb_major = "11.8",
        .mariadb_arch = "amd64",
        .mariadb_digest = "sha256:abc",
        .mariadb_last_opened = "11.8.10",
        .password = "p\"w\\x",
        .database = "my app",
        .port = 33062,
    };
    var buf: std.Io.Writer.Allocating = .init(arena.allocator());
    try c.write(&buf.writer);
    const back = try Config.parse(arena.allocator(), buf.written());
    try std.testing.expectEqual(@as(u32, 1), back.format);
    try std.testing.expectEqualStrings("11.8", back.mariadb_major);
    try std.testing.expectEqual(@as(u16, 33062), back.port);
    try std.testing.expectEqualStrings("p\"w\\x", back.password);
    try std.testing.expectEqualStrings("my app", back.database);
    try std.testing.expectEqualStrings("root", back.user);
    try std.testing.expectEqualStrings("11.8.10", back.mariadb_last_opened);
}

test "unknown keys and comments" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const c = try Config.parse(arena.allocator(), "# hi\nformat = 7\nfuture.key = \"x\"\n\nport = 5\n");
    try std.testing.expectEqual(@as(u32, 7), c.format);
    try std.testing.expectEqual(@as(u16, 5), c.port);
    try std.testing.expectError(error.Syntax, Config.parse(arena.allocator(), "port = x\n"));
}
