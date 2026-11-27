//! The .mariadb: a directory holding one MariaDB server's data, its config
//! and its credentials.
//!
//!   app.mariadb/
//!     minimariadb.toml   settings and the generated password (config.zig)
//!     data/              MariaDB's data directory, as plain files
//!     .lock              held by the server for its whole life
//!
//! A directory is a .mariadb when it has minimariadb.toml and
//! data/mariadb_upgrade_info, which mariadb-install-db writes last. One with
//! minimariadb.toml alone was created but never started; the next server
//! start initializes its data directory.

const std = @import("std");
const config = @import("config.zig");
const paths = @import("paths.zig");

pub const Config = config.Config;

pub const toml_name = "minimariadb.toml";

/// MariaDB's data directory inside the .mariadb.
pub const data_dir = "data";

pub const OpenError = error{
    /// Nothing at the path.
    NotFound,
    /// Something is there, but it's not a .mariadb.
    NotInstance,
    /// minimariadb.toml is unreadable or malformed.
    BadConfig,
    /// The .mariadb's format is newer than this minimariadb's.
    NewerFormat,
};

/// The extension of a .mariadb directory.
pub const ext = ".mariadb";

pub const Instance = struct {
    /// Absolute, symlinks resolved.
    path: []const u8,
    config: Config,

    pub fn sub(p: Instance, arena: std.mem.Allocator, file: []const u8) ![]const u8 {
        return std.fs.path.join(arena, &.{ p.path, file });
    }

    /// The data directory, on this host.
    pub fn dataPath(p: Instance, arena: std.mem.Allocator) ![]const u8 {
        return p.sub(arena, data_dir);
    }

    /// Whether the data directory has been initialized:
    /// data/mariadb_upgrade_info exists.
    pub fn initialized(p: Instance, arena: std.mem.Allocator, io: std.Io) bool {
        const v = p.sub(arena, data_dir ++ "/mariadb_upgrade_info") catch return false;
        std.Io.Dir.cwd().access(io, v, .{}) catch return false;
        return true;
    }

    /// The series in data/mariadb_upgrade_info: `11.8.10-MariaDB` is `11.8`.
    pub fn dataMajor(p: Instance, arena: std.mem.Allocator, io: std.Io) ![]const u8 {
        const v = try p.sub(arena, data_dir ++ "/mariadb_upgrade_info");
        const text = try std.Io.Dir.cwd().readFileAlloc(io, v, arena, .limited(64));
        const t = std.mem.trim(u8, text, " \r\n");
        const dash = std.mem.indexOfScalar(u8, t, '-') orelse t.len;
        const version = t[0..dash];
        const dot = std.mem.lastIndexOfScalar(u8, version, '.') orelse return error.BadVersion;
        return version[0..dot];
    }

    pub fn save(p: Instance, arena: std.mem.Allocator, io: std.Io) !void {
        var buf: std.Io.Writer.Allocating = .init(arena);
        try p.config.write(&buf.writer);
        try paths.writeAtomic(io, arena, try p.sub(arena, toml_name), buf.written(), 0o600);
    }

    /// The name people know it by: the path as given, or its base name.
    pub fn name(p: Instance) []const u8 {
        return std.fs.path.basename(p.path);
    }
};

/// Resolves `path` to an absolute path, following symlinks when it exists.
pub fn absolute(arena: std.mem.Allocator, io: std.Io, path: []const u8) ![]const u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(io, path, arena) catch {
        const cwd = try std.process.currentPathAlloc(io, arena);
        return std.fs.path.resolve(arena, &.{ cwd, path });
    };
}

pub fn open(arena: std.mem.Allocator, io: std.Io, path: []const u8) (OpenError || error{OutOfMemory})!Instance {
    const cwd = std.Io.Dir.cwd();
    const abs = cwd.realPathFileAlloc(io, path, arena) catch return error.NotFound;
    var dir = cwd.openDir(io, abs, .{}) catch return error.NotInstance;
    dir.close(io);
    const text = cwd.readFileAlloc(io, try std.fs.path.join(arena, &.{ abs, toml_name }), arena, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => return error.NotInstance,
        else => return error.BadConfig,
    };
    const c = Config.parse(arena, text) catch return error.BadConfig;
    if (c.format > config.format_version) return error.NewerFormat;
    if (c.format == 0) return error.BadConfig;
    return .{ .path = abs, .config = c };
}

/// Creates the .mariadb directory and its minimariadb.toml. Refuses if
/// anything exists at `path`.
pub fn create(arena: std.mem.Allocator, io: std.Io, path: []const u8, c: Config) !Instance {
    const cwd = std.Io.Dir.cwd();
    if (cwd.access(io, path, .{})) |_| return error.PathAlreadyExists else |_| {}
    try cwd.createDir(io, path, .default_dir);
    errdefer cwd.deleteTree(io, path) catch {};
    try paths.chmod(arena, path, 0o700);
    const p: Instance = .{ .path = try cwd.realPathFileAlloc(io, path, arena), .config = c };
    try p.save(arena, io);
    return p;
}

/// The default database name for a .mariadb path: its base name without the
/// extension (app.mariadb is "app").
pub fn defaultDatabase(path: []const u8) []const u8 {
    const base = std.fs.path.basename(std.mem.trimEnd(u8, path, "/"));
    const stem = if (std.mem.lastIndexOfScalar(u8, base, '.')) |dot| (if (dot > 0) base[0..dot] else base) else base;
    return if (stem.len == 0) "app" else stem;
}

/// A password for the superuser: 24 random letters and digits.
pub fn generatePassword(arena: std.mem.Allocator, io: std.Io) ![]const u8 {
    const alphabet = "abcdefghijkmnopqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789";
    var raw: [24]u8 = undefined;
    io.random(&raw);
    const out = try arena.alloc(u8, raw.len);
    for (out, raw) |*o, r| o.* = alphabet[r % alphabet.len];
    return out;
}

/// The .mariadb's lock: held by its server for its whole life. The OS drops
/// it when the process dies, even on kill -9.
pub fn tryLock(arena: std.mem.Allocator, io: std.Io, p: Instance) !?std.Io.File {
    const f = try std.Io.Dir.cwd().createFile(io, try p.sub(arena, ".lock"), .{ .truncate = false });
    if (f.tryLock(io, .exclusive) catch false) return f;
    f.close(io);
    return null;
}

/// Whether a server holds the lock right now.
pub fn locked(arena: std.mem.Allocator, io: std.Io, p: Instance) bool {
    const f = (tryLock(arena, io, p) catch return false) orelse return true;
    f.close(io);
    return false;
}

/// The system schemas, which hold MariaDB's own tables and settings: the
/// server lets a superuser drop `mysql`, and then can't start again.
pub const system_databases = [_][]const u8{ "mysql", "information_schema", "performance_schema", "sys" };

pub fn isSystemDatabase(name: []const u8) bool {
    for (system_databases) |s| if (std.ascii.eqlIgnoreCase(name, s)) return true;
    return false;
}

/// Whether minimariadb passes a database name on: ASCII letters, digits,
/// `_`, `-` and `$`, at most 64 bytes (InnoDB's limit), not starting with
/// `-`. MariaDB would take more when quoted (`a/b`, spaces, any Unicode),
/// but those break shells, dumps and URLs; `minimariadb shell` is for them.
pub fn validDatabaseName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64 or name[0] == '-') return false;
    for (name) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, "_-$", ch) == null) return false;
    }
    return true;
}

test defaultDatabase {
    try std.testing.expectEqualStrings("app", defaultDatabase("app.mariadb"));
    try std.testing.expectEqualStrings("my.data", defaultDatabase("/x/my.data.mariadb"));
    try std.testing.expectEqualStrings("app", defaultDatabase("dir/app.mariadb/"));
    try std.testing.expectEqualStrings("plain", defaultDatabase("plain"));
}

test validDatabaseName {
    try std.testing.expect(validDatabaseName("app"));
    try std.testing.expect(validDatabaseName("my_db-2$x"));
    try std.testing.expect(validDatabaseName("2fast"));
    try std.testing.expect(!validDatabaseName(""));
    try std.testing.expect(!validDatabaseName("a/b"));
    try std.testing.expect(!validDatabaseName("a.b"));
    try std.testing.expect(!validDatabaseName("a b"));
    try std.testing.expect(!validDatabaseName("-lead"));
    try std.testing.expect(!validDatabaseName("über"));
    try std.testing.expect(!validDatabaseName(&([_]u8{'x'} ** 65)));
    try std.testing.expect(validDatabaseName(&([_]u8{'x'} ** 64)));
}

test isSystemDatabase {
    try std.testing.expect(isSystemDatabase("mysql"));
    try std.testing.expect(isSystemDatabase("MySQL"));
    try std.testing.expect(isSystemDatabase("information_schema"));
    try std.testing.expect(isSystemDatabase("performance_schema"));
    try std.testing.expect(isSystemDatabase("sys"));
    try std.testing.expect(!isSystemDatabase("mysqldb"));
    try std.testing.expect(!isSystemDatabase("app"));
}
