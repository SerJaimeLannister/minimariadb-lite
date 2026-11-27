//! minimariadb: MariaDB as a single executable.
//!
//! A .mariadb directory is the database; `minimariadb app.mariadb` opens a
//! mariadb shell on it. minimariadb embeds a minimal Alpine Linux root built
//! from Alpine's own MariaDB packages (scripts/root.sh makes it) and runs it
//! with hyper9 (h9) as a library: h9's Linux personality runs Alpine's own
//! MariaDB binaries on the host's hypervisor (HVF on macOS, KVM on Linux, WHP
//! on Windows) or on h9's native backend (x86_64 Linux without KVM). The
//! server listens on a host loopback port directly; mariadb, mariadb-dump and
//! the other tools run in their own short-lived machines and connect over
//! loopback.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const cli = @import("cli.zig");
const commands = @import("commands.zig");
const paths = @import("paths.zig");
const Ctx = @import("ctx.zig").Ctx;

pub fn main(init: std.process.Init) !u8 {
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    return dispatch(init, argv[1..]);
}

/// Runs a minimariadb command in this process, with no executable name in
/// `argv`. Embedder entry points must route `serve --background` here too:
/// starting a background database re-executes the host executable.
pub fn dispatch(init: std.process.Init, argv: []const []const u8) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;

    const args = cli.parse(arena, argv) catch {
        std.debug.print("{s}", .{cli.usage});
        return 2;
    };
    switch (args.command) {
        .help => {
            var buf: [256]u8 = undefined;
            var w = std.Io.File.stdout().writerStreaming(io, &buf);
            try w.interface.writeAll(cli.usage);
            try w.interface.flush();
            return 0;
        },
        .version => {
            var buf: [64]u8 = undefined;
            var w = std.Io.File.stdout().writerStreaming(io, &buf);
            try w.interface.print("minimariadb {s}\n", .{build_options.version});
            try w.interface.flush();
            return 0;
        },
        else => {},
    }
    const ctx: Ctx = .{
        .gpa = init.gpa,
        .arena = arena,
        .io = io,
        .env = init.environ_map,
        .dirs = paths.dirs(arena, init.environ_map) catch return fail(paths.home_var ++ " isn't set"),
        .version = build_options.version,
    };
    return run(ctx, args) catch |err| {
        std.debug.print("minimariadb: {t}\n", .{err});
        return 1;
    };
}

fn fail(msg: []const u8) u8 {
    std.debug.print("minimariadb: {s}\n", .{msg});
    return 1;
}

fn run(ctx: Ctx, args: cli.Args) !u8 {
    return switch (args.command) {
        .init => commands.init(ctx, args),
        .shell => commands.shell(ctx, args),
        .serve => commands.serve(ctx, args),
        .stop => commands.stop(ctx, args),
        .status => commands.status(ctx, args),
        .url => commands.url(ctx, args),
        .logs => commands.logs(ctx, args),
        .exec => commands.exec(ctx, args),
        .env => commands.envCmd(ctx, args),
        .run => commands.run(ctx, args),
        .dump => commands.dump(ctx, args),
        .restore => commands.restore(ctx, args),
        .dbs => commands.dbs(ctx, args),
        .create => commands.create(ctx, args),
        .drop => commands.drop(ctx, args),
        .default => commands.default(ctx, args),
        .passwd => commands.passwd(ctx, args),
        .versions => commands.versions(ctx, args),
        .fetch => commands.fetch(ctx, args),
        .prune => commands.prune(ctx, args),
        .help, .version => unreachable,
    };
}

test {
    _ = @import("cli.zig");
    _ = @import("config.zig");
    _ = @import("control.zig");
    _ = @import("logwin.zig");
    _ = @import("net.zig");
    _ = @import("paths.zig");
    _ = @import("dbdir.zig");
    _ = @import("mywire.zig");
    _ = @import("sql.zig");
    _ = @import("server.zig");
    _ = @import("commands.zig");
    _ = @import("apk.zig");
    _ = @import("layer.zig");
    _ = @import("https.zig");
    _ = @import("roots.zig");
    _ = @import("sys.zig");
}
