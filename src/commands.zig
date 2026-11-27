//! The commands.

const std = @import("std");
const builtin = @import("builtin");
const h9 = @import("h9");
const native = @import("build_options").native;
const Ctx = @import("ctx.zig").Ctx;
const cli = @import("cli.zig");
const config = @import("config.zig");
const dbdir_mod = @import("dbdir.zig");
const client = @import("client.zig");
const control = @import("control.zig");
const server = @import("server.zig");
const roots = @import("roots.zig");
const apk = @import("apk.zig");
const vm = @import("vm.zig");
const net = @import("net.zig");
const paths = @import("paths.zig");
const mywire = @import("mywire.zig");
const sql = @import("sql.zig");
const host = @import("host.zig");

const Instance = dbdir_mod.Instance;

/// MariaDB's own port.
const default_port: u16 = 3306;

pub fn usageError(ctx: Ctx, comptime fmt: []const u8, args: anytype) u8 {
    ctx.warn(fmt, args);
    std.debug.print("Run minimariadb --help for usage.\n", .{});
    return 2;
}

/// Opens the .mariadb named on the command line, explaining a failure.
fn openInstance(ctx: Ctx, path: []const u8) ?Instance {
    return dbdir_mod.open(ctx.arena, ctx.io, path) catch |err| {
        switch (err) {
            error.NotFound => ctx.warn("{s} doesn't exist (minimariadb init {s} creates it)", .{ path, path }),
            error.NotInstance => ctx.warn("{s} isn't a .mariadb: it has no minimariadb.toml", .{path}),
            error.BadConfig => ctx.warn("{s}/minimariadb.toml is unreadable or malformed", .{path}),
            error.NewerFormat => ctx.warn("{s} was made by a newer minimariadb (its format is newer than {d}); upgrade minimariadb to open it", .{ path, config.format_version }),
            error.OutOfMemory => ctx.warn("out of memory", .{}),
        }
        return null;
    };
}

/// The settings for a new .mariadb at `path`: the superuser root with a
/// password from MARIADB_ROOT_PASSWORD or made up, and the database
/// MARIADB_DATABASE names or the directory's.
fn newConfig(ctx: Ctx, args: cli.Args, path: []const u8) !config.Config {
    const meta = try roots.embeddedMeta(ctx.arena);
    const port = if (args.flag(&.{"port"})) |v|
        std.fmt.parseInt(u16, v, 10) catch return error.BadPort
    else if (native)
        // Without TCP (h9's web host), the port only names the socket.
        net.freePort() catch default_port
    else
        try net.freePort();
    const database = ctx.getenv("MARIADB_DATABASE") orelse dbdir_mod.defaultDatabase(path);
    if (!dbdir_mod.validDatabaseName(database)) return error.BadDatabase;
    return .{
        .mariadb_major = meta.major,
        .mariadb_arch = roots.host_arch,
        .mariadb_digest = meta.digest,
        .user = "root",
        .password = ctx.getenv("MARIADB_ROOT_PASSWORD") orelse try dbdir_mod.generatePassword(ctx.arena, ctx.io),
        .database = database,
        .port = port,
    };
}

/// Opens the .mariadb, creating it if it's missing (shell, url, run and the
/// bare form). A new one's data directory is made by its first server.
fn openOrCreate(ctx: Ctx, args: cli.Args, path: []const u8) ?Instance {
    if (std.Io.Dir.cwd().access(ctx.io, path, .{})) |_| {
        return openInstance(ctx, path);
    } else |_| {}
    const c = newConfig(ctx, args, path) catch |err| {
        switch (err) {
            error.BadPort => ctx.warn("--port takes a port number", .{}),
            error.BadDatabase => ctx.warn("MARIADB_DATABASE takes a database name: letters, digits, `_`, `-` and `$`, at most 64", .{}),
            else => ctx.warn("creating {s}: {t}", .{ path, err }),
        }
        return null;
    };
    const p = dbdir_mod.create(ctx.arena, ctx.io, path, c) catch |err| {
        ctx.warn("creating {s}: {t}", .{ path, err });
        return null;
    };
    ctx.warn("creating {s}", .{path});
    return p;
}

pub fn init(ctx: Ctx, args: cli.Args) !u8 {
    const path = args.instance() orelse return usageError(ctx, "init needs a .mariadb path", .{});
    if (std.Io.Dir.cwd().access(ctx.io, path, .{})) |_| return ctx.fail("{s} already exists", .{path}) else |_| {}
    var c = newConfig(ctx, args, path) catch |err| switch (err) {
        error.BadPort => return usageError(ctx, "--port takes a port number", .{}),
        error.BadDatabase => return usageError(ctx, "MARIADB_DATABASE takes a database name: letters, digits, `_`, `-` and `$`, at most 64", .{}),
        else => return err,
    };
    // --mariadb MAJOR: the newest root for that series, downloaded if need be.
    if (args.flag(&.{"mariadb"})) |m| {
        if (!roots.validMajor(m)) return usageError(ctx, "--mariadb takes a MariaDB series, such as 11.8 or 10.11", .{});
        const r = roots.forMajor(ctx, m, .{}) catch |err| switch (err) {
            error.NoRoot => return 1,
            else => return err,
        };
        c.mariadb_major = r.meta.major;
        c.mariadb_arch = r.meta.arch;
        c.mariadb_digest = r.meta.digest;
    }
    const p = try dbdir_mod.create(ctx.arena, ctx.io, path, c);
    const code = server.initialize(ctx, p) catch |err| blk: {
        ctx.warn("{t}", .{err});
        break :blk 1;
    };
    if (code != 0 or !p.initialized(ctx.arena, ctx.io)) {
        ctx.warn("initializing {s} failed; its log ends:", .{path});
        client.printLogTail(ctx, p, 20);
        std.Io.Dir.cwd().deleteTree(ctx.io, p.path) catch {};
        return 1;
    }
    const opened = (dbdir_mod.open(ctx.arena, ctx.io, p.path) catch p).config.mariadb_last_opened;
    var buf: [256]u8 = undefined;
    var out = ctx.stdout(&buf);
    try out.interface.print("created {s} (MariaDB {s}, database {s})\n", .{ path, opened, c.database });
    try out.interface.flush();
    return 0;
}

pub fn serve(ctx: Ctx, args: cli.Args) !u8 {
    const path = args.instance() orelse return usageError(ctx, "serve needs a .mariadb path", .{});
    const p = openInstance(ctx, path) orelse return 1;
    var opts: server.Options = .{
        .listen = args.flag(&.{"listen"}) orelse if (native and !net.tcpAvailable()) "none" else "127.0.0.1",
        .log_file = args.flag(&.{"log"}),
        .foreground = !args.has(&.{"background"}),
        .mariadb_args = args.rest,
    };
    if (args.flag(&.{ "p", "port" })) |v| opts.port = std.fmt.parseInt(u16, v, 10) catch return usageError(ctx, "-p takes a port number", .{});
    if (args.flag(&.{"idle"})) |v| opts.idle_timeout = std.fmt.parseInt(i64, v, 10) catch return usageError(ctx, "--idle takes seconds", .{});
    if (net.socketOnly(opts.listen) and !native)
        return ctx.fail("--listen none needs the Linux build of minimariadb, whose MariaDB socket is on this host", .{});
    // Before the server takes its lock and starts a new log.
    if (server.checkListen(ctx, opts.listen)) |code| return code;
    if (opts.log_file) |l| opts.log_file = try dbdir_mod.absolute(ctx.arena, ctx.io, l);
    return server.serve(ctx, p, opts);
}

pub fn stop(ctx: Ctx, args: cli.Args) !u8 {
    const path = args.instance() orelse return usageError(ctx, "stop needs a .mariadb path", .{});
    const p = openInstance(ctx, path) orelse return 1;
    const r = try client.find(ctx, p) orelse {
        ctx.warn("no server is running for {s}", .{path});
        return 0;
    };
    client.stop(ctx, p, r) catch |err| return ctx.fail("stopping {s}: {t}", .{ path, err });
    return 0;
}

/// Exit code for `status` when no server is running.
pub const exit_stopped = 3;

pub fn status(ctx: Ctx, args: cli.Args) !u8 {
    const path = args.instance() orelse return usageError(ctx, "status needs a .mariadb path", .{});
    const p = openInstance(ctx, path) orelse return 1;
    var buf: [1024]u8 = undefined;
    var out = ctx.stdout(&buf);
    const w = &out.interface;
    defer w.flush() catch {};
    const r = try client.find(ctx, p) orelse {
        try w.print("{s}: stopped\n", .{path});
        try w.print("  mariadb   {s} ({s})\n", .{ p.config.mariadb_major, if (p.config.mariadb_last_opened.len > 0) p.config.mariadb_last_opened else "never started" });
        try w.print("  port      {d} (preferred)\n", .{p.config.port});
        return exit_stopped;
    };
    const st = client.status(ctx, r) catch |err| return ctx.fail("asking the server: {t}", .{err});
    const now = std.Io.Clock.real.now(ctx.io).toSeconds();
    try w.print("{s}: {s}\n", .{ path, if (std.mem.eql(u8, st.state, "ready")) "running" else st.state });
    try w.print("  mariadb   {s}\n", .{st.mariadb_version});
    if (net.socketOnly(st.listen))
        try w.print("  listen    {s}\n", .{st.socket})
    else
        try w.print("  listen    {s}:{d}\n", .{ st.listen, st.port });
    try w.print("  pid       {d}\n", .{st.pid});
    if (st.clients >= 0) try w.print("  clients   {d}\n", .{st.clients});
    try w.print("  uptime    {d}s\n", .{now - st.started});
    if (st.idle_timeout > 0) try w.print("  idle stop after {d}s without clients\n", .{st.idle_timeout}) else try w.print("  idle stop never (foreground)\n", .{});
    try w.print("  minimariadb {s}\n", .{st.version});
    return 0;
}

/// Percent-encodes a URL component.
fn escape(arena: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |ch| {
        if (std.ascii.isAlphanumeric(ch) or std.mem.indexOfScalar(u8, "-._~", ch) != null) {
            try out.append(arena, ch);
        } else try out.print(arena, "%{X:0>2}", .{ch});
    }
    return out.items;
}

/// Decodes a URL component's %XX escapes.
fn unescape(arena: std.mem.Allocator, s: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, s, '%') == null) return s;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '%' and i + 2 < s.len) {
            if (std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16)) |b| {
                try out.append(arena, b);
                i += 3;
                continue;
            } else |_| {}
        }
        try out.append(arena, s[i]);
        i += 1;
    }
    return out.items;
}

/// A connection to a server, as the app-facing commands describe it.
const Conn = struct {
    /// A TCP host, or a socket's path (the Linux build with `--listen none`).
    host: []const u8,
    port: u16,
    user: []const u8,
    password: []const u8,
    database: []const u8,

    fn isSocket(c: Conn) bool {
        return c.host.len > 0 and c.host[0] == '/';
    }

    /// mysql://user:password@host:port/database
    fn url(c: Conn, arena: std.mem.Allocator) ![]const u8 {
        if (c.isSocket())
            return std.fmt.allocPrint(arena, "mysql://{s}:{s}@localhost/{s}?unix_socket={s}", .{
                try escape(arena, c.user), try escape(arena, c.password), try escape(arena, c.database), try escape(arena, c.host),
            });
        const h = if (std.mem.indexOfScalar(u8, c.host, ':') != null) try std.fmt.allocPrint(arena, "[{s}]", .{c.host}) else c.host;
        return std.fmt.allocPrint(arena, "mysql://{s}:{s}@{s}:{d}/{s}", .{
            try escape(arena, c.user), try escape(arena, c.password), h, c.port, try escape(arena, c.database),
        });
    }

    /// The connection as MariaDB's clients and drivers read it from the
    /// environment.
    fn env(c: Conn, arena: std.mem.Allocator) ![]const h9.EnvVar {
        var out: std.ArrayList(h9.EnvVar) = .empty;
        if (c.isSocket()) {
            try out.append(arena, .{ .name = "MYSQL_UNIX_PORT", .value = c.host });
        } else {
            try out.appendSlice(arena, &.{
                .{ .name = "MYSQL_HOST", .value = c.host },
                .{ .name = "MYSQL_TCP_PORT", .value = try std.fmt.allocPrint(arena, "{d}", .{c.port}) },
            });
        }
        try out.appendSlice(arena, &.{
            .{ .name = "MYSQL_USER", .value = c.user },
            .{ .name = "MYSQL_PWD", .value = c.password },
        });
        if (c.database.len > 0) try out.append(arena, .{ .name = "MYSQL_DATABASE", .value = c.database });
        return out.items;
    }

    /// What connects a MariaDB client to this server, for its command line
    /// after its name. mariadb-dump and mariadb-admin ignore MYSQL_HOST and
    /// MYSQL_TCP_PORT, so the host and port go here; the password stays in
    /// the environment.
    fn clientArgs(c: Conn, arena: std.mem.Allocator, with_database: bool) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        if (c.isSocket()) {
            // The socket-only server intentionally has no TLS.
            try out.appendSlice(arena, &.{ "--skip-ssl", try std.fmt.allocPrint(arena, "--socket={s}", .{c.host}) });
        } else {
            // Keep certificate verification for TCP, and suppress the warning
            // about using an environment password by setting it explicitly.
            try out.appendSlice(arena, &.{ "--ssl-verify-server-cert", "-h", c.host, "-P", try std.fmt.allocPrint(arena, "{d}", .{c.port}) });
        }
        try out.appendSlice(arena, &.{ "-u", c.user });
        if (with_database and c.database.len > 0)
            try out.append(arena, try std.fmt.allocPrint(arena, "--database={s}", .{c.database}));
        return out.items;
    }
};

/// A mysql:// URL (mariadb:// too):
/// mysql://[user[:password]@][host][:port]/[database]. A query or fragment
/// is ignored.
fn parseUrl(arena: std.mem.Allocator, u: []const u8) !Conn {
    const scheme_end = std.mem.indexOf(u8, u, "://") orelse return error.BadUrl;
    const rest = u[scheme_end + 3 ..];
    const authority_end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    const authority = rest[0..authority_end];
    var c: Conn = .{ .host = "127.0.0.1", .port = default_port, .user = "", .password = "", .database = "" };
    const hostport = if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at| blk: {
        const userinfo = authority[0..at];
        if (std.mem.indexOfScalar(u8, userinfo, ':')) |colon| {
            c.user = try unescape(arena, userinfo[0..colon]);
            c.password = try unescape(arena, userinfo[colon + 1 ..]);
        } else c.user = try unescape(arena, userinfo);
        break :blk authority[at + 1 ..];
    } else authority;
    if (hostport.len > 0) {
        if (hostport[0] == '[') {
            const close = std.mem.indexOfScalar(u8, hostport, ']') orelse return error.BadUrl;
            c.host = hostport[1..close];
            if (close + 1 < hostport.len) {
                if (hostport[close + 1] != ':') return error.BadUrl;
                c.port = std.fmt.parseInt(u16, hostport[close + 2 ..], 10) catch return error.BadUrl;
            }
        } else if (std.mem.lastIndexOfScalar(u8, hostport, ':')) |colon| {
            c.host = try unescape(arena, hostport[0..colon]);
            c.port = std.fmt.parseInt(u16, hostport[colon + 1 ..], 10) catch return error.BadUrl;
        } else c.host = try unescape(arena, hostport);
    }
    if (authority_end < rest.len and rest[authority_end] == '/') {
        const path = rest[authority_end + 1 ..];
        const path_end = std.mem.indexOfAny(u8, path, "?#") orelse path.len;
        c.database = try unescape(arena, path[0..path_end]);
    }
    // With no user in it, there's nothing to log in as.
    if (c.user.len == 0) return error.BadUrl;
    return c;
}

/// Whether `target` is a URL rather than a .mariadb.
fn isUrl(target: []const u8) bool {
    return std.mem.startsWith(u8, target, "mysql://") or std.mem.startsWith(u8, target, "mariadb://");
}

/// Connection details for a .mariadb: the running server's, or the stored
/// port on loopback.
fn connFor(args: cli.Args, p: Instance, r: ?client.Running) Conn {
    return .{
        .host = if (r) |rr| net.clientHost(rr.info.listen, rr.info.socket) else "127.0.0.1",
        .port = if (r) |rr| rr.info.port else p.config.port,
        .user = p.config.user,
        .password = p.config.password,
        .database = args.flag(&.{ "d", "db" }) orelse p.config.database,
    };
}

pub fn url(ctx: Ctx, args: cli.Args) !u8 {
    const path = args.instance() orelse return usageError(ctx, "url needs a .mariadb path", .{});
    const p = openOrCreate(ctx, args, path) orelse return 1;
    const r = try client.find(ctx, p);
    var buf: [512]u8 = undefined;
    var out = ctx.stdout(&buf);
    try out.interface.print("{s}\n", .{try connFor(args, p, r).url(ctx.arena)});
    try out.interface.flush();
    return 0;
}

pub fn logs(ctx: Ctx, args: cli.Args) !u8 {
    const path = args.instance() orelse return usageError(ctx, "logs needs a .mariadb path", .{});
    const p = openInstance(ctx, path) orelse return 1;
    const follow = args.has(&.{ "f", "follow" });
    var buf: [4096]u8 = undefined;
    var out = ctx.stdout(&buf);
    if (try client.find(ctx, p)) |r| {
        if (try control.stream(ctx.arena, ctx.io, r.info.control, if (follow) "logs follow" else "logs", &out.interface)) |msg|
            return ctx.fail("server: {s}", .{msg});
        return 0;
    }
    // No server: the last one's log file.
    const key = try paths.key(ctx.arena, p.path);
    const log_path = try ctx.dirs.logFor(ctx.arena, key);
    const text = std.Io.Dir.cwd().readFileAlloc(ctx.io, log_path, ctx.arena, .limited(1 << 30)) catch {
        ctx.warn("no server is running for {s}, and it has no log yet", .{path});
        return 0;
    };
    try out.interface.writeAll(text);
    try out.interface.flush();
    return 0;
}

/// The caller's working directory, for a tool machine's cwd.
fn hostCwd(ctx: Ctx) ![]const u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(ctx.io, ".", ctx.arena);
}

/// A tool to run against a .mariadb's server.
const Tool = struct {
    /// The program, as the MariaDB root names it.
    name: []const u8,
    /// Whether it's a MariaDB client, which gets the connection on its
    /// command line (`Conn.clientArgs`) after its name.
    connect: bool = false,
    /// The database with that, as `--database=`: the mariadb shell's way,
    /// where a database named after it on the command line wins. The
    /// other clients take theirs by position (`DbArg`).
    database: ?[]const u8 = null,
    /// What follows, before the tool's own arguments.
    before: []const []const u8 = &.{},
    /// The tool's own arguments, last, where they override the above.
    after: []const []const u8 = &.{},
    /// Its stdin instead of the caller's (restore's dump file).
    in: ?*host.Stdin = null,
};

/// Runs a tool in a machine of its own connected to the .mariadb's server,
/// which starts if need be, and returns its exit code.
fn runToolOn(ctx: Ctx, args: cli.Args, p: Instance, t: Tool) !u8 {
    const arena = ctx.arena;
    const root = roots.forInstance(ctx, p) catch |err| switch (err) {
        error.NoRoot => return 1,
        else => return err,
    };
    const r = client.ensure(ctx, p, .{ .idle_timeout = idleTimeout(ctx) }) catch |err| switch (err) {
        error.ServerFailed => return 1,
        else => return ctx.fail("starting the server for {s}: {t}", .{ p.path, err }),
    };
    const conn = connFor(args, p, r);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(arena, t.name);
    if (t.connect) try argv.appendSlice(arena, try conn.clientArgs(arena, t.database != null));
    try argv.appendSlice(arena, t.before);
    try argv.appendSlice(arena, t.after);
    const env = try vm.environment(arena, root.meta, try conn.env(arena));
    return vm.runTool(ctx.gpa, ctx.io, ctx.env, .{ .root = root, .cwd = try hostCwd(ctx), .env = env, .argv = argv.items, .in = t.in });
}

/// MINIMARIADB_IDLE, in seconds.
pub fn idleTimeout(ctx: Ctx) i64 {
    const v = ctx.getenv("MINIMARIADB_IDLE") orelse return client.default_idle;
    return std.fmt.parseInt(i64, v, 10) catch client.default_idle;
}

/// How a MariaDB client takes its database. None reads it from the
/// environment, as psql reads PGDATABASE, so minimariadb passes it on the
/// command line, where the tool's own arguments come last and win.
const DbArg = enum {
    /// The shell (mariadb): `--database=`. A database named after it on the
    /// command line wins.
    shell,
    /// mariadb-dump and mariadb-check: by position, last. Each needs one,
    /// so it gets the .mariadb's unless its own arguments choose databases.
    dump,
    /// mariadb-show: by position, last. Without one it lists every
    /// database, so only `-d` passes one.
    all,
    /// mariadb-import: by position, first, before its files. `-d` names one.
    import,
    /// mariadb-admin has no database.
    none,
};

/// The tools that are MariaDB's clients, by the names Alpine gives them
/// and the MySQL ones they answer to.
const clients = [_]struct { name: []const u8, db: DbArg }{
    .{ .name = "mariadb", .db = .shell },
    .{ .name = "mysql", .db = .shell },
    .{ .name = "mariadb-dump", .db = .dump },
    .{ .name = "mysqldump", .db = .dump },
    .{ .name = "mariadb-check", .db = .dump },
    .{ .name = "mysqlcheck", .db = .dump },
    .{ .name = "mariadb-show", .db = .all },
    .{ .name = "mysqlshow", .db = .all },
    .{ .name = "mariadb-import", .db = .import },
    .{ .name = "mysqlimport", .db = .import },
    .{ .name = "mariadb-admin", .db = .none },
    .{ .name = "mysqladmin", .db = .none },
};

/// How `tool` takes its database, if it's one of MariaDB's clients.
fn clientDb(tool: []const u8) ?DbArg {
    const base = std.fs.path.basename(tool);
    for (clients) |c| if (std.mem.eql(u8, base, c.name)) return c.db;
    return null;
}

/// mariadb-dump's options that take their value as the next argument, as
/// `mariadb-dump --help` lists them (`--where=name`, `-w name`); with the
/// `=` form nothing follows.
const dump_value_long = [_][]const u8{
    "as-of",                         "character-sets-dir",   "compatible",
    "default-character-set",         "defaults-extra-file",  "defaults-file",
    "defaults-group-suffix",         "debug",                "dir",
    "dump-slave",                    "fields-enclosed-by",   "fields-escaped-by",
    "fields-optionally-enclosed-by", "fields-terminated-by", "host",
    "ignore-database",               "ignore-table",         "ignore-table-data",
    "lines-terminated-by",           "log-error",            "master-data",
    "max-allowed-packet",            "max-statement-time",   "net-buffer-length",
    "parallel",                      "password",             "plugin-dir",
    "port",                          "protocol",             "result-file",
    "socket",                        "ssl-ca",               "ssl-capath",
    "ssl-cert",                      "ssl-cipher",           "ssl-crl",
    "ssl-crlpath",                   "ssl-fp",               "ssl-fplist",
    "system",                        "tab",                  "tls-version",
    "user",                          "where",
};

/// The short ones, each with a value: -D -h -j -p -P -r -S -T -u -w.
const dump_value_short = "DhjpPrSTuw";

fn takesDumpValue(name: []const u8) bool {
    for (dump_value_long) |o| if (std.mem.eql(u8, name, o)) return true;
    return false;
}

/// Whether an argument of mariadb-dump's names something by position: it
/// isn't an option, nor the value of the one before it. A mistake only
/// leaves the database to the tool, which then asks for one.
fn hasPositional(argv: []const []const u8) bool {
    var value_next = false;
    for (argv, 0..) |a, i| {
        if (value_next) {
            value_next = false;
        } else if (std.mem.eql(u8, a, "--")) {
            // After `--`, everything is by position.
            return i + 1 < argv.len;
        } else if (std.mem.startsWith(u8, a, "--")) {
            const name = a[2..];
            value_next = std.mem.indexOfScalar(u8, name, '=') == null and takesDumpValue(name);
        } else if (a.len > 1 and a[0] == '-') {
            value_next = a.len == 2 and std.mem.indexOfScalar(u8, dump_value_short, a[1]) != null;
        } else return true;
    }
    return false;
}

/// Whether mariadb-dump's and mariadb-check's own arguments choose every
/// database, so they get none by position: `--all-databases` (`-A`) or
/// mariadb-dump's `--system`.
fn dumpsEverything(argv: []const []const u8) bool {
    return hasShort(argv, 'A') or hasLong(argv, "all-databases") or hasLong(argv, "system");
}

/// The database a command connects to: `-d`'s, else the .mariadb's.
fn databaseOf(args: cli.Args, p: Instance) ?[]const u8 {
    const db = args.flag(&.{ "d", "db" }) orelse p.config.database;
    return if (db.len > 0) db else null;
}

/// The database mariadb-dump gets, by position: `-d`'s, else the
/// .mariadb's, unless `argv`, its own arguments, choose for it.
fn dumpDatabase(args: cli.Args, p: Instance, argv: []const []const u8) ?[]const u8 {
    if (dumpsEverything(argv)) return null;
    if (args.flag(&.{ "d", "db" })) |db| return db;
    if (hasPositional(argv)) return null;
    return databaseOf(args, p);
}

/// `argv` with `last` after it.
fn withLast(arena: std.mem.Allocator, argv: []const []const u8, last: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try out.appendSlice(arena, argv);
    try out.append(arena, last);
    return out.items;
}

/// SQL statements as one `mariadb -e` argument.
fn statements(arena: std.mem.Allocator, sqls: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (sqls) |s| {
        try out.appendSlice(arena, std.mem.trim(u8, s, " \t\r\n;"));
        try out.appendSlice(arena, ";\n");
    }
    return out.items;
}

/// Whether `argv` has `--name`, as `--name` or `--name=value`.
fn hasLong(argv: []const []const u8, name: []const u8) bool {
    for (argv) |a| {
        if (std.mem.startsWith(u8, a, "--") and std.mem.startsWith(u8, a[2..], name) and (a.len == name.len + 2 or a[name.len + 2] == '=')) return true;
    }
    return false;
}

pub fn shell(ctx: Ctx, args: cli.Args) !u8 {
    const target = args.instance() orelse return usageError(ctx, "shell needs a .mariadb path or a mysql:// URL", .{});
    if (isUrl(target)) {
        // A URL: mariadb on that server, from a tool machine on the embedded
        // root, as for a .mariadb's.
        const conn = parseUrl(ctx.arena, target) catch return usageError(ctx, "{s} isn't a mysql://user:password@host:port/database URL", .{target});
        const root = try roots.embedded(ctx.gpa, ctx.arena, ctx.io, ctx.dirs.roots);
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(ctx.arena, "mariadb");
        try argv.appendSlice(ctx.arena, try conn.clientArgs(ctx.arena, true));
        if (args.positional.len > 1) try argv.appendSlice(ctx.arena, &.{ "-e", try statements(ctx.arena, args.positional[1..]) });
        try argv.appendSlice(ctx.arena, args.rest);
        const env = try vm.environment(ctx.arena, root.meta, try conn.env(ctx.arena));
        return vm.runTool(ctx.gpa, ctx.io, ctx.env, .{ .root = root, .cwd = try hostCwd(ctx), .env = env, .argv = argv.items });
    }
    const p = openOrCreate(ctx, args, target) orelse return 1;
    var before: std.ArrayList([]const u8) = .empty;
    if (args.positional.len > 1) try before.appendSlice(ctx.arena, &.{ "-e", try statements(ctx.arena, args.positional[1..]) });
    return runToolOn(ctx, args, p, .{
        .name = "mariadb",
        .connect = true,
        .database = databaseOf(args, p),
        .before = before.items,
        .after = args.rest,
    });
}

pub fn exec(ctx: Ctx, args: cli.Args) !u8 {
    const path = args.instance() orelse return usageError(ctx, "exec needs a .mariadb path", .{});
    if (args.rest.len == 0) return usageError(ctx, "exec needs a tool: minimariadb exec {s} -- TOOL [args]", .{path});
    const p = openInstance(ctx, path) orelse return 1;
    const tool = args.rest[0];
    const rest = args.rest[1..];
    var t: Tool = .{ .name = tool, .after = rest };
    // No MariaDB tool reads its database from the environment, as psql
    // reads PGDATABASE, so each gets the .mariadb's (or -d's) on its
    // command line, the way it takes one, with its own arguments last.
    const db = args.flag(&.{ "d", "db" });
    if (clientDb(tool)) |kind| switch (kind) {
        .none => {},
        .shell => {
            t.connect = true;
            t.database = databaseOf(args, p);
        },
        .dump => {
            t.connect = true;
            if (dumpDatabase(args, p, rest)) |d| t.after = try withLast(ctx.arena, rest, d);
        },
        .all => {
            t.connect = true;
            if (db) |d| t.after = try withLast(ctx.arena, rest, d);
        },
        .import => {
            t.connect = true;
            if (db) |d| t.before = &.{d};
        },
    };
    return runToolOn(ctx, args, p, t);
}

/// A host-side admin connection to the .mariadb's server, as its superuser.
fn admin(ctx: Ctx, p: Instance, r: client.Running) !*mywire.Conn {
    return mywire.Conn.connect(ctx.gpa, ctx.io, .{
        .host = net.clientHost(r.info.listen, r.info.socket),
        .port = r.info.port,
        .user = p.config.user,
        .password = p.config.password,
        .database = "mysql",
    }) catch |err| {
        ctx.warn("connecting to {s}: {s}", .{ p.path, if (mywire.lastConnectError().len > 0) mywire.lastConnectError() else @errorName(err) });
        return error.Reported;
    };
}

/// The server for a command that needs one: started if need be.
fn ensureServer(ctx: Ctx, p: Instance) !client.Running {
    _ = roots.forInstance(ctx, p) catch |err| switch (err) {
        error.NoRoot => return error.Reported,
        else => return err,
    };
    return client.ensure(ctx, p, .{ .idle_timeout = idleTimeout(ctx) }) catch |err| switch (err) {
        error.ServerFailed => error.Reported,
        else => {
            ctx.warn("starting the server for {s}: {t}", .{ p.path, err });
            return error.Reported;
        },
    };
}

/// Shell-quotes a value for `env`'s exports: for sh, or on Windows for
/// PowerShell, where a quote inside single quotes is doubled.
fn shellQuote(arena: std.mem.Allocator, s: []const u8) ![]const u8 {
    const quote = if (builtin.os.tag == .windows) "''" else "'\\''";
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '\'');
    for (s) |ch| {
        if (ch == '\'') try out.appendSlice(arena, quote) else try out.append(arena, ch);
    }
    try out.append(arena, '\'');
    return out.items;
}

pub fn envCmd(ctx: Ctx, args: cli.Args) !u8 {
    const path = args.instance() orelse return usageError(ctx, "env needs a .mariadb path", .{});
    const p = openOrCreate(ctx, args, path) orelse return 1;
    const conn = connFor(args, p, try client.find(ctx, p));
    var buf: [1024]u8 = undefined;
    var out = ctx.stdout(&buf);
    const w = &out.interface;
    // PowerShell's syntax on Windows: minimariadb env app.mariadb | Invoke-Expression.
    const fmt = if (builtin.os.tag == .windows) "$env:{s} = {s}\n" else "export {s}={s}\n";
    try w.print(fmt, .{ "DATABASE_URL", try shellQuote(ctx.arena, try conn.url(ctx.arena)) });
    for (try conn.env(ctx.arena)) |v| try w.print(fmt, .{ v.name, try shellQuote(ctx.arena, v.value) });
    try w.flush();
    return 0;
}

pub fn run(ctx: Ctx, args: cli.Args) !u8 {
    const path = args.instance() orelse return usageError(ctx, "run needs a .mariadb path", .{});
    const argv = if (args.rest.len > 0) args.rest else if (args.positional.len > 1) args.positional[1..] else return usageError(ctx, "run needs a command: minimariadb run {s} -- CMD [args]", .{path});
    const p = openOrCreate(ctx, args, path) orelse return 1;
    const r = ensureServer(ctx, p) catch |err| switch (err) {
        error.Reported => return 1,
        else => return err,
    };
    // Hold the server open while the command runs, whether or not it has
    // connected yet.
    const hold = control.hold(ctx.io, r.info.control) catch null;
    defer if (hold) |h| h.close(ctx.io);

    const conn = connFor(args, p, r);
    var env_map = try ctx.env.clone(ctx.arena);
    try env_map.put("DATABASE_URL", try conn.url(ctx.arena));
    for (try conn.env(ctx.arena)) |v| try env_map.put(v.name, v.value);
    var child = std.process.spawn(ctx.io, .{ .argv = argv, .environ_map = &env_map }) catch |err|
        return ctx.fail("{s}: {t}", .{ argv[0], err });
    const term = try child.wait(ctx.io);
    return switch (term) {
        .exited => |code| code,
        .signal => |sig| 128 +| @as(u8, @truncate(@intFromEnum(sig))),
        else => 1,
    };
}

pub fn dump(ctx: Ctx, args: cli.Args) !u8 {
    const path = args.instance() orelse return usageError(ctx, "dump needs a .mariadb path", .{});
    const p = openInstance(ctx, path) orelse return 1;
    // A flag before `--` is minimariadb's, so it wouldn't reach mariadb-dump,
    // and a dropped -A or --no-data would go unnoticed in the dump.
    for (args.flags) |f| {
        if (std.mem.eql(u8, f.name, "d") or std.mem.eql(u8, f.name, "db")) continue;
        return usageError(ctx, "dump takes -d DB; mariadb-dump's own arguments go after --: minimariadb dump {s} -- --no-data", .{path});
    }
    // The database mariadb-dump gets by position, after the arguments.
    var after: std.ArrayList([]const u8) = .empty;
    try after.appendSlice(ctx.arena, args.positional[1..]);
    try after.appendSlice(ctx.arena, args.rest);
    if (dumpDatabase(args, p, after.items)) |d| try after.append(ctx.arena, d);
    return runToolOn(ctx, args, p, .{
        .name = "mariadb-dump",
        .connect = true,
        // One snapshot, as pg_dump takes one, without locking reads; a
        // later --lock-all-tables has it the other way.
        .before = &.{"--single-transaction"},
        .after = after.items,
    });
}

/// Whether `argv` has `-x`, alone.
fn hasShort(argv: []const []const u8, c: u8) bool {
    const flag = [2]u8{ '-', c };
    for (argv) |a| if (std.mem.eql(u8, a, &flag)) return true;
    return false;
}

pub fn restore(ctx: Ctx, args: cli.Args) !u8 {
    const path = args.instance() orelse return usageError(ctx, "restore needs a .mariadb path", .{});
    const p = openOrCreate(ctx, args, path) orelse return 1;
    const file: ?[]const u8 = if (args.positional.len > 1) try dbdir_mod.absolute(ctx.arena, ctx.io, args.positional[1]) else null;
    var fd: host.Handle = host.stdinHandle();
    if (file) |f| {
        const h = std.Io.Dir.cwd().openFile(ctx.io, f, .{}) catch |err| return ctx.fail("{s}: {t}", .{ f, err });
        fd = h.handle;
    }
    var in_buf: [64 << 10]u8 = undefined;
    var in: host.Stdin = undefined;
    in.initFd(fd, &in_buf);
    // A dump is SQL, whatever made it. It goes through the mariadb client's
    // stdin, which stops at the first statement the server refuses.
    return runToolOn(ctx, args, p, .{ .name = "mariadb", .connect = true, .database = databaseOf(args, p), .in = &in });
}

/// The databases that aren't MariaDB's own, with their sizes.
const user_databases =
    "select s.schema_name, coalesce(sum(t.data_length + t.index_length), 0)" ++
    " from information_schema.schemata s" ++
    " left join information_schema.tables t on t.table_schema = s.schema_name" ++
    " where s.schema_name not in ('mysql', 'information_schema', 'performance_schema', 'sys')" ++
    " group by s.schema_name order by s.schema_name";

pub fn dbs(ctx: Ctx, args: cli.Args) !u8 {
    const path = args.instance() orelse return usageError(ctx, "dbs needs a .mariadb path", .{});
    const p = openInstance(ctx, path) orelse return 1;
    const r = ensureServer(ctx, p) catch |err| switch (err) {
        error.Reported => return 1,
        else => return err,
    };
    const c = admin(ctx, p, r) catch return 1;
    defer c.close();
    const rows = c.query(ctx.arena, user_databases) catch return ctx.fail("{s}", .{c.err_msg});
    var buf: [1024]u8 = undefined;
    var out = ctx.stdout(&buf);
    for (rows) |row| {
        const name = row[0] orelse "";
        const bytes = std.fmt.parseInt(u64, row[1] orelse "0", 10) catch std.math.maxInt(u64);
        try out.interface.print("{s} {s:<24} {s}\n", .{ if (std.mem.eql(u8, name, p.config.database)) "*" else " ", name, try prettySize(ctx.arena, bytes) });
    }
    try out.interface.flush();
    return 0;
}

/// A size in bytes as people read it: `12 KiB`, `1.9 MiB`.
fn prettySize(arena: std.mem.Allocator, bytes: u64) ![]const u8 {
    const kib: u64 = 1 << 10;
    const mib: u64 = 1 << 20;
    const gib: u64 = 1 << 30;
    if (bytes < kib) return std.fmt.allocPrint(arena, "{d} bytes", .{bytes});
    if (bytes < mib) return scaled(arena, bytes, kib, "KiB");
    if (bytes < gib) return scaled(arena, bytes, mib, "MiB");
    return scaled(arena, bytes, gib, "GiB");
}

fn scaled(arena: std.mem.Allocator, bytes: u64, unit: u64, name: []const u8) ![]const u8 {
    const whole = bytes / unit;
    if (whole >= 10 or bytes % unit == 0) return std.fmt.allocPrint(arena, "{d} {s}", .{ whole, name });
    return std.fmt.allocPrint(arena, "{d}.{d} {s}", .{ whole, (bytes % unit) * 10 / unit, name });
}

fn nameArg(ctx: Ctx, args: cli.Args, what: []const u8) ?[]const u8 {
    if (args.positional.len < 2) {
        _ = usageError(ctx, "{s} needs a database name: minimariadb {s} <mariadb> NAME", .{ what, what });
        return null;
    }
    return args.positional[1];
}

pub fn create(ctx: Ctx, args: cli.Args) !u8 {
    const path = args.instance() orelse return usageError(ctx, "create needs a .mariadb path", .{});
    const name = nameArg(ctx, args, "create") orelse return 2;
    const p = openInstance(ctx, path) orelse return 1;
    // MariaDB would take more, quoted, but the rest breaks shells, dumps
    // and URLs.
    if (!dbdir_mod.validDatabaseName(name))
        return ctx.fail("{s} isn't a name minimariadb passes on: letters, digits, `_`, `-` and `$`, at most 64, not starting with `-`", .{name});
    const r = ensureServer(ctx, p) catch |err| switch (err) {
        error.Reported => return 1,
        else => return err,
    };
    const c = admin(ctx, p, r) catch return 1;
    defer c.close();
    _ = c.query(ctx.arena, try std.fmt.allocPrint(ctx.arena, "create database {s}", .{try sql.ident(ctx.arena, name)})) catch
        return ctx.fail("{s}", .{c.err_msg});
    return 0;
}

pub fn drop(ctx: Ctx, args: cli.Args) !u8 {
    const path = args.instance() orelse return usageError(ctx, "drop needs a .mariadb path", .{});
    const name = nameArg(ctx, args, "drop") orelse return 2;
    const p = openInstance(ctx, path) orelse return 1;
    // The server lets root drop them, and then can't start again.
    if (dbdir_mod.isSystemDatabase(name))
        return ctx.fail("{s} is one of MariaDB's own schemas, which the server needs to run", .{name});
    if (!dbdir_mod.validDatabaseName(name))
        return ctx.fail("{s} isn't a name minimariadb passes on: letters, digits, `_`, `-` and `$`, at most 64, not starting with `-`", .{name});
    if (std.mem.eql(u8, name, p.config.database))
        return ctx.fail("{s} is the default database; make another the default first (minimariadb default {s} NAME)", .{ name, path });
    const r = ensureServer(ctx, p) catch |err| switch (err) {
        error.Reported => return 1,
        else => return err,
    };
    const c = admin(ctx, p, r) catch return 1;
    defer c.close();
    _ = c.query(ctx.arena, try std.fmt.allocPrint(ctx.arena, "drop database {s}", .{try sql.ident(ctx.arena, name)})) catch
        return ctx.fail("{s}", .{c.err_msg});
    return 0;
}

pub fn default(ctx: Ctx, args: cli.Args) !u8 {
    const path = args.instance() orelse return usageError(ctx, "default needs a .mariadb path", .{});
    var p = openInstance(ctx, path) orelse return 1;
    if (args.positional.len < 2) {
        var buf: [256]u8 = undefined;
        var out = ctx.stdout(&buf);
        try out.interface.print("{s}\n", .{p.config.database});
        try out.interface.flush();
        return 0;
    }
    const name = args.positional[1];
    if (!dbdir_mod.validDatabaseName(name))
        return ctx.fail("{s} isn't a name minimariadb passes on: letters, digits, `_`, `-` and `$`, at most 64, not starting with `-`", .{name});
    const r = ensureServer(ctx, p) catch |err| switch (err) {
        error.Reported => return 1,
        else => return err,
    };
    const c = admin(ctx, p, r) catch return 1;
    defer c.close();
    const n = (c.scalar(ctx.arena, try std.fmt.allocPrint(ctx.arena, "select count(*) from information_schema.schemata where schema_name = {s}", .{try sql.literal(ctx.arena, name)})) catch
        return ctx.fail("{s}", .{c.err_msg})) orelse "0";
    if (std.mem.eql(u8, n, "0")) return ctx.fail("{s} has no database {s} (minimariadb create {s} {s})", .{ path, name, path, name });
    p.config.database = name;
    try p.save(ctx.arena, ctx.io);
    return 0;
}

pub fn passwd(ctx: Ctx, args: cli.Args) !u8 {
    const path = args.instance() orelse return usageError(ctx, "passwd needs a .mariadb path", .{});
    var p = openInstance(ctx, path) orelse return 1;
    const r = ensureServer(ctx, p) catch |err| switch (err) {
        error.Reported => return 1,
        else => return err,
    };
    const c = admin(ctx, p, r) catch return 1;
    defer c.close();
    const pw = ctx.getenv("MARIADB_ROOT_PASSWORD") orelse try dbdir_mod.generatePassword(ctx.arena, ctx.io);
    const user = try sql.literal(ctx.arena, p.config.user);
    // The superuser is an account per host: the loopback ones and the one
    // for everywhere else. Each gets the new password, in its own
    // statement, since one for an account that's gone would fail the rest.
    const rows = c.query(ctx.arena, try std.fmt.allocPrint(ctx.arena, "select host from mysql.user where user = {s}", .{user})) catch
        return ctx.fail("{s}", .{c.err_msg});
    for (rows) |row| {
        const h = try sql.literal(ctx.arena, row[0] orelse continue);
        _ = c.query(ctx.arena, try std.fmt.allocPrint(ctx.arena, "alter user {s}@{s} identified by {s}", .{ user, h, try sql.literal(ctx.arena, pw) })) catch
            return ctx.fail("{s}", .{c.err_msg});
    }
    _ = c.query(ctx.arena, "flush privileges") catch {};
    p.config.password = pw;
    p.save(ctx.arena, ctx.io) catch |err| {
        // The accounts have the new password now; say it, so it isn't lost.
        ctx.warn("the password changed, but saving minimariadb.toml failed ({t}); the new password is {s}", .{ err, pw });
        return 1;
    };
    // The server's monitor is logged in with the old one; it reads the new
    // one when it reconnects. Existing sessions keep working.
    ctx.warn("password rotated; apps need the new URL (minimariadb url {s})", .{path});
    return 0;
}

pub fn versions(ctx: Ctx, args: cli.Args) !u8 {
    _ = args;
    const meta = try roots.embeddedMeta(ctx.arena);
    var buf: [1024]u8 = undefined;
    var out = ctx.stdout(&buf);
    const w = &out.interface;
    if (native) {
        try w.print("installed {s:<8} {s}\n", .{ meta.version, meta.digest });
        try w.flush();
        return 0;
    }
    try w.print("embedded  {s:<8} {s}\n", .{ meta.version, meta.digest });
    for (try roots.list(ctx)) |r| {
        if (std.mem.eql(u8, r.meta.digest, meta.digest)) continue;
        try w.print("cached    {s:<8} {s}\n", .{ r.meta.version, r.meta.digest });
    }
    try w.print("Other series download on demand, or with minimariadb fetch MAJOR ({s}).\n", .{if (ctx.getenv("MINIMARIADB_OFFLINE") != null) "off: MINIMARIADB_OFFLINE is set" else apk.Source.fromEnv(ctx).display()});
    try w.flush();
    return 0;
}

pub fn fetch(ctx: Ctx, args: cli.Args) !u8 {
    const m = args.instance() orelse return usageError(ctx, "fetch needs a MariaDB series, such as 11.8", .{});
    if (!roots.validMajor(m)) return usageError(ctx, "fetch needs a MariaDB series, such as 11.8", .{});
    if (ctx.getenv("MINIMARIADB_OFFLINE") != null) return ctx.fail("MINIMARIADB_OFFLINE is set", .{});
    if (native) return ctx.fail("this minimariadb runs the MariaDB {s} it's installed with, and can't download others", .{(try roots.embeddedMeta(ctx.arena)).major});
    const r = apk.pull(ctx, m) catch |err| return ctx.fail("downloading MariaDB {s}: {s}", .{ m, apk.describe(err) });
    var buf: [256]u8 = undefined;
    var out = ctx.stdout(&buf);
    try out.interface.print("MariaDB {s} ({s})\n", .{ r.meta.version, r.meta.digest });
    try out.interface.flush();
    return 0;
}

pub fn prune(ctx: Ctx, args: cli.Args) !u8 {
    _ = args;
    if (native) return 0;
    const meta = try roots.embeddedMeta(ctx.arena);
    const keep = try roots.dirName(ctx.arena, meta.digest);
    var d = std.Io.Dir.cwd().openDir(ctx.io, ctx.dirs.roots, .{ .iterate = true }) catch return 0;
    defer d.close(ctx.io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = d.iterate();
    while (try it.next(ctx.io)) |e| {
        const base = if (std.mem.endsWith(u8, e.name, ".json")) e.name[0 .. e.name.len - 5] else e.name;
        if (std.mem.eql(u8, base, keep)) continue;
        try names.append(ctx.arena, try ctx.arena.dupe(u8, e.name));
    }
    for (names.items) |n| {
        d.deleteTree(ctx.io, n) catch |err| ctx.warn("removing {s}: {t}", .{ n, err });
        if (!std.mem.endsWith(u8, n, ".json")) ctx.warn("removed {s}", .{n});
    }
    return 0;
}

test "escape" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectEqualStrings("root%3Ap%40ss~.-_w", try escape(a, "root:p@ss~.-_w"));
    try std.testing.expectEqualStrings("a@b:%", try unescape(a, "a%40b%3A%25"));
    try std.testing.expectEqualStrings("100%", try unescape(a, "100%"));
    try std.testing.expectEqualStrings("", try unescape(a, ""));
}

test "URLs" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const c = try parseUrl(a, "mysql://root:s%40cr%3Aet@127.0.0.1:3307/app%2Fdb?ssl=1#x");
    try std.testing.expectEqualStrings("root", c.user);
    try std.testing.expectEqualStrings("s@cr:et", c.password);
    try std.testing.expectEqualStrings("127.0.0.1", c.host);
    try std.testing.expectEqual(@as(u16, 3307), c.port);
    try std.testing.expectEqualStrings("app/db", c.database);
    try std.testing.expect(!c.isSocket());

    const plain = try parseUrl(a, "mariadb://u@db.example/x");
    try std.testing.expectEqualStrings("u", plain.user);
    try std.testing.expectEqualStrings("", plain.password);
    try std.testing.expectEqualStrings("db.example", plain.host);
    try std.testing.expectEqual(default_port, plain.port);
    try std.testing.expectEqualStrings("x", plain.database);

    const v6 = try parseUrl(a, "mysql://u:p@[::1]/");
    try std.testing.expectEqualStrings("::1", v6.host);
    try std.testing.expectEqualStrings("", v6.database);
    try std.testing.expectEqual(default_port, v6.port);

    const none = try parseUrl(a, "mysql://u:p@/db");
    try std.testing.expectEqualStrings("127.0.0.1", none.host);
    try std.testing.expectEqualStrings("db", none.database);

    try std.testing.expectError(error.BadUrl, parseUrl(a, "mysql://:pw@host/db"));
    try std.testing.expectError(error.BadUrl, parseUrl(a, "mysql://u:p@[::1/db"));
    try std.testing.expectError(error.BadUrl, parseUrl(a, "mysql://u:p@host:notaport/db"));
    try std.testing.expectError(error.BadUrl, parseUrl(a, "app.mariadb"));
    try std.testing.expect(isUrl("mysql://u@h"));
    try std.testing.expect(isUrl("mariadb://u@h"));
    try std.testing.expect(!isUrl("app.mariadb"));
}

test "connection as URL, environment and command line" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const c: Conn = .{ .host = "::1", .port = 3307, .user = "root", .password = "p@ss'word", .database = "app/db" };
    try std.testing.expectEqualStrings("mysql://root:p%40ss%27word@[::1]:3307/app%2Fdb", try c.url(a));
    const vars = try c.env(a);
    try std.testing.expectEqual(@as(usize, 5), vars.len);
    try std.testing.expectEqualStrings("MYSQL_HOST", vars[0].name);
    try std.testing.expectEqualStrings("::1", vars[0].value);
    try std.testing.expectEqualStrings("3307", vars[1].value);
    try std.testing.expectEqualStrings("MYSQL_PWD", vars[3].name);
    try std.testing.expectEqualStrings("p@ss'word", vars[3].value);
    try std.testing.expectEqualStrings("app/db", vars[4].value);
    const args = try c.clientArgs(a, true);
    const joined = try std.mem.join(a, " ", args);
    try std.testing.expectEqualStrings("--ssl-verify-server-cert -h ::1 -P 3307 -u root --database=app/db", joined);
    try std.testing.expectEqualStrings("--ssl-verify-server-cert -h ::1 -P 3307 -u root", try std.mem.join(a, " ", try c.clientArgs(a, false)));

    const local: Conn = .{ .host = "/run/app.mariadb/mariadb.sock", .port = 3306, .user = "root", .password = "", .database = "" };
    try std.testing.expect(local.isSocket());
    try std.testing.expectEqualStrings("mysql://root:@localhost/?unix_socket=%2Frun%2Fapp.mariadb%2Fmariadb.sock", try local.url(a));
    const local_vars = try local.env(a);
    try std.testing.expectEqual(@as(usize, 3), local_vars.len);
    try std.testing.expectEqualStrings("MYSQL_UNIX_PORT", local_vars[0].name);
    try std.testing.expectEqualStrings("--skip-ssl --socket=/run/app.mariadb/mariadb.sock -u root", try std.mem.join(a, " ", try local.clientArgs(a, true)));
}

test "tool arguments" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    try std.testing.expectEqualStrings("select 1;\ncreate table t (id int);\n", try statements(a, &.{ "select 1;", " create table t (id int);\n" }));
    try std.testing.expectEqualStrings("", try statements(a, &.{}));
    try std.testing.expectEqual(DbArg.shell, clientDb("mariadb").?);
    try std.testing.expectEqual(DbArg.dump, clientDb("/usr/bin/mariadb-dump").?);
    try std.testing.expectEqual(DbArg.dump, clientDb("mariadb-check").?);
    try std.testing.expectEqual(DbArg.all, clientDb("mariadb-show").?);
    try std.testing.expectEqual(DbArg.none, clientDb("mysqladmin").?);
    try std.testing.expectEqual(DbArg.import, clientDb("mysqlimport").?);
    try std.testing.expect(clientDb("sh") == null);
    try std.testing.expect(clientDb("mariadbd") == null);
    const rest = [_][]const u8{ "--quick", "--all-databases" };
    try std.testing.expect(hasLong(&rest, "all-databases"));
    try std.testing.expect(!hasLong(&rest, "all"));
    const val = [_][]const u8{"--all-databases=x"};
    try std.testing.expect(hasLong(&val, "all-databases"));
    try std.testing.expect(hasShort(&.{ "-A", "--quick" }, 'A'));
    try std.testing.expect(!hasShort(&.{ "-Ad", "--quick" }, 'A'));
    try std.testing.expectEqualStrings("0 bytes", try prettySize(a, 0));
    try std.testing.expectEqualStrings("1023 bytes", try prettySize(a, 1023));
    try std.testing.expectEqualStrings("1 KiB", try prettySize(a, 1 << 10));
    try std.testing.expectEqualStrings("1.9 MiB", try prettySize(a, (2 << 20) - (64 << 10)));
    try std.testing.expectEqualStrings("12 MiB", try prettySize(a, 12 << 20));
    try std.testing.expectEqualStrings("1.5 GiB", try prettySize(a, 3 << 29));
}

test "mariadb-dump's database by position" {
    const app: Instance = .{ .path = "app.mariadb", .config = .{ .database = "app" } };
    const none = cli.Args{ .command = .dump };
    const other = cli.Args{ .command = .dump, .flags = &.{.{ .name = "d", .value = "other" }} };

    // Nothing named: the .mariadb's database, or -d's.
    try std.testing.expectEqualStrings("app", dumpDatabase(none, app, &.{}).?);
    try std.testing.expectEqualStrings("app", dumpDatabase(none, app, &.{"--no-data"}).?);
    try std.testing.expectEqualStrings("other", dumpDatabase(other, app, &.{"--no-data"}).?);
    // A database by position, tables with one, or several with -B.
    try std.testing.expect(dumpDatabase(none, app, &.{"users"}) == null);
    try std.testing.expect(dumpDatabase(none, app, &.{ "-w", "id > 5", "users", "t" }) == null);
    try std.testing.expect(dumpDatabase(none, app, &.{ "--databases", "a", "b" }) == null);
    // Every database.
    try std.testing.expect(dumpDatabase(none, app, &.{"--all-databases"}) == null);
    try std.testing.expect(dumpDatabase(none, app, &.{"-A"}) == null);
    try std.testing.expect(dumpDatabase(other, app, &.{"--system=all"}) == null);
    // `--` alone still gets the database, after it.
    try std.testing.expectEqualStrings("app", dumpDatabase(none, app, &.{"--"}).?);
    // With no default database, nothing is passed.
    try std.testing.expect(dumpDatabase(none, .{ .path = "", .config = .{} }, &.{}) == null);

    // A value after its option isn't by position; with `=` nothing follows.
    try std.testing.expectEqualStrings("app", dumpDatabase(none, app, &.{ "--where", "id > 5" }).?);
    try std.testing.expectEqualStrings("app", dumpDatabase(none, app, &.{ "--where=id > 5", "-rfile", "--tab=/tmp" }).?);
    try std.testing.expectEqualStrings("app", dumpDatabase(none, app, &.{ "--no-data", "--compact" }).?);
}

test "what names something by position in mariadb-dump's arguments" {
    try std.testing.expect(!hasPositional(&.{}));
    try std.testing.expect(!hasPositional(&.{ "--no-data", "-A", "-v", "--compact", "--system=all" }));
    try std.testing.expect(!hasPositional(&.{ "-w", "a > 1", "--where", "b < 2", "--tab", "/tmp" }));
    try std.testing.expect(!hasPositional(&.{ "-p", "secret", "--password", "x", "-u", "root" }));
    try std.testing.expect(hasPositional(&.{"app"}));
    try std.testing.expect(hasPositional(&.{ "--no-data", "app" }));
    try std.testing.expect(hasPositional(&.{ "--databases", "a", "b" }));
    try std.testing.expect(hasPositional(&.{ "--", "--weird-name" }));
    try std.testing.expect(!hasPositional(&.{"--"}));
    // A flag taken for one with a value would hide a database, so only
    // options that take one are listed: each consumes what follows it.
    for (dump_value_long) |o| {
        var buf: [64]u8 = undefined;
        try std.testing.expect(!hasPositional(&.{ try std.fmt.bufPrint(&buf, "--{s}", .{o}), "x" }));
    }
    for (dump_value_short) |c| try std.testing.expect(!hasPositional(&.{ &.{ '-', c }, "x" }));
}
