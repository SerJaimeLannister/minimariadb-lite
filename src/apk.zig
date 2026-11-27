//! Downloading a MariaDB root at runtime, the way scripts/root.sh does at
//! build time: the server and its clients, with everything they depend on,
//! are picked from Alpine's package index (by name, or by what another
//! package provides, such as so:libssl.so.3), downloaded from Alpine's
//! package repository and unpacked (a package is a series of gzip'd tar
//! segments, the last of which holds its files), trimmed as scripts/root.sh
//! trims it, and digested into the root cache. Busybox's applets, which its
//! install script would make by running busybox, are read off the release's
//! minirootfs instead.
//!
//! MINIMARIADB_MIRROR names another mirror (the URL of an Alpine package
//! repository, normally ending in /alpine) and MINIMARIADB_ALPINE a release
//! branch (v3.23) instead of the one the series is taken from.
//!
//! Packages are trusted as the HTTPS mirror they come from, not
//! signature-checked (root.sh doesn't check them either); only the
//! minirootfs is checked against its published sha256.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const flate = std.compress.flate;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Ctx = @import("ctx.zig").Ctx;
const roots = @import("roots.zig");
const layer = @import("layer.zig");
const https = @import("https.zig");

pub const default_mirror = "https://dl-cdn.alpinelinux.org/alpine";

/// Alpine's name for the host's architecture.
const alpine_arch: []const u8 = switch (builtin.cpu.arch) {
    .x86_64 => "x86_64",
    .aarch64 => "aarch64",
    .x86 => "x86",
    else => @compileError("minimariadb runs on x86_64 and aarch64 hosts only"),
};

/// The Alpine release each MariaDB series comes from, the newest that has
/// it, as scripts/root.sh takes them.
const releases = [_]struct { mariadb: []const u8, alpine: []const u8 }{
    .{ .mariadb = "11.8", .alpine = "v3.24" },
    .{ .mariadb = "11.4", .alpine = "v3.23" },
    .{ .mariadb = "10.11", .alpine = "v3.20" },
    .{ .mariadb = "10.6", .alpine = "v3.17" },
};

/// The Alpine release carrying the MariaDB series `major`.
pub fn branchFor(major: []const u8) ?[]const u8 {
    for (releases) |r| if (std.mem.eql(u8, r.mariadb, major)) return r.alpine;
    return null;
}

/// What scripts/root.sh installs, before what each pulls in.
const want = [_][]const u8{
    "alpine-baselayout", "alpine-baselayout-data", "alpine-release",
    "busybox",           "busybox-binsh",          "musl",
    "musl-utils",        "mariadb",                "mariadb-client",
};

/// Where a root's packages come from.
pub const Source = struct {
    mirror: []const u8,
    /// MINIMARIADB_ALPINE: the branch for every series.
    branch: []const u8 = "",

    pub fn fromEnv(ctx: Ctx) Source {
        return .{
            .mirror = std.mem.trimEnd(u8, ctx.getenv("MINIMARIADB_MIRROR") orelse default_mirror, "/"),
            .branch = std.mem.trimEnd(u8, ctx.getenv("MINIMARIADB_ALPINE") orelse "", "/"),
        };
    }

    pub fn display(s: Source) []const u8 {
        return s.mirror;
    }

    /// The release branch to take the MariaDB series `major` from, or null
    /// when none is known to have it.
    pub fn release(s: Source, major: []const u8) ?[]const u8 {
        return if (s.branch.len > 0) s.branch else branchFor(major);
    }
};

/// One HTTPS GET per document, through the proxy the environment names.
const Client = struct {
    ctx: Ctx,
    https: https.Client,

    fn init(ctx: Ctx) !Client {
        return .{ .ctx = ctx, .https = try https.Client.init(ctx.gpa, ctx.arena, ctx.io, ctx.env) };
    }

    fn deinit(c: *Client) void {
        c.https.deinit();
    }

    /// GETs a document into memory.
    fn get(c: *Client, url: []const u8) ![]const u8 {
        const r = try c.https.get(c.ctx.arena, url, &.{});
        defer r.deinit(c.ctx.io);
        if (r.head.status != .ok) return status(r.head.status);
        var out: Io.Writer.Allocating = .init(c.ctx.arena);
        _ = r.body.streamRemaining(&out.writer) catch |err| return if (err == error.ReadFailed) r.bodyErr() else err;
        return out.written();
    }

    /// Installs the package at `url` into `dest`.
    fn install(c: *Client, url: []const u8, dest: Io.Dir) !void {
        const r = try c.https.get(c.ctx.arena, url, &.{});
        defer r.deinit(c.ctx.io);
        if (r.head.status != .ok) return status(r.head.status);
        unpack(c.ctx.gpa, c.ctx.io, dest, r.body) catch |err| return if (err == error.ReadFailed) r.bodyErr() else err;
    }

    fn status(s: std.http.Status) anyerror {
        return if (s == .not_found) error.NotFound else error.MirrorError;
    }
};

/// A package's control files, the only files of its first segments: the
/// signature, .PKGINFO and the install scripts. Only the files are installed.
fn control(name: []const u8) bool {
    return std.mem.eql(u8, name, ".PKGINFO") or std.mem.eql(u8, name, ".trigger") or
        std.mem.startsWith(u8, name, ".SIGN.") or std.mem.startsWith(u8, name, ".pre-") or
        std.mem.startsWith(u8, name, ".post-");
}

/// Unpacks a package from `body` into `dest`. A package is gzip'd tar
/// segments, each a whole gzip member: a signature, the control files, then
/// the files. Each is read to its end, so the body then stands at the next.
fn unpack(gpa: std.mem.Allocator, io: Io, dest: Io.Dir, body: *Io.Reader) !void {
    const zbuf = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(zbuf);
    var sink_buf: [4 << 10]u8 = undefined;
    var sink: Io.Writer.Discarding = .init(&sink_buf);
    var count_buf: [4 << 10]u8 = undefined;
    while (true) {
        if (body.peek(1)) |_| {} else |err| switch (err) {
            error.EndOfStream => return,
            error.ReadFailed => return error.ReadFailed,
        }
        var gz: flate.Decompress = .init(body, .gzip, zbuf);
        // The decompressor reads a segment's checksum without checking it.
        var counted = gz.reader.hashed(std.hash.Crc32.init(), &count_buf);
        layer.applyExcept(gpa, io, dest, &counted.reader, control) catch |err| return why(&gz, err);
        _ = counted.reader.streamRemaining(&sink.writer) catch |err| return why(&gz, err);
        if (counted.hasher.final() != gz.container_metadata.gzip.crc) return error.BadPackage;
    }
}

/// The entry `want` of a gzip'd tar, such as APKINDEX in Alpine's index, or
/// null when there's no such entry.
fn tarEntry(arena: std.mem.Allocator, src: *Io.Reader, name: []const u8) !?[]const u8 {
    const zbuf = try arena.alloc(u8, flate.max_window_len);
    var discard_buf: [4096]u8 = undefined;
    while (true) {
        _ = src.peek(1) catch |err| switch (err) {
            error.EndOfStream => return null,
            error.ReadFailed => return error.ReadFailed,
        };
        // Signed Alpine indexes put the signature in its own gzip member.
        var gz: flate.Decompress = .init(src, .gzip, zbuf);
        var t: layer.Reader = .{ .r = &gz.reader, .arena = arena };
        while (t.next() catch |err| return why(&gz, err)) |e| {
            if (!std.mem.eql(u8, e.name, name)) continue;
            const data = try arena.alloc(u8, @intCast(e.size));
            gz.reader.readSliceAll(data) catch |err| return why(&gz, err);
            return data;
        }
        var sink: Io.Writer.Discarding = .init(&discard_buf);
        _ = gz.reader.streamRemaining(&sink.writer) catch |err| return why(&gz, err);
    }
}

/// The decompressor's error behind `err`: a package that ends before its
/// segment does is a bad package, and so is one that fails its checksum.
fn why(gz: *const flate.Decompress, err: anyerror) anyerror {
    if (err != error.ReadFailed) return err;
    const e = gz.err orelse return err;
    return if (e == error.EndOfStream) error.BadPackage else e;
}

/// A package of Alpine's index, by its APKINDEX keys: P its name, V its
/// version, D what it depends on and p what it provides.
const Pkg = struct {
    name: []const u8,
    version: []const u8,
    depends: []const u8 = "",
    provides: []const u8 = "",
};

const Index = struct {
    pkgs: std.StringArrayHashMapUnmanaged(Pkg) = .empty,
    /// What a package provides → the first package in the index that
    /// provides it (/bin/sh is provided by busybox-binsh and yash-binsh).
    provides: std.StringArrayHashMapUnmanaged([]const u8) = .empty,

    fn parse(arena: std.mem.Allocator, text: []const u8) !Index {
        var ix: Index = .{};
        var p: Pkg = .{ .name = "", .version = "" };
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (line.len == 0) {
                try ix.add(arena, p);
                p = .{ .name = "", .version = "" };
                continue;
            }
            if (line.len < 2) continue;
            const key = line[0..2];
            if (std.mem.eql(u8, key, "P:")) {
                p.name = line[2..];
            } else if (std.mem.eql(u8, key, "V:")) {
                p.version = line[2..];
            } else if (std.mem.eql(u8, key, "D:")) {
                p.depends = line[2..];
            } else if (std.mem.eql(u8, key, "p:")) {
                p.provides = line[2..];
            }
        }
        try ix.add(arena, p);
        return ix;
    }

    fn add(ix: *Index, arena: std.mem.Allocator, p: Pkg) !void {
        if (p.name.len == 0 or p.version.len == 0) return;
        if (!ix.pkgs.contains(p.name)) try ix.pkgs.put(arena, p.name, p);
        var it = std.mem.tokenizeScalar(u8, p.provides, ' ');
        while (it.next()) |item| {
            const eq = std.mem.indexOfScalar(u8, item, '=') orelse item.len;
            if (!ix.provides.contains(item[0..eq])) try ix.provides.put(arena, item[0..eq], p.name);
        }
    }
};

const Selection = struct {
    /// The packages to install, as name-version, in install order.
    apks: std.ArrayList([]const u8) = .empty,
    /// What no package in the index provides.
    missing: std.ArrayList([]const u8) = .empty,
    seen: std.StringHashMapUnmanaged(void) = .empty,
};

/// Adds `name` and what it depends on to `out`, as scripts/root.sh does: a
/// dependency counts by name or, failing that, by what provides it
/// (`so:libssl.so.3`, `/bin/sh`), without its version constraints.
fn resolve(arena: std.mem.Allocator, ix: *const Index, out: *Selection, name: []const u8) error{OutOfMemory}!void {
    if (name.len == 0 or out.seen.contains(name)) return;
    try out.seen.put(arena, name, {});
    const p = ix.pkgs.get(name) orelse {
        try out.missing.append(arena, name);
        return;
    };
    try out.apks.append(arena, try std.fmt.allocPrint(arena, "{s}-{s}", .{ p.name, p.version }));
    var it = std.mem.tokenizeScalar(u8, p.depends, ' ');
    while (it.next()) |raw| {
        if (raw[0] == '!') continue;
        const dep = raw[0 .. std.mem.indexOfAny(u8, raw, "<>=~") orelse raw.len];
        if (ix.pkgs.contains(dep)) {
            try resolve(arena, ix, out, dep);
        } else if (ix.provides.get(dep)) |provider| {
            try resolve(arena, ix, out, provider);
        } else try out.missing.append(arena, dep);
    }
}

const Release = struct { file: []const u8, sha256: []const u8, version: []const u8 };

/// The minirootfs release for `arch` in a branch's latest-releases.yaml.
/// Entries start with a line `-`; their fields are at two spaces of
/// indentation, deeper than the lines of a description.
fn minirootfs(text: []const u8, arch: []const u8) ?Release {
    var flavor: []const u8 = "";
    var arch_: []const u8 = "";
    var r: Release = .{ .file = "", .sha256 = "", .version = "" };
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0 or line[0] == '-') {
            if (r.file.len > 0 and std.mem.eql(u8, flavor, "alpine-minirootfs") and std.mem.eql(u8, arch_, arch)) return r;
            flavor = "";
            r = .{ .file = "", .sha256 = "", .version = "" };
            continue;
        }
        if (!std.mem.startsWith(u8, line, "  ") or line.len < 4 or line[2] == ' ') continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const key = std.mem.trim(u8, line[2..colon], " ");
        const value = unquote(std.mem.trim(u8, line[colon + 1 ..], " "));
        if (std.mem.eql(u8, key, "flavor")) flavor = value;
        if (std.mem.eql(u8, key, "arch")) arch_ = value;
        if (std.mem.eql(u8, key, "file")) r.file = value;
        if (std.mem.eql(u8, key, "sha256")) r.sha256 = value;
        if (std.mem.eql(u8, key, "version")) r.version = value;
    }
    if (r.file.len > 0 and std.mem.eql(u8, flavor, "alpine-minirootfs") and std.mem.eql(u8, arch_, arch)) return r;
    return null;
}

fn unquote(s: []const u8) []const u8 {
    if (s.len >= 2 and (s[0] == '"' or s[0] == '\'') and s[s.len - 1] == s[0]) return s[1 .. s.len - 1];
    return s;
}

/// A sentence for a pull's error.
pub fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.NoRelease => "no Alpine release is known to carry that MariaDB series; set MINIMARIADB_ALPINE",
        error.NoServer => "the release's index has no mariadb package",
        error.NoProvider => "the release doesn't provide everything MariaDB needs",
        error.NoRootfs => "the release has no minirootfs for this architecture",
        error.NotFound => "the mirror doesn't have it",
        error.MirrorError => "the mirror answered with an error",
        error.BadIndex => "the mirror's package index isn't a valid one",
        error.BadPackage => "a package is incomplete or corrupt",
        error.Checksum => "a file doesn't match its published sha256",
        error.ProxyRefused, error.ProxyError => "the HTTPS proxy refused the connection",
        error.UnknownHostName => "the mirror's host can't be found",
        error.ConnectionRefused, error.ConnectionTimedOut, error.ConnectionResetByPeer, error.NetworkUnreachable => "the mirror can't be reached",
        else => @errorName(err),
    };
}

/// What scripts/root.sh records beside a root: the Alpine release, the
/// MariaDB version and its series, a digest of the tree, and the tree's
/// environment, packages and busybox applets.
const Record = struct {
    arch: []const u8,
    alpine: []const u8,
    branch: []const u8,
    digest: []const u8,
    version: []const u8,
    major: []const u8,
    env: []const []const u8,
    packages: []const []const u8,
    applets: []const []const u8,
};

/// Downloads the packages of the MariaDB series `major` (such as 11.4) for
/// the host's arch, makes their root in the root cache unless it's already
/// there, and returns it.
pub fn pull(ctx: Ctx, major: []const u8) !roots.Root {
    const arena = ctx.arena;
    const io = ctx.io;
    const src = Source.fromEnv(ctx);
    const branch = src.release(major) orelse {
        ctx.warn("no Alpine release is known to carry MariaDB {s}; set MINIMARIADB_ALPINE to a release branch, such as v3.23", .{major});
        return error.NoRelease;
    };
    var c = try Client.init(ctx);
    defer c.deinit();
    const repo = try std.fmt.allocPrint(arena, "{s}/{s}/main/{s}", .{ src.mirror, branch, alpine_arch });

    var index_src: Io.Reader = .fixed(try c.get(try std.fmt.allocPrint(arena, "{s}/APKINDEX.tar.gz", .{repo})));
    const ix = try Index.parse(arena, (try tarEntry(arena, &index_src, "APKINDEX")) orelse return error.BadIndex);
    var sel: Selection = .{};
    for (want) |name| try resolve(arena, &ix, &sel, name);
    if (sel.missing.items.len > 0) {
        ctx.warn("nothing in Alpine {s}/main provides {s}", .{ branch, try std.mem.join(arena, " ", sel.missing.items) });
        return error.NoProvider;
    }
    const server = ix.pkgs.get("mariadb") orelse return error.NoServer;
    // 11.8.10 in 11.8.10-r0.
    const version = server.version[0 .. std.mem.lastIndexOf(u8, server.version, "-r") orelse server.version.len];
    const series = roots.majorOf(version);
    if (!std.mem.eql(u8, series, major)) ctx.warn("Alpine {s} carries MariaDB {s}, not {s}", .{ branch, series, major });
    ctx.warn("downloading MariaDB {s} from Alpine {s} ({s})...", .{ version, branch, src.mirror });

    try std.Io.Dir.cwd().createDirPath(io, ctx.dirs.roots);
    var cache = try std.Io.Dir.cwd().openDir(io, ctx.dirs.roots, .{});
    defer cache.close(io);
    var rnd: [8]u8 = undefined;
    io.random(&rnd);
    const tmp = try std.fmt.allocPrint(arena, ".tmp-{x}", .{&rnd});
    try cache.createDirPath(io, tmp);
    defer cache.deleteTree(io, tmp) catch {};
    const releases_url = try std.fmt.allocPrint(arena, "{s}/{s}/releases/{s}", .{ src.mirror, branch, alpine_arch });
    var record: Record = .{
        .arch = roots.host_arch,
        .alpine = "",
        .branch = branch,
        .digest = "",
        .version = version,
        .major = series,
        .env = &.{"PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"},
        .packages = sel.apks.items,
        .applets = &.{},
    };
    {
        var dest = try cache.openDir(io, tmp, .{ .iterate = true });
        defer dest.close(io);
        for (sel.apks.items) |pkg|
            try c.install(try std.fmt.allocPrint(arena, "{s}/{s}.apk", .{ repo, pkg }), dest);
        const rootfs = try applets(&c, arena, releases_url, dest);
        record.alpine = rootfs.version;
        record.applets = rootfs.applets;
        try addMysqlUser(arena, io, dest);
        try trimTree(arena, io, dest);
        // A digest of the files, where root.sh digests its tarball of them.
        record.digest = try treeDigest(arena, io, dest);
    }
    const name = try roots.dirName(arena, record.digest);
    if (roots.cached(ctx, name)) |r| return r;
    const json = try std.fmt.allocPrint(arena, "{f}\n", .{std.json.fmt(record, .{ .whitespace = .indent_2 })});
    try roots.writeMeta(arena, io, cache, name, json);
    cache.rename(tmp, cache, name, io) catch |err| {
        // Another process fetched the same root first.
        if (cache.access(io, name, .{})) |_| {} else |_| return err;
    };
    return roots.cached(ctx, name) orelse error.MirrorError;
}

const Rootfs = struct { version: []const u8, applets: []const []const u8 };

/// Makes busybox's applets in the root: the symlinks to /bin/busybox (ls,
/// sed, tar...) that busybox's install script makes by running busybox,
/// which can't run here. The release's minirootfs, where they were made,
/// lists them; it is checked against its published sha256.
fn applets(c: *Client, arena: std.mem.Allocator, releases_url: []const u8, dest: Io.Dir) !Rootfs {
    const yaml = try c.get(try std.fmt.allocPrint(arena, "{s}/latest-releases.yaml", .{releases_url}));
    const rel = minirootfs(yaml, alpine_arch) orelse return error.NoRootfs;
    const tarball = try c.get(try std.fmt.allocPrint(arena, "{s}/{s}", .{ releases_url, rel.file }));
    var sum: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(tarball, &sum, .{});
    const hex = std.fmt.bytesToHex(sum, .lower);
    if (!std.ascii.eqlIgnoreCase(&hex, rel.sha256)) return error.Checksum;

    var src: Io.Reader = .fixed(tarball);
    const zbuf = try arena.alloc(u8, flate.max_window_len);
    var gz: flate.Decompress = .init(&src, .gzip, zbuf);
    var t: layer.Reader = .{ .r = &gz.reader, .arena = arena };
    var out: std.ArrayList([]const u8) = .empty;
    while (t.next() catch |err| return why(&gz, err)) |e| {
        if (e.kind != '2' or !std.mem.eql(u8, e.link, "/bin/busybox")) continue;
        if (std.fs.path.dirname(e.name)) |d| dest.createDirPath(c.ctx.io, d) catch {};
        dest.deleteTree(c.ctx.io, e.name) catch {};
        try dest.symLink(c.ctx.io, "/bin/busybox", e.name, .{});
        try out.append(arena, e.name);
    }
    return .{ .version = rel.version, .applets = out.items };
}

/// What the mariadb package's install script does: the server's user and
/// group, when the root doesn't have them.
fn addMysqlUser(arena: std.mem.Allocator, io: Io, root: Io.Dir) !void {
    try appendLine(arena, io, root, "etc/group", "mysql:x:101:", "mysql:");
    try appendLine(arena, io, root, "etc/passwd", "mysql:x:100:101:mysql:/var/lib/mysql:/sbin/nologin", "mysql:");
}

/// Appends `line` to the file `name`, unless a line there starts with
/// `prefix`. The file is left as it is when it doesn't exist.
fn appendLine(arena: std.mem.Allocator, io: Io, dir: Io.Dir, name: []const u8, line: []const u8, prefix: []const u8) !void {
    const text = dir.readFileAlloc(io, name, arena, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| if (std.mem.startsWith(u8, l, prefix)) return;
    const nl = if (text.len > 0 and text[text.len - 1] != '\n') "\n" else "";
    try dir.writeFile(io, .{ .sub_path = name, .data = try std.fmt.allocPrint(arena, "{s}{s}{s}\n", .{ text, nl, line }) });
}

/// What scripts/root.sh removes by path: Alpine's MariaDB config, whose
/// server section has skip-networking (minimariadb gives MariaDB its options
/// itself), headers, docs and manuals, the test plugin directory, files
/// mariadb-install-db looks for, and scripts for system installs.
const unneeded_paths = [_][]const u8{
    "etc/my.cnf",                                       "etc/my.cnf.d",
    "usr/include",                                      "usr/share/doc",
    "usr/share/man",                                    "usr/share/mariadb/policy",
    "usr/lib/mariadb/plugin/test_pam_modules",          "usr/lib/mariadb/plugin/daemon_example.ini",
    "usr/share/mariadb/mariadb_test_data_timezone.sql", "usr/share/mariadb/maria_add_gis_sp.sql",
    "usr/share/mariadb/mini-benchmark",                 "usr/share/mariadb/binary-configure",
    "usr/share/mariadb/magic",                          "usr/share/mariadb/mysql.server",
    "usr/share/mariadb/mysqld_multi.server",            "usr/share/mariadb/mariadb.logrotate",
    "usr/share/mariadb/wsrep.cnf",                      "usr/share/mariadb/wsrep_notify",
    "usr/sbin/pam_namespace_helper",                    "usr/sbin/pam_timestamp_check",
};

/// What it removes from usr/bin: the embedded server, test and Galera
/// programs, admin scripts and old names.
const unneeded_programs = [_][]const u8{
    "mariadb-embedded",            "mysql_embedded",            "test-connect-t",
    "mariadb-ldb",                 "mysql_ldb",                 "sst_dump",
    "aria_s3_copy",                "mariadb-binlog",            "mysqlbinlog",
    "myrocks_hotbackup",           "mariadb-slap",              "mysqlslap",
    "mariadb-secure-installation", "mysql_secure_installation", "mariadb-migrate-config-file",
    "mariadb-plugin",              "mysql_plugin",              "msql2mysql",
    "mariadb-conv",                "mariadb-waitpid",           "mysql_waitpid",
    "resolve_stack_dump",          "myisamlog",                 "myisampack",
    "aria_ftdump",                 "myisam_ftdump",             "aria_dump_log",
    "aria_pack",                   "aria_read_log",             "mariadb-tzinfo-to-sql",
    "mysql_tzinfo_to_sql",         "wsrep_sst_backup",          "wsrep_sst_common",
    "wsrep_sst_mariabackup",       "wsrep_sst_mysqldump",       "wsrep_sst_rsync",
    "wsrep_sst_rsync_wan",         "galera_new_cluster",        "replace",
    "mariadbd-safe",               "mysqld_safe",
};

/// What it removes from usr/lib/mariadb/plugin: the example and test plugins.
const unneeded_plugins = [_][]const u8{
    "func_test",              "ha_example",        "ha_test_sql_discovery",
    "mypluglib",              "type_test",         "test_sql_service",
    "auth_test_plugin",       "test_versioning",   "plugin_name_non_ascii",
    "plugin_name_ascii",      "dialog_examples",   "adt_null",
    "debug_key_management",   "qa_auth_interface", "qa_auth_server",
    "qa_auth_client",         "auth_0x0100",       "libdaemon_example",
    "example_key_management",
};

/// What stays in usr/lib/security: the pam modules MariaDB can be told to use.
const pam_modules = [_][]const u8{
    "pam_unix.so", "pam_permit.so", "pam_deny.so", "pam_rootok.so", "pam_nologin.so", "pam_warn.so",
};

fn trimTree(arena: std.mem.Allocator, io: Io, root: Io.Dir) !void {
    for (unneeded_paths) |p| root.deleteTree(io, p) catch {};
    for (unneeded_programs) |p| root.deleteTree(io, try std.fmt.allocPrint(arena, "usr/bin/{s}", .{p})) catch {};
    for (unneeded_plugins) |p| root.deleteTree(io, try std.fmt.allocPrint(arena, "usr/lib/mariadb/plugin/{s}.so", .{p})) catch {};

    // Help in other languages than English, leaving the charsets.
    if (root.openDir(io, "usr/share/mariadb", .{ .iterate = true })) |opened| {
        var share = opened;
        defer share.close(io);
        var langs: std.ArrayList([]const u8) = .empty;
        var it = share.iterate();
        while (try it.next(io)) |e| {
            if (e.kind != .directory or std.mem.eql(u8, e.name, "charsets") or std.mem.eql(u8, e.name, "english")) continue;
            try langs.append(arena, try arena.dupe(u8, e.name));
        }
        for (langs.items) |lang| {
            root.deleteFile(io, try std.fmt.allocPrint(arena, "usr/share/mariadb/{s}/errmsg.sys", .{lang})) catch {};
            root.deleteDir(io, try std.fmt.allocPrint(arena, "usr/share/mariadb/{s}", .{lang})) catch {};
        }
    } else |_| {}

    if (root.openDir(io, "usr/lib/security", .{ .iterate = true })) |opened| {
        var security = opened;
        defer security.close(io);
        var rest: std.ArrayList([]const u8) = .empty;
        var it = security.iterate();
        while (try it.next(io)) |e| {
            if (std.mem.eql(u8, e.name, ".") or std.mem.eql(u8, e.name, "..")) continue;
            var keep = false;
            for (pam_modules) |p| if (std.mem.eql(u8, e.name, p)) {
                keep = true;
            };
            if (!keep) try rest.append(arena, try arena.dupe(u8, e.name));
        }
        for (rest.items) |p| root.deleteTree(io, try std.fmt.allocPrint(arena, "usr/lib/security/{s}", .{p})) catch {};
    } else |_| {}
}

/// A digest of a tree's contents, independent of times and ownership: sha256
/// over every entry in path order, as its path, kind, permissions and, for
/// a file, its bytes or, for a symlink, its target. (scripts/root.sh digests
/// a tarball of the tree instead.)
pub fn treeDigest(arena: std.mem.Allocator, io: Io, dir: Io.Dir) ![]const u8 {
    var h: Sha256 = .init(.{});
    var path: std.ArrayList(u8) = .empty;
    try hashDir(arena, io, dir, &h, &path);
    var sum: [Sha256.digest_length]u8 = undefined;
    h.final(&sum);
    return std.fmt.allocPrint(arena, "sha256:{x}", .{&sum});
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn hashDir(arena: std.mem.Allocator, io: Io, dir: Io.Dir, h: *Sha256, path: *std.ArrayList(u8)) anyerror!void {
    const Entry = struct { name: []const u8, kind: Io.File.Kind };
    var entries: std.ArrayList(Entry) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |e| try entries.append(arena, .{ .name = try arena.dupe(u8, e.name), .kind = e.kind });
    // Entries come in the file system's order; the digest takes them sorted.
    std.mem.sort(Entry, entries.items, {}, struct {
        fn lt(_: void, x: Entry, y: Entry) bool {
            return std.mem.lessThan(u8, x.name, y.name);
        }
    }.lt);
    for (entries.items) |e| {
        const start = path.items.len;
        if (start > 0) try path.append(arena, '/');
        try path.appendSlice(arena, e.name);
        defer path.shrinkRetainingCapacity(start);
        h.update(path.items);
        h.update(&.{0});
        var link: [4096]u8 = undefined;
        if (e.kind == .sym_link or e.kind == .unknown) {
            if (dir.readLink(io, e.name, &link)) |n| {
                h.update("l");
                h.update(link[0..n]);
                h.update(&.{0});
                continue;
            } else |_| {}
        }
        const st = try dir.statFile(io, e.name, .{});
        var head: [5]u8 = undefined;
        head[0] = switch (st.kind) {
            .directory => 'd',
            .file => 'f',
            else => 'o',
        };
        const perms: u32 = @as(u32, @intCast(@intFromEnum(st.permissions))) & 0o7777;
        std.mem.writeInt(u32, head[1..5], perms, .little);
        h.update(&head);
        switch (st.kind) {
            .directory => {
                var sub = try dir.openDir(io, e.name, .{ .iterate = true });
                defer sub.close(io);
                try hashDir(arena, io, sub, h, path);
            },
            .file => {
                var size: [8]u8 = undefined;
                std.mem.writeInt(u64, &size, st.size, .little);
                h.update(&size);
                var f = try dir.openFile(io, e.name, .{});
                defer f.close(io);
                var buf: [64 << 10]u8 = undefined;
                var fr = f.reader(io, &.{});
                while (true) {
                    const n = try fr.interface.readSliceShort(&buf);
                    if (n == 0) break;
                    h.update(buf[0..n]);
                }
            },
            else => {},
        }
    }
}

test "series and sources" {
    try std.testing.expectEqualStrings("v3.24", branchFor("11.8").?);
    try std.testing.expectEqualStrings("v3.23", branchFor("11.4").?);
    try std.testing.expectEqualStrings("v3.20", branchFor("10.11").?);
    try std.testing.expectEqualStrings("v3.17", branchFor("10.6").?);
    try std.testing.expect(branchFor("12.3") == null);

    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var env: std.process.Environ.Map = .{ .array_hash_map = .empty, .allocator = arena_state.allocator() };
    try env.put("MINIMARIADB_MIRROR", "https://m.example/alpine/");
    try env.put("MINIMARIADB_ALPINE", "edge");
    const ctx: Ctx = .{
        .gpa = std.testing.allocator,
        .arena = arena_state.allocator(),
        .io = std.testing.io,
        .env = &env,
        .dirs = .{ .runtime = "", .logs = "", .roots = "" },
        .version = "dev",
    };
    const s = Source.fromEnv(ctx);
    try std.testing.expectEqualStrings("https://m.example/alpine", s.display());
    try std.testing.expectEqualStrings("edge", s.release("11.8").?);
    try std.testing.expectEqualStrings("edge", s.release("12.3").?);
    const dflt = Source{ .mirror = default_mirror };
    try std.testing.expectEqualStrings(default_mirror, dflt.display());
    try std.testing.expectEqualStrings("v3.24", dflt.release("11.8").?);
    try std.testing.expect(dflt.release("12.3") == null);
    try std.testing.expectEqualStrings("v3.23", (Source{ .mirror = "m", .branch = "v3.23" }).release("12.3").?);
}

test "index" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const text =
        \\C:Q1
        \\P:mariadb
        \\V:11.8.10-r0
        \\D:mariadb-common=11.8.10-r0 /bin/sh so:libssl.so.3 !mariadb-embedded<11.8
        \\p:cmd:mysqld=11.8.10-r0 cmd:mariadbd=11.8.10-r0
        \\
        \\P:busybox-binsh
        \\V:1.37.0-r31
        \\p:/bin/sh=1.37.0-r31
        \\
        \\P:yash-binsh
        \\V:1.0-r1
        \\p:/bin/sh=1.0-r1
        \\
        \\P:libssl3
        \\V:3.5.9-r1
        \\D:so:libcrypto.so.3>=3.5.9
        \\p:so:libssl.so.3=3.5.9
        \\
        \\P:mariadb-common
        \\V:11.8.10-r0
        \\
    ;
    const ix = try Index.parse(a, text);
    try std.testing.expectEqual(@as(usize, 5), ix.pkgs.count());
    var sel: Selection = .{};
    try resolve(a, &ix, &sel, "mariadb");
    try std.testing.expectEqual(@as(usize, 4), sel.apks.items.len);
    // In install order: mariadb, then what it pulls in.
    try std.testing.expectEqualStrings("mariadb-11.8.10-r0", sel.apks.items[0]);
    try std.testing.expectEqualStrings("mariadb-common-11.8.10-r0", sel.apks.items[1]);
    // Of two providers of /bin/sh, the first in the index.
    try std.testing.expectEqualStrings("busybox-binsh-1.37.0-r31", sel.apks.items[2]);
    try std.testing.expectEqualStrings("libssl3-3.5.9-r1", sel.apks.items[3]);
    // so:libcrypto.so.3 has no provider here: it is missing, not installed.
    try std.testing.expectEqual(@as(usize, 1), sel.missing.items.len);
    try std.testing.expectEqualStrings("so:libcrypto.so.3", sel.missing.items[0]);
    // Nothing is installed twice.
    var again: Selection = .{};
    try resolve(a, &ix, &again, "libssl3");
    try resolve(a, &ix, &again, "libssl3");
    try std.testing.expectEqual(@as(usize, 1), again.apks.items.len);
    // A name nothing provides is missing.
    var none: Selection = .{};
    try resolve(a, &ix, &none, "no-such-package");
    try std.testing.expectEqual(@as(usize, 1), none.missing.items.len);
    try std.testing.expectEqualStrings("no-such-package", none.missing.items[0]);
}

test "signed index spans gzip members" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const bytes = try cat(a, &.{
        try member(a, &.{.{ .name = ".SIGN.RSA.example", .data = "sig" }}),
        try member(a, &.{.{ .name = "APKINDEX", .data = "P:mariadb\nV:11.8.10-r0\n" }}),
    });
    var body: Io.Reader = .fixed(bytes);
    const ix = try Index.parse(a, (try tarEntry(a, &body, "APKINDEX")).?);
    try std.testing.expectEqualStrings("11.8.10-r0", ix.pkgs.get("mariadb").?.version);
}

test "releases" {
    const text =
        \\---
        \\-
        \\  title: "Standard"
        \\  desc: |
        \\    flavor: alpine-something-else
        \\    sha256: nope
        \\  branch: v3.24
        \\  arch: x86_64
        \\  version: 3.24.4
        \\  flavor: alpine-minirootfs
        \\  file: alpine-minirootfs-3.24.4-x86_64.tar.gz
        \\  sha256: 4b14c18f7e90a063b61462ea1462a5732c154bf6adad594974fe6487cd98a8de
        \\-
        \\  branch: v3.24
        \\  arch: aarch64
        \\  version: "3.24.4"
        \\  flavor: alpine-minirootfs
        \\  file: alpine-minirootfs-3.24.4-aarch64.tar.gz
        \\  sha256: 1111111111111111111111111111111111111111111111111111111111111111
        \\  date: 2026-11-05
        \\
    ;
    const x86 = minirootfs(text, "x86_64").?;
    try std.testing.expectEqualStrings("alpine-minirootfs-3.24.4-x86_64.tar.gz", x86.file);
    try std.testing.expectEqualStrings("4b14c18f7e90a063b61462ea1462a5732c154bf6adad594974fe6487cd98a8de", x86.sha256);
    try std.testing.expectEqualStrings("3.24.4", x86.version);
    const arm = minirootfs(text, "aarch64").?;
    try std.testing.expectEqualStrings("alpine-minirootfs-3.24.4-aarch64.tar.gz", arm.file);
    try std.testing.expectEqualStrings("3.24.4", arm.version);
    try std.testing.expect(minirootfs(text, "x86") == null);
    try std.testing.expect(minirootfs("flavor: alpine-minirootfs\n", "x86_64") == null);
}

test "package" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // A package as Alpine makes it: a signature segment, a control segment,
    // then the files. The hard link is installed as a copy.
    const pkg = try cat(a, &.{
        try member(a, &.{.{ .name = ".SIGN.RSA.alpine-devel@lists.alpinelinux.org-616ae350.rsa.pub", .data = "sig" }}),
        try member(a, &.{
            .{ .name = ".PKGINFO", .data = "pkginfo" },
            .{ .name = ".pre-install", .data = "pre" },
            .{ .name = ".post-install", .data = "post" },
            .{ .name = ".trigger", .data = "trigger" },
        }),
        try member(a, &.{
            .{ .name = "./usr/", .kind = '5', .mode = 0o755 },
            .{ .name = "usr/bin/", .kind = '5', .mode = 0o755 },
            .{ .name = "usr/bin/tool", .data = "#!/bin/sh\necho hi\n", .mode = 0o755 },
            .{ .name = "usr/bin/alias", .kind = '1', .link = "usr/bin/tool" },
            .{ .name = "usr/lib/", .kind = '5', .mode = 0o755 },
            .{ .name = "usr/lib/libx.so", .kind = '2', .link = "libx.so.1.2.3" },
            .{ .name = "usr/lib/libx.so.1.2.3", .data = "ELF", .mode = 0o644 },
        }),
    });
    var body: Io.Reader = .fixed(pkg);
    try unpack(std.testing.allocator, io, tmp.dir, &body);

    try tmp.dir.access(io, "usr/bin/tool", .{});
    try tmp.dir.access(io, "usr/bin/alias", .{});
    try tmp.dir.access(io, "usr/lib/libx.so.1.2.3", .{});
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".PKGINFO", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".post-install", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".SIGN.RSA.alpine-devel@lists.alpinelinux.org-616ae350.rsa.pub", .{}));
    try std.testing.expectEqualStrings("#!/bin/sh\necho hi\n", try tmp.dir.readFileAlloc(io, "usr/bin/alias", a, .limited(1 << 20)));
    var link: [64]u8 = undefined;
    try std.testing.expectEqualStrings("libx.so.1.2.3", link[0..try tmp.dir.readLink(io, "usr/lib/libx.so", &link)]);
    const file_mode = @as(u32, @intCast(@intFromEnum((try tmp.dir.statFile(io, "usr/bin/tool", .{})).permissions))) & 0o777;
    const dir_mode = @as(u32, @intCast(@intFromEnum((try tmp.dir.statFile(io, "usr/bin", .{})).permissions))) & 0o777;
    try std.testing.expectEqual(@as(u32, 0o755), file_mode);
    try std.testing.expectEqual(@as(u32, 0o755), dir_mode);

    // Without a signature, a package has two segments.
    var plain: Io.Reader = .fixed(try cat(a, &.{
        try member(a, &.{.{ .name = ".PKGINFO", .data = "pkginfo" }}),
        try member(a, &.{.{ .name = "etc/conf", .data = "x" }}),
    }));
    try unpack(std.testing.allocator, io, tmp.dir, &plain);
    try std.testing.expectEqualStrings("x", try tmp.dir.readFileAlloc(io, "etc/conf", a, .limited(1 << 20)));

    // A package cut short, and one with a damaged checksum, are refused.
    const two = try cat(a, &.{
        try member(a, &.{.{ .name = ".PKGINFO", .data = "pkginfo" }}),
        try member(a, &.{.{ .name = "etc/short", .data = "cut" }}),
    });
    var cut: Io.Reader = .fixed(two[0 .. two.len - 5]);
    try std.testing.expectError(error.BadPackage, unpack(std.testing.allocator, io, tmp.dir, &cut));
    const damaged = try a.dupe(u8, two);
    damaged[damaged.len - 6] ^= 0xff;
    var bad: Io.Reader = .fixed(damaged);
    try std.testing.expectError(error.BadPackage, unpack(std.testing.allocator, io, tmp.dir, &bad));
}

test "tree" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const d = tmp.dir;

    try d.createDirPath(io, "etc");
    try d.writeFile(io, .{ .sub_path = "etc/passwd", .data = "root:x:0:0::/root:/bin/sh" });
    try d.writeFile(io, .{ .sub_path = "etc/group", .data = "root:x:0:\n" });
    try addMysqlUser(a, io, d);
    try std.testing.expectEqualStrings("root:x:0:0::/root:/bin/sh\nmysql:x:100:101:mysql:/var/lib/mysql:/sbin/nologin\n", try d.readFileAlloc(io, "etc/passwd", a, .limited(1 << 20)));
    try std.testing.expectEqualStrings("root:x:0:\nmysql:x:101:\n", try d.readFileAlloc(io, "etc/group", a, .limited(1 << 20)));
    // Again: nothing changes.
    try addMysqlUser(a, io, d);
    try std.testing.expectEqualStrings("root:x:0:\nmysql:x:101:\n", try d.readFileAlloc(io, "etc/group", a, .limited(1 << 20)));

    try d.createDirPath(io, "usr/share/mariadb/charsets");
    try d.createDirPath(io, "usr/share/mariadb/english");
    try d.createDirPath(io, "usr/share/mariadb/swedish");
    try d.createDirPath(io, "usr/share/mariadb/french/keep");
    try d.createDirPath(io, "usr/bin");
    try d.createDirPath(io, "usr/lib/mariadb/plugin");
    try d.createDirPath(io, "usr/lib/security");
    try d.writeFile(io, .{ .sub_path = "usr/share/mariadb/charsets/utf8.xml", .data = "x" });
    try d.writeFile(io, .{ .sub_path = "usr/share/mariadb/english/errmsg.sys", .data = "x" });
    try d.writeFile(io, .{ .sub_path = "usr/share/mariadb/swedish/errmsg.sys", .data = "x" });
    try d.writeFile(io, .{ .sub_path = "usr/share/mariadb/french/errmsg.sys", .data = "x" });
    try d.writeFile(io, .{ .sub_path = "usr/bin/mariadbd", .data = "x" });
    try d.writeFile(io, .{ .sub_path = "usr/bin/mariadb-slap", .data = "x" });
    try d.writeFile(io, .{ .sub_path = "usr/lib/mariadb/plugin/ha_example.so", .data = "x" });
    try d.writeFile(io, .{ .sub_path = "usr/lib/mariadb/plugin/ha_innodb.so", .data = "x" });
    try d.writeFile(io, .{ .sub_path = "usr/lib/security/pam_unix.so", .data = "x" });
    try d.writeFile(io, .{ .sub_path = "usr/lib/security/pam_debug.so", .data = "x" });
    try trimTree(a, io, d);
    try d.access(io, "usr/share/mariadb/charsets/utf8.xml", .{});
    try d.access(io, "usr/share/mariadb/english/errmsg.sys", .{});
    try d.access(io, "usr/share/mariadb/french/keep", .{});
    // The Swedish directory, with nothing else in it, goes entirely.
    try std.testing.expectError(error.FileNotFound, d.access(io, "usr/share/mariadb/swedish", .{}));
    try std.testing.expectError(error.FileNotFound, d.access(io, "usr/share/mariadb/french/errmsg.sys", .{}));
    try d.access(io, "usr/bin/mariadbd", .{});
    try std.testing.expectError(error.FileNotFound, d.access(io, "usr/bin/mariadb-slap", .{}));
    try d.access(io, "usr/lib/mariadb/plugin/ha_innodb.so", .{});
    try std.testing.expectError(error.FileNotFound, d.access(io, "usr/lib/mariadb/plugin/ha_example.so", .{}));
    try d.access(io, "usr/lib/security/pam_unix.so", .{});
    try std.testing.expectError(error.FileNotFound, d.access(io, "usr/lib/security/pam_debug.so", .{}));

    // The digest follows the contents, not the order they were made in.
    const first = try treeDigest(a, io, d);
    try std.testing.expectEqualStrings(first, try treeDigest(a, io, d));
    try d.symLink(io, "/bin/busybox", "usr/bin/ls", .{});
    const linked = try treeDigest(a, io, d);
    try std.testing.expect(!std.mem.eql(u8, first, linked));
    try d.writeFile(io, .{ .sub_path = "usr/bin/mariadbd", .data = "y" });
    try std.testing.expect(!std.mem.eql(u8, linked, try treeDigest(a, io, d)));
}

/// A file of a test package's tar segment.
const TestFile = struct { name: []const u8, data: []const u8 = "", kind: u8 = '0', link: []const u8 = "", mode: u32 = 0o644 };

/// `files` as a tar stream, ending with its end-of-archive blocks.
fn tarOf(arena: std.mem.Allocator, files: []const TestFile) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (files) |f| {
        var h: [512]u8 = @splat(0);
        @memcpy(h[0..f.name.len], f.name);
        @memcpy(h[100..108], "0000644\x00");
        _ = std.fmt.bufPrint(h[100..108], "{o:0>7}", .{f.mode}) catch unreachable;
        @memcpy(h[124..136], "00000000000\x00");
        _ = std.fmt.bufPrint(h[124..136], "{o:0>11}", .{f.data.len}) catch unreachable;
        h[156] = f.kind;
        @memcpy(h[157..][0..f.link.len], f.link);
        @memcpy(h[257..263], "ustar\x00");
        @memset(h[148..156], ' ');
        var sum: u32 = 0;
        for (h) |b| sum += b;
        _ = std.fmt.bufPrint(h[148..155], "{o:0>6}\x00", .{sum}) catch unreachable;
        try out.appendSlice(arena, &h);
        try out.appendSlice(arena, f.data);
        try out.appendNTimes(arena, 0, (512 - f.data.len % 512) % 512);
    }
    try out.appendNTimes(arena, 0, 1024);
    return out.items;
}

/// `files` as one gzip member.
fn member(arena: std.mem.Allocator, files: []const TestFile) ![]const u8 {
    var out: Io.Writer.Allocating = try .initCapacity(arena, 64 << 10);
    var buf: [flate.max_window_len]u8 = undefined;
    var gz = try flate.Compress.init(&out.writer, &buf, .gzip, .level_4);
    try gz.writer.writeAll(try tarOf(arena, files));
    try gz.finish();
    try out.writer.flush();
    return out.written();
}

fn cat(arena: std.mem.Allocator, parts: []const []const u8) ![]const u8 {
    return std.mem.concat(arena, u8, parts);
}
