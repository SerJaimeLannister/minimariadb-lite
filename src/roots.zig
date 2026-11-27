//! MariaDB roots: Alpine trees built from Alpine's MariaDB packages
//! (scripts/root.sh makes them), which h9 serves as the Linux root. The
//! binary embeds one for its own architecture; it is unpacked once into the
//! root cache, in a directory named after the tree's digest.

const std = @import("std");
const builtin = @import("builtin");
const native = @import("build_options").native;
const paths = @import("paths.zig");

/// The default major's root, an xz-compressed tarball.
const embedded_tar = @embedFile("root_tar");
/// What scripts/root.sh recorded about it.
const embedded_meta = @embedFile("root_meta");

/// The host's architecture, in Alpine's names.
pub const host_arch: []const u8 = switch (builtin.cpu.arch) {
    .x86_64 => "amd64",
    .aarch64 => "arm64",
    .x86 => "386",
    else => @compileError("minimariadb runs on x86_64 and aarch64 hosts only"),
};

pub const Meta = struct {
    arch: []const u8,
    ref: []const u8 = "",
    digest: []const u8,
    version: []const u8,
    /// The series the version is in: `11.8` for `11.8.10`.
    major: []const u8,
    /// The root's environment, as NAME=value.
    env: []const []const u8 = &.{},

    /// The value of the environment entry `name`.
    pub fn getEnv(m: Meta, name: []const u8) ?[]const u8 {
        for (m.env) |e| {
            if (e.len > name.len and std.mem.startsWith(u8, e, name) and e[name.len] == '=') return e[name.len + 1 ..];
        }
        return null;
    }
};

/// A root ready to run: its unpacked directory and what it is.
pub const Root = struct {
    dir: []const u8,
    meta: Meta,
};

pub fn embeddedMeta(arena: std.mem.Allocator) !Meta {
    return parseMeta(arena, embedded_meta);
}

pub fn parseMeta(arena: std.mem.Allocator, text: []const u8) !Meta {
    return std.json.parseFromSliceLeaky(Meta, arena, text, .{ .ignore_unknown_fields = true });
}

/// The cache directory name for a digest: `sha256:abc...` becomes
/// `sha256-abc...`. A `local` digest (a root made from a local tree) is
/// named after a hash of the embedded archive instead.
pub fn dirName(arena: std.mem.Allocator, digest: []const u8) ![]const u8 {
    if (std.mem.eql(u8, digest, "local"))
        return std.fmt.allocPrint(arena, "local-{x:0>16}", .{std.hash.Wyhash.hash(0, embedded_tar)});
    const out = try arena.dupe(u8, digest);
    for (out) |*ch| if (ch.* == ':') {
        ch.* = '-';
    };
    return out;
}

/// The embedded root, unpacked into `roots_dir` if it isn't already.
pub fn embedded(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, roots_dir: []const u8) !Root {
    const meta = try embeddedMeta(arena);
    // The Linux build runs inside the root it describes.
    if (native) return .{ .dir = "/", .meta = meta };
    const name = try dirName(arena, meta.digest);
    try std.Io.Dir.cwd().createDirPath(io, roots_dir);
    var cache = try std.Io.Dir.cwd().openDir(io, roots_dir, .{});
    defer cache.close(io);
    const path = try std.fs.path.join(arena, &.{ roots_dir, name });
    if (cache.access(io, name, .{})) |_| {
        return .{ .dir = try std.Io.Dir.cwd().realPathFileAlloc(io, path, arena), .meta = meta };
    } else |_| {}

    std.debug.print("Unpacking MariaDB {s} into {s}...\n", .{ meta.version, path });
    var src: std.Io.Reader = .fixed(embedded_tar);
    try unpackXz(gpa, arena, io, cache, name, &src);
    try writeMeta(arena, io, cache, name, embedded_meta);
    return .{ .dir = try std.Io.Dir.cwd().realPathFileAlloc(io, path, arena), .meta = meta };
}

/// Unpacks an xz-compressed tar from `src` into `cache/name`, through a
/// temporary directory and a rename, so a failed run never leaves a partial
/// root under the final name.
pub fn unpackXz(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, cache: std.Io.Dir, name: []const u8, src: *std.Io.Reader) !void {
    // The decompressor owns the buffer and frees it in deinit.
    const buf = try gpa.alloc(u8, 1 << 16);
    var xz = try std.compress.xz.Decompress.init(src, gpa, buf);
    defer xz.deinit();
    try unpackTar(arena, io, cache, name, &xz.reader);
}

/// Unpacks a tar stream into `cache/name` the same way.
pub fn unpackTar(arena: std.mem.Allocator, io: std.Io, cache: std.Io.Dir, name: []const u8, tar: *std.Io.Reader) !void {
    var rnd: [8]u8 = undefined;
    io.random(&rnd);
    const tmp = try std.fmt.allocPrint(arena, ".tmp-{x}", .{&rnd});
    try cache.createDirPath(io, tmp);
    defer cache.deleteTree(io, tmp) catch {};
    {
        var dest = try cache.openDir(io, tmp, .{});
        defer dest.close(io);
        // Windows: through layer.zig, which makes the root's symlinks
        // without needing the right to.
        if (builtin.os.tag == .windows)
            try @import("layer.zig").apply(arena, io, dest, tar)
        else
            try std.tar.extract(io, dest, tar, .{ .mode_mode = .executable_bit_only });
    }
    cache.rename(tmp, cache, name, io) catch |err| {
        // Another process unpacked the same root first.
        if (cache.access(io, name, .{})) |_| return else |_| {}
        return err;
    };
}

/// Records a root's metadata beside it, as `<name>.json`.
pub fn writeMeta(arena: std.mem.Allocator, io: std.Io, cache: std.Io.Dir, name: []const u8, json: []const u8) !void {
    const file = try std.fmt.allocPrint(arena, "{s}.json", .{name});
    try cache.writeFile(io, .{ .sub_path = file, .data = json });
}

/// The root cached under `name` (a directory and its `<name>.json`), if
/// it's there.
pub fn cached(ctx: anytype, name: []const u8) ?Root {
    const arena = ctx.arena;
    const dir = std.fs.path.join(arena, &.{ ctx.dirs.roots, name }) catch return null;
    const json_path = std.fmt.allocPrint(arena, "{s}.json", .{dir}) catch return null;
    std.Io.Dir.cwd().access(ctx.io, dir, .{}) catch return null;
    const text = std.Io.Dir.cwd().readFileAlloc(ctx.io, json_path, arena, .limited(1 << 20)) catch return null;
    const meta = parseMeta(arena, text) catch return null;
    return .{ .dir = std.Io.Dir.cwd().realPathFileAlloc(ctx.io, dir, arena) catch return null, .meta = meta };
}

/// Every root in the cache for this host's arch.
pub fn list(ctx: anytype) ![]Root {
    const arena = ctx.arena;
    var out: std.ArrayList(Root) = .empty;
    if (native) return out.items;
    var d = std.Io.Dir.cwd().openDir(ctx.io, ctx.dirs.roots, .{ .iterate = true }) catch return out.items;
    defer d.close(ctx.io);
    var it = d.iterate();
    while (try it.next(ctx.io)) |e| {
        if (!std.mem.endsWith(u8, e.name, ".json")) continue;
        const name = try arena.dupe(u8, e.name[0 .. e.name.len - 5]);
        const r = cached(ctx, name) orelse continue;
        if (std.mem.eql(u8, r.meta.arch, host_arch)) try out.append(arena, r);
    }
    std.mem.sort(Root, out.items, {}, struct {
        fn lt(_: void, a: Root, b: Root) bool {
            return versionLess(b.meta.version, a.meta.version);
        }
    }.lt);
    return out.items;
}

/// Compares MariaDB versions such as 11.4.8 and 11.8.10 numerically.
pub fn versionLess(a: []const u8, b: []const u8) bool {
    var ia = std.mem.splitScalar(u8, a, '.');
    var ib = std.mem.splitScalar(u8, b, '.');
    while (true) {
        const pa = ia.next();
        const pb = ib.next();
        if (pa == null or pb == null) return pa == null and pb != null;
        const na = std.fmt.parseInt(u32, pa.?, 10) catch 0;
        const nb = std.fmt.parseInt(u32, pb.?, 10) catch 0;
        if (na != nb) return na < nb;
    }
}

/// The series a MariaDB version is in: `11.8` for `11.8.10`.
pub fn majorOf(version: []const u8) []const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, version, '.') orelse return version;
    return version[0..dot];
}

/// Whether `s` names a MariaDB series the way `--mariadb` takes it:
/// `11.8`, `10.11`.
pub fn validMajor(s: []const u8) bool {
    const dot = std.mem.indexOfScalar(u8, s, '.') orelse return false;
    return numeric(s[0..dot]) and numeric(s[dot + 1 ..]);
}

fn numeric(s: []const u8) bool {
    if (s.len == 0 or s.len > 9) return false;
    for (s) |c| if (c < '0' or c > '9') return false;
    return true;
}

pub const Want = struct {
    /// Download the major if no root has it (unless MINIMARIADB_OFFLINE).
    fetch: bool = true,
};

/// The newest root for a MariaDB major: the embedded one, a cached one,
/// or (unless MINIMARIADB_OFFLINE is set) one downloaded now. Prints why there
/// is none and returns `error.NoRoot`.
pub fn forMajor(ctx: anytype, major: []const u8, want: Want) !Root {
    const meta = try embeddedMeta(ctx.arena);
    if (native) {
        if (std.mem.eql(u8, meta.major, major)) return embedded(ctx.gpa, ctx.arena, ctx.io, ctx.dirs.roots);
        ctx.warn("this minimariadb runs the MariaDB {s} it's installed with, so it can't open MariaDB {s} data", .{ meta.major, major });
        return error.NoRoot;
    }
    var best: ?Root = null;
    for (try list(ctx)) |r| {
        if (std.mem.eql(u8, r.meta.major, major) and (best == null or versionLess(best.?.meta.version, r.meta.version))) best = r;
    }
    if (std.mem.eql(u8, meta.major, major) and (best == null or !versionLess(meta.version, best.?.meta.version)))
        return embedded(ctx.gpa, ctx.arena, ctx.io, ctx.dirs.roots);
    if (best) |b| return b;
    if (want.fetch and ctx.getenv("MINIMARIADB_OFFLINE") == null) {
        return @import("apk.zig").pull(ctx, major) catch |err| {
            ctx.warn("downloading MariaDB {s}: {s}", .{ major, @import("apk.zig").describe(err) });
            return error.NoRoot;
        };
    }
    ctx.warn("no MariaDB {s} root is available{s}; minimariadb fetch {s} downloads it", .{ major, if (ctx.getenv("MINIMARIADB_OFFLINE") != null) " offline (MINIMARIADB_OFFLINE is set)" else "", major });
    return error.NoRoot;
}

/// The root a .mariadb runs on: the newest one for its major.
pub fn forInstance(ctx: anytype, p: anytype) !Root {
    const major = if (p.config.mariadb_major.len > 0) p.config.mariadb_major else (try embeddedMeta(ctx.arena)).major;
    return forMajor(ctx, major, .{});
}

test "series names" {
    try std.testing.expectEqualStrings("11.8", majorOf("11.8.10"));
    try std.testing.expectEqualStrings("10.11", majorOf("10.11.14"));
    try std.testing.expectEqualStrings("11", majorOf("11"));
    try std.testing.expect(validMajor("11.8"));
    try std.testing.expect(validMajor("10.11"));
    for ([_][]const u8{ "11", "11.8.10", "", "11.", "a.b", "118" }) |bad| try std.testing.expect(!validMajor(bad));
}

test versionLess {
    try std.testing.expect(versionLess("10.11.14", "11.4.8"));
    try std.testing.expect(versionLess("11.8.9", "11.8.10"));
    try std.testing.expect(!versionLess("11.8.10", "11.8.2"));
    try std.testing.expect(!versionLess("11.4.8", "11.4.8"));
    try std.testing.expect(versionLess("11.4", "11.4.5"));
}
