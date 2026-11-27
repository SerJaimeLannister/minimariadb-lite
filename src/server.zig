//! The server process: the one process that runs MariaDB for a .mariadb.
//!
//! It holds the .mariadb's lock for its whole life, runs MariaDB in an h9
//! machine, and serves the control socket. The first start initializes the
//! data directory, with mariadb-install-db in a machine of its own. MariaDB
//! binds the host port itself. A monitor thread waits for MariaDB to accept
//! a login, then counts client connections through its status counters,
//! and, with an idle timeout, stops the server once none are left for that
//! long.

const std = @import("std");
const h9 = @import("h9");
const native = @import("build_options").native;
const Ctx = @import("ctx.zig").Ctx;
const dbdir_mod = @import("dbdir.zig");
const paths = @import("paths.zig");
const control = @import("control.zig");
const host = @import("host.zig");
const logwin = @import("logwin.zig");
const mywire = @import("mywire.zig");
const roots = @import("roots.zig");
const sql = @import("sql.zig");
const vm = @import("vm.zig");
const net = @import("net.zig");
const sys = @import("sys.zig");

const Instance = dbdir_mod.Instance;

pub const Options = struct {
    /// A port to use instead of the stored one; no fallback if it's taken.
    port: ?u16 = null,
    /// MariaDB's bind-address, `*` for every address, or `none` for its
    /// unix socket alone (the Linux build).
    listen: []const u8 = "127.0.0.1",
    /// Where the full log goes, instead of the default log file.
    log_file: ?[]const u8 = null,
    /// More arguments for mariadbd, such as `--innodb-buffer-pool-size=64M`.
    mariadb_args: []const []const u8 = &.{},
    /// Echo the log to stdout (serve in the foreground).
    foreground: bool = true,
    /// Seconds without clients before stopping; 0 never stops.
    idle_timeout: i64 = 0,
};

const State = enum(u8) { starting, ready, stopping };

/// The name of MariaDB's socket in the Linux build's runtime directory,
/// where minimariadb and the tools it runs reach it.
const socket_name = "mariadb.sock";

/// Where MariaDB keeps its socket in a machine of its own, where nothing
/// else can reach it: clients go over loopback instead.
const guest_socket = "/tmp/mysql.sock";

/// The statements mariadb-install-db runs after making the system tables,
/// written to the .mariadb for a first start: the superuser's password and
/// the default database.
const init_name = ".init.sql";

const Server = struct {
    ctx: Ctx,
    dbdir: Instance,
    opts: Options,
    port: u16,
    /// MariaDB's unix socket, as a path, in the Linux build.
    socket: []const u8 = "",
    root: roots.Root,
    log: *logwin.Log,
    sig: *host.Signals,
    started: i64,
    state: std.atomic.Value(State) = .init(.starting),
    clients: std.atomic.Value(i32) = .init(-1),
    /// Control connections holding the server open (minimariadb run).
    holds: std.atomic.Value(i32) = .init(0),
    /// Set when the machine has exited.
    done: std.atomic.Value(bool) = .init(false),
    /// Set by the monitor once MariaDB has accepted a login.
    was_ready: std.atomic.Value(bool) = .init(false),
    backend: []const u8 = "",

    /// Records the MariaDB version that last opened the .mariadb, and the
    /// root and arch for a .mariadb that has none yet.
    fn recordOpened(s: *Server) void {
        recordOpenedImpl(s) catch |err| s.log.note("updating minimariadb.toml: {t}", .{err});
    }

    fn connectHost(s: *Server) []const u8 {
        return net.clientHost(s.opts.listen, s.socket);
    }

    /// Where this server's mariadbd keeps its socket.
    fn serverSocket(s: *Server, arena: std.mem.Allocator) ![]const u8 {
        return if (native) s.socket else try arena.dupe(u8, guest_socket);
    }

    fn status(s: *Server, arena: std.mem.Allocator) control.Status {
        return .{
            .state = @tagName(s.state.load(.acquire)),
            .pid = sys.pid(),
            .port = s.port,
            .listen = s.opts.listen,
            .socket = s.socket,
            .clients = s.clients.load(.acquire),
            .mariadb_version = s.root.meta.version,
            .backend = s.backend,
            .started = s.started,
            .idle_timeout = s.opts.idle_timeout,
            .version = s.ctx.version,
            .instance = arena.dupe(u8, s.dbdir.path) catch s.dbdir.path,
        };
    }
};

pub fn serve(ctx: Ctx, p: Instance, opts: Options) !u8 {
    const arena = ctx.arena;
    const io = ctx.io;

    const lock = (try dbdir_mod.tryLock(arena, io, p)) orelse {
        return ctx.fail("a server is already running for {s} (minimariadb status {s})", .{ p.path, p.path });
    };
    defer lock.close(io);

    const root = roots.forInstance(ctx, p) catch |err| switch (err) {
        error.NoRoot => return 1,
        else => return err,
    };

    // Runtime directory and log file.
    const key = try paths.key(arena, p.path);
    const runtime = try ctx.dirs.runtimeFor(arena, key);
    try paths.makePrivateDir(io, arena, runtime);
    const log_path = opts.log_file orelse blk: {
        try paths.makePrivateDir(io, arena, ctx.dirs.logs);
        break :blk try ctx.dirs.logFor(arena, key);
    };
    // In the arena: the control and monitor threads use it until the process exits.
    const log = try logwin.Log.init(arena, io, logwin.default_size);
    log.file = std.Io.Dir.cwd().createFile(io, log_path, .{ .truncate = true }) catch |err|
        return ctx.fail("log file {s}: {t}", .{ log_path, err });
    if (opts.foreground) log.echo = std.Io.File.stdout();

    // The address is checked before the port: the port probe can't parse a
    // bad one either, and would only report the port as taken.
    const socket_only = net.socketOnly(opts.listen);
    if (checkListen(ctx, opts.listen)) |code| return code;
    var bind: []const u8 = "";
    if (!socket_only) bind = bindAddress(opts.listen).?;

    // The port: the one asked for, else the stored one if it's free, else
    // any free one, so saved URLs usually keep working. With no TCP
    // listener, it only names the socket.
    const port = if (opts.port) |pp| pp else if (socket_only) (if (p.config.port != 0) p.config.port else 3306) else blk: {
        if (p.config.port != 0 and net.portFree(opts.listen, p.config.port)) break :blk p.config.port;
        const free = net.freePort() catch return ctx.fail("no free port", .{});
        if (p.config.port != 0) log.note("port {d} is taken; using {d} instead", .{ p.config.port, free });
        break :blk free;
    };
    if (opts.port != null and !socket_only and !net.portFree(opts.listen, port))
        return ctx.fail("port {d} is in use", .{port});

    if (!std.mem.eql(u8, p.config.mariadb_arch, roots.host_arch) and p.config.mariadb_arch.len > 0)
        log.note("warning: {s} was created on {s} and this host is {s}; MariaDB doesn't promise its data files carry across", .{ p.name(), p.config.mariadb_arch, roots.host_arch });

    var sig: host.Signals = undefined;
    try sig.init(io, .server, &log.interface);
    defer sig.deinit();

    // The supervisor's stdin: a pipe the stop hook writes "stop" to.
    var stop_pipe = try host.Pipe.init();
    defer stop_pipe.close();
    var in_buf: [256]u8 = undefined;
    var stop_in: host.Stdin = undefined;
    stop_in.initFd(stop_pipe.r, &in_buf);
    sig.stop_hook = .{ .ctx = &stop_pipe, .func = writeStop };

    var s: Server = .{
        .ctx = ctx,
        .dbdir = p,
        .opts = opts,
        .port = port,
        .root = root,
        .log = log,
        .sig = &sig,
        .started = std.Io.Clock.real.now(io).toSeconds(),
        .backend = @tagName(vm.backend()),
    };
    // In the Linux build, MariaDB puts its socket in the runtime directory,
    // where minimariadb and the tools it runs reach it.
    if (native) {
        s.socket = try std.fs.path.join(arena, &.{ runtime, socket_name });
        s.backend = "process";
    }

    // The control socket, then run.json, which points at it.
    const sock_path = try control.socketPath(arena, runtime);
    std.Io.Dir.cwd().deleteFile(io, sock_path) catch {};
    const ua = std.Io.net.UnixAddress.init(sock_path) catch return ctx.fail("control socket path too long: {s}", .{sock_path});
    var listener = ua.listen(io, .{}) catch |err| return ctx.fail("control socket {s}: {t}", .{ sock_path, err });
    defer {
        listener.deinit(io);
        std.Io.Dir.cwd().deleteFile(io, sock_path) catch {};
    }
    try control.writeRunInfo(arena, io, runtime, .{
        .pid = sys.pid(),
        .port = port,
        .listen = opts.listen,
        .socket = s.socket,
        .control = sock_path,
        .protocol = control.protocol,
        .version = ctx.version,
        .instance = p.path,
    });
    const run_json = try control.runJsonPath(arena, runtime);
    defer std.Io.Dir.cwd().deleteFile(io, run_json) catch {};

    const accept_thread = try std.Thread.spawn(.{}, acceptLoop, .{ &s, &listener });
    // Before the listener closes: closing it under a pending accept cancels
    // the accept, which std on Windows takes as unreachable (a panic). A
    // connection of our own wakes it to see `done`.
    defer {
        s.done.store(true, .release);
        if (ua.connect(io)) |c| c.close(io) else |_| {}
        accept_thread.join();
    }
    // Large temporary tables should spill to host disk instead of the
    // guest's bounded root overlay. The instance lock protects this path.
    const tmp = try p.sub(arena, "tmp");
    try std.Io.Dir.cwd().createDirPath(io, tmp);
    defer std.Io.Dir.cwd().deleteDir(io, tmp) catch {};

    // A first start makes the data directory in a machine of its own; then
    // MariaDB starts on it as on any other.
    if (!p.initialized(arena, io)) {
        log.note("initializing a MariaDB {s} data directory in {s}", .{ root.meta.version, p.path });
        const code = try seed(ctx, p, root, log, &sig);
        if (code != 0) {
            log.note("initializing {s} failed (exit {d}); see {s}", .{ p.path, code, log_path });
            return code;
        }
    } else {
        const data_major = p.dataMajor(arena, io) catch "";
        if (data_major.len > 0 and !std.mem.eql(u8, data_major, root.meta.major))
            return ctx.fail("{s} holds MariaDB {s} data but its root is MariaDB {s}", .{ p.path, data_major, root.meta.major });
    }

    // The machine's environment and mariadbd's command line. The root's
    // own my.cnf has the server skip networking, hence --no-defaults.
    const env = try vm.environment(arena, root.meta, try machineEnv(ctx));
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{
        "/bin/sh",
        "-c",
        supervisor,
        "minimariadb-server",
        "mariadbd",
        "--no-defaults",
        "--user=root",
        try std.fmt.allocPrint(arena, "--datadir={s}", .{try vm.guestDataDir(arena, p.path)}),
        try std.fmt.allocPrint(arena, "--tmpdir={s}/tmp", .{try vm.guestInstance(arena, p.path)}),
        try std.fmt.allocPrint(arena, "--socket={s}", .{try s.serverSocket(arena)}),
        try std.fmt.allocPrint(arena, "--port={d}", .{port}),
        "--skip-name-resolve",
        "--innodb-use-native-aio=0",
    });
    if (socket_only)
        // Local sockets don't need TLS, and v86 is slow at generating keys.
        try argv.appendSlice(arena, &.{ "--skip-networking", "--skip-ssl" })
    else
        try argv.append(arena, try std.fmt.allocPrint(arena, "--bind-address={s}", .{bind}));
    try argv.appendSlice(arena, opts.mariadb_args);

    if (socket_only)
        log.note("starting MariaDB {s} for {s} on {s}", .{ root.meta.version, p.path, s.socket })
    else
        log.note("starting MariaDB {s} for {s} on {s}:{d}", .{ root.meta.version, p.path, opts.listen, port });
    const monitor_thread = try std.Thread.spawn(.{}, monitor, .{&s});
    const result = vm.runServer(ctx.gpa, io, arena, .{
        .root = root,
        .instance = p.path,
        .env = env,
        .prog = "/bin/sh",
        .argv = argv.items,
        .log = &log.interface,
        .signals = &sig.machine,
        .in = &stop_in.interface,
        .in_cancel = stop_in.cancelHook(),
    });
    s.done.store(true, .release);
    s.state.store(.stopping, .release);
    monitor_thread.join();
    if (result.stuck) std.process.exit(1);
    const st = result.status orelse {
        log.note("{s}", .{result.err_msg});
        if (!opts.foreground) ctx.warn("{s}", .{result.err_msg});
        return 1;
    };
    const code = vm.exitCode(st);
    const stopping = sig.stopping.load(.acquire);
    if (!s.was_ready.load(.acquire) and !stopping) {
        log.note("MariaDB exited before it was ready (exit {d}); see {s}", .{ code, log_path });
        return if (code == 0) 1 else code;
    }
    if (sig.forced.load(.acquire)) return 1;
    // A clean shutdown ends with exit 0; anything else is worth saying.
    if (code != 0 and !stopping) log.note("MariaDB exited with status {d}", .{code});
    log.note("stopped", .{});
    return if (stopping) 0 else code;
}

/// The exit code for a `--listen` MariaDB can't bind: it takes one IP
/// address, `*` or `none` (nothing, on its socket alone). Null for a good
/// one.
pub fn checkListen(ctx: Ctx, listen: []const u8) ?u8 {
    if (!net.socketOnly(listen) and bindAddress(listen) == null)
        return ctx.fail("--listen takes one IP address, * or none; MariaDB can't bind \"{s}\"", .{listen});
    return null;
}

/// What mariadbd's `--bind-address` takes for a listen setting, or null
/// for one MariaDB can't bind: a list, or a name.
fn bindAddress(listen: []const u8) ?[]const u8 {
    const t = std.mem.trim(u8, listen, " ");
    if (std.mem.eql(u8, t, "*") or std.mem.eql(u8, t, "0.0.0.0") or std.mem.eql(u8, t, "::")) return "*";
    if (std.mem.eql(u8, t, "localhost")) return "127.0.0.1";
    _ = std.Io.net.IpAddress.parse(t, 0) catch return null;
    return t;
}

/// The server machine's first process: it runs mariadbd with its
/// arguments, and on a `stop` line on its stdin sends SIGTERM (a clean
/// shutdown) to mariadbd alone. h9's `interrupt` note would reach every
/// process in the machine, as a terminal's Ctrl-C reaches its whole
/// process group, and a shutdown begun anywhere else isn't orderly.
const supervisor =
    \\exec 3<&0
    \\"$@" </dev/null 3<&- &
    \\db=$!
    \\# A background job's stdin is /dev/null, so read the console as fd 3.
    \\{ while IFS= read -r cmd <&3; do if [ "$cmd" = stop ]; then kill -TERM "$db"; fi; done; } &
    \\wait "$db"
;

/// Asks the supervisor to stop MariaDB. `ctx` is the stop pipe.
fn writeStop(ctx: *anyopaque) void {
    const pipe: *host.Pipe = @ptrCast(@alignCast(ctx));
    pipe.write("stop\n");
}

/// The server machine's environment beyond the image's.
fn machineEnv(ctx: Ctx) ![]const h9.EnvVar {
    var extra: std.ArrayList(h9.EnvVar) = .empty;
    if (ctx.getenv("TZ")) |tz| try extra.append(ctx.arena, .{ .name = "TZ", .value = tz });
    return extra.items;
}

/// The statements mariadb-install-db runs after it has made the system
/// tables: the superuser's password, for every host it can be reached
/// from, and the default database.
pub fn initSql(arena: std.mem.Allocator, p: Instance) ![]const u8 {
    var b: std.Io.Writer.Allocating = .init(arena);
    const w = &b.writer;
    const pw = try sql.literal(arena, p.config.password);
    const user = try sql.literal(arena, p.config.user);
    // The grant tables are in memory by now, and the changes below don't
    // reach the accounts until they're read again.
    try w.writeAll("FLUSH PRIVILEGES;\n");
    // With --auth-root-authentication-method=normal, mariadb-install-db
    // makes root accounts for the loopback addresses, without passwords.
    try w.print("ALTER USER 'root'@'localhost' IDENTIFIED BY {s};\n", .{pw});
    try w.print("ALTER USER 'root'@'127.0.0.1' IDENTIFIED BY {s};\n", .{pw});
    try w.print("ALTER USER 'root'@'::1' IDENTIFIED BY {s};\n", .{pw});
    // It also makes root@<this machine's name>, without a password. The
    // name varies, so the statement is built in the server.
    try w.writeAll("EXECUTE IMMEDIATE CONCAT('DROP USER IF EXISTS ''root''@''', @@hostname, '''');\n");
    // For a server that listens beyond loopback, where connections from
    // other hosts match no loopback account: the superuser from anywhere,
    // as MariaDB's own image makes it.
    try w.print("CREATE USER IF NOT EXISTS {s}@'%' IDENTIFIED BY {s};\n", .{ user, pw });
    try w.print("GRANT ALL PRIVILEGES ON *.* TO {s}@'%' WITH GRANT OPTION;\n", .{user});
    if (p.config.database.len > 0)
        try w.print("CREATE DATABASE IF NOT EXISTS {s};\n", .{try sql.ident(arena, p.config.database)});
    return b.written();
}

/// Initializes `p`'s data directory in a machine of its own, with
/// mariadb-install-db. Returns the exit code.
fn seed(ctx: Ctx, p: Instance, root: roots.Root, log: *logwin.Log, sig: *host.Signals) !u8 {
    const arena = ctx.arena;
    const io = ctx.io;
    const init_sql = try p.sub(arena, init_name);
    try paths.writeAtomic(io, arena, init_sql, try initSql(arena, p), 0o600);
    defer std.Io.Dir.cwd().deleteFile(io, init_sql) catch {};
    const guest_init = try std.fmt.allocPrint(arena, "{s}/{s}", .{ try vm.guestInstance(arena, p.path), init_name });
    const argv: []const []const u8 = &.{
        "/bin/sh",
        "-c",
        "exec \"$@\"",
        "minimariadb-install",
        "mariadb-install-db",
        "--no-defaults",
        "--user=root",
        try std.fmt.allocPrint(arena, "--datadir={s}", .{try vm.guestDataDir(arena, p.path)}),
        "--auth-root-authentication-method=normal",
        try std.fmt.allocPrint(arena, "--extra-file={s}", .{guest_init}),
        "--skip-name-resolve",
        "--innodb-use-native-aio=0",
        "--skip-test-db",
    };
    const result = vm.runServer(ctx.gpa, io, arena, .{
        .root = root,
        .instance = p.path,
        .env = try vm.environment(arena, root.meta, try machineEnv(ctx)),
        .prog = "/bin/sh",
        .argv = argv,
        .log = &log.interface,
        .signals = &sig.machine,
    });
    if (result.stuck) std.process.exit(1);
    const st = result.status orelse {
        log.note("{s}", .{result.err_msg});
        return 1;
    };
    return vm.exitCode(st);
}

/// Initializes a .mariadb's data directory without serving it (init).
/// Returns the exit code; the log goes to the .mariadb's log file.
pub fn initialize(ctx: Ctx, p: Instance) !u8 {
    const arena = ctx.arena;
    const io = ctx.io;
    const lock = (try dbdir_mod.tryLock(arena, io, p)) orelse return ctx.fail("{s} is in use by a running server", .{p.path});
    defer lock.close(io);
    const root = roots.forInstance(ctx, p) catch |err| switch (err) {
        error.NoRoot => return 1,
        else => return err,
    };
    const key = try paths.key(arena, p.path);
    try paths.makePrivateDir(io, arena, ctx.dirs.logs);
    const log_path = try ctx.dirs.logFor(arena, key);
    const log = try logwin.Log.init(arena, io, 64 << 10);
    log.file = std.Io.Dir.cwd().createFile(io, log_path, .{ .truncate = true }) catch |err|
        return ctx.fail("log file {s}: {t}", .{ log_path, err });
    log.note("initializing a MariaDB {s} data directory in {s}", .{ root.meta.version, p.path });

    var sig: host.Signals = undefined;
    try sig.init(io, .server, &log.interface);
    defer sig.deinit();
    const code = try seed(ctx, p, root, log, &sig);
    if (code != 0) return code;
    var s: Server = .{ .ctx = ctx, .dbdir = p, .opts = .{}, .port = 0, .root = root, .log = log, .sig = &sig, .started = 0 };
    s.recordOpened();
    return 0;
}

/// Waits for MariaDB to accept a login, then counts clients once a second
/// and stops the server when it has been idle too long.
fn monitor(s: *Server) void {
    const ctx = s.ctx;
    const io = ctx.io;
    var arena_state: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer arena_state.deinit();
    var opts: mywire.Options = .{
        .host = s.connectHost(),
        .port = s.port,
        .user = s.dbdir.config.user,
        .password = s.dbdir.config.password,
        .database = "mysql",
    };
    var conn: ?*mywire.Conn = null;
    defer if (conn) |c| c.close();

    // Ready: a login succeeds. A server that is up but refuses the
    // password in minimariadb.toml never gets there: say so once.
    var refused: u32 = 0;
    while (!s.done.load(.acquire)) {
        conn = mywire.Conn.connect(ctx.gpa, io, opts) catch |err| denied: {
            refused += 1;
            if (refused == 50) {
                if (std.mem.eql(u8, mywire.lastConnectCode(), "28000"))
                    s.log.note("MariaDB refuses the password in minimariadb.toml; put the server's own there", .{})
                else if (mywire.lastConnectError().len > 0)
                    s.log.note("MariaDB refuses a login: {s}", .{mywire.lastConnectError()})
                else
                    s.log.note("MariaDB refuses a login: {t}", .{err});
            }
            break :denied null;
        };
        if (conn != null) break;
        io.sleep(.fromMilliseconds(100), .awake) catch return;
    }
    if (s.done.load(.acquire)) return;
    s.was_ready.store(true, .release);
    if (s.state.cmpxchgStrong(.starting, .ready, .acq_rel, .acquire) == null) {
        if (net.socketOnly(s.opts.listen))
            s.log.note("ready on {s}", .{s.socket})
        else
            s.log.note("ready on {s}:{d}", .{ s.opts.listen, s.port });
        s.recordOpened();
    }

    var idle_since: ?i64 = null;
    // Threads_connected counts every connection, this one included.
    const count_sql = "select variable_value from information_schema.global_status where variable_name = 'Threads_connected'";
    while (!s.done.load(.acquire)) {
        _ = arena_state.reset(.retain_capacity);
        const c = conn orelse blk: {
            conn = mywire.Conn.connect(ctx.gpa, io, opts) catch null;
            if (conn == null) {
                // passwd may have rotated the password.
                if (dbdir_mod.open(s.ctx.arena, io, s.dbdir.path)) |fresh| opts.password = fresh.config.password else |_| {}
            }
            break :blk conn;
        };
        if (c) |cc| {
            if (cc.scalar(arena_state.allocator(), count_sql)) |v| {
                const n = std.fmt.parseInt(i64, v orelse "0", 10) catch 0;
                s.clients.store(@intCast(@max(0, n - 1)), .release);
            } else |_| {
                cc.close();
                conn = null;
            }
        }
        const now = std.Io.Clock.awake.now(io).toSeconds();
        if (s.opts.idle_timeout > 0 and s.state.load(.acquire) == .ready) {
            if (s.clients.load(.acquire) == 0 and s.holds.load(.acquire) == 0) {
                const since = idle_since orelse now;
                idle_since = since;
                if (now - since >= s.opts.idle_timeout) {
                    s.log.note("no clients for {d}s; stopping", .{s.opts.idle_timeout});
                    s.state.store(.stopping, .release);
                    s.sig.request();
                    return;
                }
            } else idle_since = null;
        }
        // A second, but notice the machine's exit sooner.
        for (0..10) |_| {
            if (s.done.load(.acquire)) return;
            io.sleep(.fromMilliseconds(100), .awake) catch return;
        }
    }
}

fn recordOpenedImpl(s: *Server) !void {
    var arena_state: std.heap.ArenaAllocator = .init(s.ctx.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Re-read, so nothing written since the server started is lost.
    var p = try dbdir_mod.open(arena, s.ctx.io, s.dbdir.path);
    var changed = false;
    if (!std.mem.eql(u8, p.config.mariadb_last_opened, s.root.meta.version)) {
        p.config.mariadb_last_opened = s.root.meta.version;
        changed = true;
    }
    if (p.config.mariadb_digest.len == 0) {
        p.config.mariadb_digest = s.root.meta.digest;
        changed = true;
    }
    if (p.config.mariadb_arch.len == 0) {
        p.config.mariadb_arch = roots.host_arch;
        changed = true;
    }
    if (changed) try p.save(arena, s.ctx.io);
}

fn acceptLoop(s: *Server, listener: *std.Io.net.Server) void {
    while (!s.done.load(.acquire)) {
        const conn = listener.accept(s.ctx.io) catch |err| switch (err) {
            error.Canceled => return,
            else => {
                s.ctx.io.sleep(.fromMilliseconds(50), .awake) catch return;
                continue;
            },
        };
        const t = std.Thread.spawn(.{}, handle, .{ s, conn }) catch {
            conn.close(s.ctx.io);
            continue;
        };
        t.detach();
    }
}

fn handle(s: *Server, conn: std.Io.net.Stream) void {
    const io = s.ctx.io;
    defer conn.close(io);
    var arena_state: std.heap.ArenaAllocator = .init(s.ctx.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rbuf: [1024]u8 = undefined;
    var r = conn.reader(io, &rbuf);
    var wbuf: [8192]u8 = undefined;
    var w = conn.writer(io, &wbuf);
    const out = &w.interface;
    const line = (r.interface.takeDelimiter('\n') catch return) orelse return;
    handleRequest(s, arena, line, &r.interface, out) catch {};
    out.flush() catch {};
}

fn handleRequest(s: *Server, arena: std.mem.Allocator, line: []const u8, in: *std.Io.Reader, out: *std.Io.Writer) !void {
    const io = s.ctx.io;
    const req = control.parseRequest(line) orelse return out.writeAll("error malformed request\n");
    if (req.version != control.protocol)
        return out.print("error protocol mismatch: this server (minimariadb {s}) speaks control protocol {d}, the client speaks {d}\n", .{ s.ctx.version, control.protocol, req.version });
    var words = std.mem.tokenizeScalar(u8, req.command, ' ');
    const cmd = words.next() orelse "";
    if (std.mem.eql(u8, cmd, "status")) {
        try out.print("ok\n{f}\n", .{std.json.fmt(s.status(arena), .{})});
    } else if (std.mem.eql(u8, cmd, "stop")) {
        try out.writeAll("ok\n");
        try out.flush();
        s.log.note("stop requested", .{});
        s.state.store(.stopping, .release);
        s.sig.request();
    } else if (std.mem.eql(u8, cmd, "hold")) {
        _ = s.holds.fetchAdd(1, .acq_rel);
        defer _ = s.holds.fetchSub(1, .acq_rel);
        try out.writeAll("ok\n");
        try out.flush();
        // Until the client hangs up.
        while (true) _ = in.takeByte() catch break;
    } else if (std.mem.eql(u8, cmd, "clients")) {
        try out.print("ok\n{d}\n", .{s.clients.load(.acquire)});
    } else if (std.mem.eql(u8, cmd, "logs")) {
        const follow = if (words.next()) |a| std.mem.eql(u8, a, "follow") else false;
        try out.writeAll("ok\n");
        var buf: std.ArrayList(u8) = .empty;
        var pos = try s.log.readSince(arena, 0, &buf);
        try out.writeAll(buf.items);
        try out.flush();
        while (follow and !s.done.load(.acquire)) {
            io.sleep(.fromMilliseconds(200), .awake) catch return;
            buf.clearRetainingCapacity();
            pos = try s.log.readSince(arena, pos, &buf);
            if (buf.items.len > 0) {
                try out.writeAll(buf.items);
                try out.flush();
            }
        }
        // Whatever the last moments wrote.
        buf.clearRetainingCapacity();
        _ = try s.log.readSince(arena, pos, &buf);
        try out.writeAll(buf.items);
    } else {
        try out.print("error unknown command {s}\n", .{cmd});
    }
}

test bindAddress {
    try std.testing.expectEqualStrings("*", bindAddress("*").?);
    try std.testing.expectEqualStrings("*", bindAddress("0.0.0.0").?);
    try std.testing.expectEqualStrings("*", bindAddress("::").?);
    try std.testing.expectEqualStrings("127.0.0.1", bindAddress("localhost").?);
    try std.testing.expectEqualStrings("10.0.0.2", bindAddress("10.0.0.2").?);
    try std.testing.expectEqualStrings("::1", bindAddress("::1").?);
    try std.testing.expect(bindAddress("127.0.0.1,::1") == null);
    try std.testing.expect(bindAddress("db.example.com") == null);
}

test initSql {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const text = try initSql(a, .{ .path = "/x/app.mariadb", .config = .{ .password = "it's", .database = "app" } });
    try std.testing.expect(std.mem.startsWith(u8, text, "FLUSH PRIVILEGES;\n"));
    try std.testing.expect(std.mem.indexOf(u8, text, "ALTER USER 'root'@'127.0.0.1' IDENTIFIED BY 'it''s';") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "CREATE USER IF NOT EXISTS 'root'@'%' IDENTIFIED BY 'it''s';") != null);
    try std.testing.expect(std.mem.endsWith(u8, text, "CREATE DATABASE IF NOT EXISTS `app`;\n"));
    // Without a default database, nothing to create.
    const none = try initSql(a, .{ .path = "/x/app.mariadb", .config = .{} });
    try std.testing.expect(std.mem.indexOf(u8, none, "CREATE DATABASE") == null);
}
