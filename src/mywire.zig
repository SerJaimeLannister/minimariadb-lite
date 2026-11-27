//! A minimal MariaDB client: the wire protocol's handshake,
//! mysql_native_password authentication and text-protocol queries over TCP
//! or a unix socket. minimariadb uses it on the host for what doesn't need a
//! tool machine: checking that a server is ready, counting clients, and
//! small admin queries.
//!
//! A packet is a 3-byte little-endian length, a sequence number and its
//! payload. The sequence restarts at 0 with every command and counts up
//! with each packet either side sends; a reply starts at 1.

const std = @import("std");
const Io = std.Io;

pub const Error = error{
    /// The server sent an ERR packet; `Conn.err_msg` has its message.
    ServerError,
    /// The server sent something this client doesn't speak.
    Protocol,
    /// The server asked for an authentication method other than
    /// mysql_native_password.
    UnsupportedAuth,
    OutOfMemory,
    ReadFailed,
    WriteFailed,
    EndOfStream,
    ConnectFailed,
};

pub const Options = struct {
    /// An address, or MariaDB's unix socket's path when it starts with `/`.
    host: []const u8 = "127.0.0.1",
    port: u16,
    user: []const u8,
    password: []const u8 = "",
    /// Selected on login; none when empty.
    database: []const u8 = "",
};

/// A result row: one optional value per column, as text.
pub const Row = []const ?[]const u8;

/// The largest packet this client takes.
pub const max_packet: usize = 64 << 20;

// Capability flags.
const cap_long_password: u32 = 0x1;
const cap_connect_with_db: u32 = 0x8;
const cap_protocol_41: u32 = 0x200;
const cap_transactions: u32 = 0x2000;
const cap_secure_connection: u32 = 0x8000;
const cap_plugin_auth: u32 = 0x80000;

const com_quit = 0x01;
const com_query = 0x03;

pub const native_plugin = "mysql_native_password";

/// The server's greeting.
pub const Handshake = struct {
    version: []const u8,
    /// The 20-byte salt for the password hash.
    scramble: [20]u8,
    plugin: []const u8,
    caps: u32,
};

/// mysql_native_password's reply: SHA1(password) XOR SHA1(scramble +
/// SHA1(SHA1(password))), that is, the hash the server stores, salted and
/// hashed again, mixed with a hash of the password, so the password and the
/// stored hash never cross the wire. An empty password has an empty reply.
pub fn nativePassword(password: []const u8, scramble: [20]u8) [20]u8 {
    const Sha1 = std.crypto.hash.Sha1;
    var first: [20]u8 = undefined;
    var stored: [20]u8 = undefined;
    var mixed: [20]u8 = undefined;
    Sha1.hash(password, &first, .{});
    Sha1.hash(&first, &stored, .{});
    var h = Sha1.init(.{});
    h.update(&scramble);
    h.update(&stored);
    h.final(&mixed);
    var out: [20]u8 = undefined;
    for (&out, first, mixed) |*o, f, m| o.* = f ^ m;
    return out;
}

pub fn parseHandshake(body: []const u8) Error!Handshake {
    var r: Io.Reader = .fixed(body);
    if ((r.takeByte() catch return error.Protocol) != 10) return error.Protocol;
    const version = (r.takeDelimiter(0) catch return error.Protocol) orelse return error.Protocol;
    _ = r.take(4) catch return error.Protocol;
    var scramble: [20]u8 = undefined;
    @memcpy(scramble[0..8], r.takeArray(8) catch return error.Protocol);
    _ = r.takeByte() catch return error.Protocol;
    const lo: u32 = r.takeInt(u16, .little) catch return error.Protocol;
    // The charset and the status flags.
    _ = r.takeArray(3) catch return error.Protocol;
    const hi: u32 = r.takeInt(u16, .little) catch return error.Protocol;
    const caps = lo | (hi << 16);
    if (caps & cap_protocol_41 == 0 or caps & cap_secure_connection == 0 or caps & cap_plugin_auth == 0)
        return error.UnsupportedAuth;
    const n = r.takeByte() catch return error.Protocol;
    _ = r.takeArray(10) catch return error.Protocol;
    // The second half of the salt is 12 bytes and a terminating 0.
    const part = r.take(@max(13, n -| 8)) catch return error.Protocol;
    @memcpy(scramble[8..20], part[0..12]);
    const plugin = (r.takeDelimiter(0) catch return error.Protocol) orelse return error.Protocol;
    return .{ .version = version, .scramble = scramble, .plugin = plugin, .caps = caps };
}

/// The login packet (HandshakeResponse41): what this client can do, the
/// user, the password's reply to the salt and the database to select.
pub fn buildLogin(allocator: std.mem.Allocator, user: []const u8, auth: []const u8, database: []const u8, plugin: []const u8) ![]u8 {
    const caps = cap_long_password | cap_protocol_41 | cap_transactions | cap_secure_connection | cap_plugin_auth |
        (if (database.len > 0) cap_connect_with_db else 0);
    var b: Io.Writer.Allocating = .init(allocator);
    const w = &b.writer;
    try w.writeInt(u32, caps, .little);
    try w.writeInt(u32, (1 << 24) - 1, .little);
    // utf8mb4_general_ci.
    try w.writeByte(45);
    try w.writeAll(&([_]u8{0} ** 23));
    try w.writeAll(user);
    try w.writeByte(0);
    try w.writeByte(@intCast(auth.len));
    try w.writeAll(auth);
    if (database.len > 0) {
        try w.writeAll(database);
        try w.writeByte(0);
    }
    try w.writeAll(plugin);
    try w.writeByte(0);
    return b.toOwnedSlice();
}

/// A packet on the wire: its header and payload.
pub fn frame(allocator: std.mem.Allocator, seq: u8, payload: []const u8) ![]u8 {
    std.debug.assert(payload.len < 1 << 24);
    var b: Io.Writer.Allocating = .init(allocator);
    try b.writer.writeInt(u24, @intCast(payload.len), .little);
    try b.writer.writeByte(seq);
    try b.writer.writeAll(payload);
    return b.toOwnedSlice();
}

/// Reads one packet's payload into `out` (cleared first) and returns it,
/// advancing `seq` past the packet. A packet of the maximum length continues
/// in the next one, which joins it.
pub fn readPacket(gpa: std.mem.Allocator, r: *Io.Reader, seq: *u8, out: *std.ArrayList(u8)) Error![]const u8 {
    out.clearRetainingCapacity();
    while (true) {
        const h = r.takeArray(4) catch |err| return mapRead(err);
        const len: u32 = @as(u32, h[0]) | (@as(u32, h[1]) << 8) | (@as(u32, h[2]) << 16);
        seq.* = h[3] +% 1;
        const start = out.items.len;
        if (start + len > max_packet) return error.Protocol;
        out.resize(gpa, start + len) catch return error.OutOfMemory;
        r.readSliceAll(out.items[start..]) catch |err| return mapRead(err);
        if (len != 0xffffff) return out.items;
    }
}

/// A length-encoded integer's first byte, when it says NULL.
const lenenc_null: u8 = 0xfb;

/// Reads a length-encoded integer; null for 0xfb.
fn takeLenenc(r: *Io.Reader) Error!?u64 {
    const b = r.takeByte() catch return error.Protocol;
    return switch (b) {
        0xfb => null,
        0xfc => r.takeInt(u16, .little) catch return error.Protocol,
        0xfd => blk: {
            const t = r.takeArray(3) catch return error.Protocol;
            break :blk @as(u32, t[0]) | (@as(u32, t[1]) << 8) | (@as(u32, t[2]) << 16);
        },
        0xfe => r.takeInt(u64, .little) catch return error.Protocol,
        0xff => error.Protocol,
        else => b,
    };
}

/// An ERR packet, as the mariadb client prints it: `ERROR <code>
/// (<sqlstate>): <message>`, or without a SQLSTATE from an old server.
pub fn errorMessage(arena: std.mem.Allocator, body: []const u8) error{OutOfMemory}![]const u8 {
    const code: u16 = if (body.len >= 3) std.mem.readInt(u16, (body[1..3]), .little) else 0;
    if (body.len >= 9 and body[3] == '#')
        return std.fmt.allocPrint(arena, "ERROR {d} ({s}): {s}", .{ code, body[4..9], body[9..] });
    return std.fmt.allocPrint(arena, "ERROR {d}: {s}", .{ code, if (body.len > 3) body[3..] else "" });
}

/// The SQLSTATE of an ERR packet that has one.
pub fn errorSqlState(body: []const u8) ?[]const u8 {
    if (body.len < 9 or body[3] != '#') return null;
    return body[4..9];
}

/// Whether a packet is an EOF, which ends the column list and the rows.
fn isEof(body: []const u8) bool {
    return body.len < 9 and body.len > 0 and body[0] == 0xfe;
}

fn parseRow(arena: std.mem.Allocator, body: []const u8, ncols: usize) Error!Row {
    var r: Io.Reader = .fixed(body);
    const row = try arena.alloc(?[]const u8, ncols);
    for (row) |*v| {
        const n = (takeLenenc(&r) catch return error.Protocol) orelse {
            v.* = null;
            continue;
        };
        if (n > body.len) return error.Protocol;
        const data = r.take(@intCast(n)) catch return error.Protocol;
        v.* = try arena.dupe(u8, data);
    }
    return row;
}

/// What a query returned: its rows, or the server's error message.
pub const Reply = union(enum) { rows: []Row, server_error: []const u8 };

/// Reads a query's reply from `src`, which yields packet payloads through
/// `recv`: a column count, the column definitions, an EOF, the rows as
/// length-encoded strings, an EOF. A statement that returns nothing gets an
/// OK packet instead.
pub fn collectReply(arena: std.mem.Allocator, src: anytype) Error!Reply {
    const first = try src.recv();
    if (first.len == 0) return error.Protocol;
    switch (first[0]) {
        0x00 => return .{ .rows = &.{} },
        0xff => return .{ .server_error = try errorMessage(arena, first) },
        else => {},
    }
    var r: Io.Reader = .fixed(first);
    const n = (takeLenenc(&r) catch return error.Protocol) orelse return error.Protocol;
    const ncols: usize = @intCast(n);
    if (ncols > 4096) return error.Protocol;
    for (0..ncols) |_| {
        const def = try src.recv();
        if (def.len > 0 and def[0] == 0xff) return .{ .server_error = try errorMessage(arena, def) };
    }
    if (!isEof(try src.recv())) return error.Protocol;
    var rows: std.ArrayList(Row) = .empty;
    while (true) {
        const body = try src.recv();
        if (body.len == 0) return error.Protocol;
        if (isEof(body)) break;
        if (body[0] == 0xff) return .{ .server_error = try errorMessage(arena, body) };
        try rows.append(arena, try parseRow(arena, body, ncols));
    }
    return .{ .rows = rows.items };
}

fn mapRead(err: anytype) Error {
    return switch (err) {
        error.EndOfStream => error.EndOfStream,
        else => error.ReadFailed,
    };
}

pub const Conn = struct {
    io: Io,
    gpa: std.mem.Allocator,
    stream: Io.net.Stream,
    reader: Io.net.Stream.Reader,
    writer: Io.net.Stream.Writer,
    rbuf: [8192]u8 = undefined,
    wbuf: [4096]u8 = undefined,
    /// The sequence number of the next packet to send.
    seq: u8 = 0,
    /// The message of the last ERR packet, or of a failed connect.
    err_msg: []const u8 = "",
    /// The SQLSTATE of the last ERR packet.
    err_code: [5]u8 = "00000".*,
    msg: std.ArrayList(u8) = .empty,

    /// Connects and authenticates. The returned value must not move, since
    /// its reader and writer point into it, so it's heap-allocated.
    pub fn connect(gpa: std.mem.Allocator, io: Io, opts: Options) Error!*Conn {
        // A failure below reports through these; nothing else does.
        last_err_len = 0;
        last_err_code = "00000".*;
        const stream = if (opts.host.len > 0 and opts.host[0] == '/') blk: {
            const ua = Io.net.UnixAddress.init(opts.host) catch return error.ConnectFailed;
            break :blk ua.connect(io) catch return error.ConnectFailed;
        } else blk: {
            const addr = Io.net.IpAddress.parse(opts.host, opts.port) catch return error.ConnectFailed;
            break :blk addr.connect(io, .{ .mode = .stream }) catch return error.ConnectFailed;
        };
        const c = gpa.create(Conn) catch {
            stream.close(io);
            return error.OutOfMemory;
        };
        c.* = .{ .io = io, .gpa = gpa, .stream = stream, .reader = undefined, .writer = undefined };
        c.reader = stream.reader(io, &c.rbuf);
        c.writer = stream.writer(io, &c.wbuf);
        c.login(opts) catch |err| {
            // The caller can't read a closed Conn, so report through a
            // thread-local copy, made before close() frees the message.
            const msg = c.err_msg;
            last_err_len = @min(msg.len, last_err_buf.len);
            @memcpy(last_err_buf[0..last_err_len], msg[0..last_err_len]);
            last_err_code = c.err_code;
            c.close();
            return err;
        };
        return c;
    }

    pub fn close(c: *Conn) void {
        // COM_QUIT, best effort.
        c.send(0, &.{com_quit}) catch {};
        c.stream.close(c.io);
        c.msg.deinit(c.gpa);
        if (c.err_msg.len > 0) c.gpa.free(c.err_msg);
        c.gpa.destroy(c);
    }

    fn login(c: *Conn, opts: Options) Error!void {
        const hs = try parseHandshake(try c.recv());
        if (!std.mem.eql(u8, hs.plugin, native_plugin)) return error.UnsupportedAuth;
        const auth: []const u8 = if (opts.password.len == 0) "" else &nativePassword(opts.password, hs.scramble);
        const login_pkt = try buildLogin(c.gpa, opts.user, auth, opts.database, native_plugin);
        defer c.gpa.free(login_pkt);
        // The greeting was packet 0; the reply continues its sequence.
        try c.send(c.seq, login_pkt);
        while (true) {
            const b = try c.recv();
            if (b.len == 0) return error.Protocol;
            switch (b[0]) {
                0x00 => return,
                0xff => return c.serverError(b),
                0xfe => {
                    // AuthSwitchRequest: the server wants another plugin's
                    // reply, to a fresh salt.
                    var r: Io.Reader = .fixed(b[1..]);
                    const plugin = (r.takeDelimiter(0) catch return error.Protocol) orelse return error.Protocol;
                    const new_salt = r.takeArray(20) catch return error.Protocol;
                    if (!std.mem.eql(u8, plugin, native_plugin)) return error.UnsupportedAuth;
                    const scrambled = nativePassword(opts.password, new_salt.*);
                    const reply: []const u8 = if (opts.password.len == 0) "" else &scrambled;
                    try c.send(c.seq, reply);
                },
                // AuthMoreData: a dialog or caching_sha2_password, which
                // MariaDB doesn't use.
                else => return error.UnsupportedAuth,
            }
        }
    }

    /// Runs one statement and returns its rows, allocated in `arena`. A
    /// statement that returns nothing gives an empty slice.
    pub fn query(c: *Conn, arena: std.mem.Allocator, sql: []const u8) Error![]Row {
        if (sql.len + 1 >= max_packet) return error.Protocol;
        var m: std.ArrayList(u8) = .empty;
        defer m.deinit(c.gpa);
        try m.append(c.gpa, com_query);
        try m.appendSlice(c.gpa, sql);
        try c.send(0, m.items);
        const reply = try collectReply(arena, c);
        switch (reply) {
            .rows => |rows| return rows,
            .server_error => |m2| {
                try c.setErr(m2);
                return error.ServerError;
            },
        }
    }

    /// Runs a query expected to return one value.
    pub fn scalar(c: *Conn, arena: std.mem.Allocator, sql: []const u8) Error!?[]const u8 {
        const rows = try c.query(arena, sql);
        if (rows.len == 0 or rows[0].len == 0) return null;
        return rows[0][0];
    }

    /// The message of the last ERR packet, for a caller that only prints it.
    fn setErr(c: *Conn, m: []const u8) error{OutOfMemory}!void {
        if (c.err_msg.len > 0) c.gpa.free(c.err_msg);
        c.err_msg = try c.gpa.dupe(u8, m);
    }

    /// Sends `payload` as the packet number `seq`, which the reply
    /// continues from.
    fn send(c: *Conn, seq: u8, payload: []const u8) Error!void {
        c.seq = seq +% 1;
        const w = &c.writer.interface;
        w.writeInt(u24, @intCast(payload.len), .little) catch return error.WriteFailed;
        w.writeByte(seq) catch return error.WriteFailed;
        w.writeAll(payload) catch return error.WriteFailed;
        w.flush() catch return error.WriteFailed;
    }

    /// Reads one packet into `msg` and returns it.
    fn recv(c: *Conn) Error![]const u8 {
        return readPacket(c.gpa, &c.reader.interface, &c.seq, &c.msg);
    }

    /// Records an ERR packet.
    fn serverError(c: *Conn, body: []const u8) Error {
        if (errorSqlState(body)) |code| @memcpy(&c.err_code, code);
        var arena_state: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena_state.deinit();
        try c.setErr(try errorMessage(arena_state.allocator(), body));
        return error.ServerError;
    }
};

threadlocal var last_err_buf: [512]u8 = undefined;
threadlocal var last_err_len: usize = 0;
threadlocal var last_err_code: [5]u8 = "00000".*;

/// The message of the server error that made the last `connect` on this
/// thread fail.
pub fn lastConnectError() []const u8 {
    return last_err_buf[0..last_err_len];
}

/// Its SQLSTATE: 28000 is a refused login.
pub fn lastConnectCode() []const u8 {
    return &last_err_code;
}

// The tests build packets by hand, as a server would send them.

const salt = [_]u8{
    0x3c, 0x59, 0x44, 0x76, 0x27, 0x6d, 0x21, 0x74, 0x6f, 0x47,
    0x74, 0x36, 0x6b, 0x39, 0x6d, 0x64, 0x51, 0x30, 0x33, 0x38,
};

const eof = [_]u8{ 0xfe, 0x00, 0x00, 0x02, 0x00 };

test "mysql_native_password vectors" {
    const s1: [20]u8 = "12345678901234567890".*;
    const a = nativePassword("secret1", s1);
    try std.testing.expectEqualStrings(&[_]u8{
        0x11, 0x2a, 0xed, 0x44, 0x5d, 0x55, 0x9e, 0x1e, 0x31, 0x6c,
        0x32, 0xf1, 0xba, 0xba, 0x30, 0x30, 0x22, 0x6b, 0xb0, 0x24,
    }, &a);
    const s2: [20]u8 = "ABCDEFGHIJKLMNOPQRST".*;
    const b = nativePassword("pw", s2);
    try std.testing.expectEqualStrings(&[_]u8{
        0x97, 0xf1, 0x16, 0xd6, 0xbf, 0x6c, 0x16, 0x53, 0x87, 0xd7,
        0x34, 0xa2, 0x62, 0xe1, 0xf2, 0x87, 0x15, 0x4b, 0x9b, 0x66,
    }, &b);
}

test "parse a greeting" {
    const caps: u32 = cap_long_password | 0x2 | 0x4 | cap_connect_with_db | 0x10 | 0x20 | 0x40 | 0x80 |
        0x100 | cap_protocol_41 | 0x400 | 0x800 | 0x1000 | cap_transactions | 0x4000 | cap_secure_connection |
        0x10000 | 0x20000 | 0x40000 | cap_plugin_auth | 0x100000;
    const body = try greeting(std.testing.allocator, salt, native_plugin, caps);
    defer std.testing.allocator.free(body);
    const hs = try parseHandshake(body);
    try std.testing.expectEqualStrings("11.8.10-MariaDB", hs.version);
    try std.testing.expectEqualStrings(native_plugin, hs.plugin);
    try std.testing.expectEqualSlices(u8, &salt, &hs.scramble);
    try std.testing.expectEqual(caps, hs.caps);
    // The capability flags start after the version, the connection id, the
    // first half of the salt and its filler; the charset and the status
    // flags sit between their two halves.
    const caps_at = 1 + "11.8.10-MariaDB".len + 1 + 4 + 8 + 1;
    // A server that can't name its plugin gets a bare 9-byte salt.
    body[caps_at + 2 + 1 + 2] &= ~@as(u8, 0x08);
    try std.testing.expectError(error.UnsupportedAuth, parseHandshake(body));
    // Garbage isn't a greeting.
    try std.testing.expectError(error.Protocol, parseHandshake("4.1 and earlier"));
    try std.testing.expectError(error.Protocol, parseHandshake("\x0a"));
    // What MariaDB 11.8 really sent one time: it keeps a 0x3d in the bytes
    // the protocol reserves, and still names its plugin last.
    const live = [_]u8{
        0x0a, 0x31, 0x31, 0x2e, 0x38, 0x2e, 0x31, 0x30, 0x2d, 0x4d, 0x61, 0x72, 0x69, 0x61, 0x44, 0x42, 0x00,
        0x37, 0x00, 0x00, 0x00, 0x4b, 0x5a, 0x62, 0x5c, 0x2a, 0x57, 0x5b, 0x42, 0x00, 0xfe, 0xff, 0x2d,
        0x02, 0x00, 0xff, 0x81, 0x15, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x3d, 0x00, 0x00, 0x00, 0x78,
        0x56, 0x26, 0x57, 0x67, 0x7d, 0x5f, 0x44, 0x75, 0x42, 0x2a, 0x4a, 0x00,
    } ++ native_plugin ++ [_]u8{0x00};
    const real = try parseHandshake(live);
    try std.testing.expectEqualStrings("11.8.10-MariaDB", real.version);
    try std.testing.expectEqualStrings(native_plugin, real.plugin);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x4b, 0x5a, 0x62, 0x5c, 0x2a, 0x57, 0x5b, 0x42, 0x78, 0x56, 0x26, 0x57, 0x67, 0x7d, 0x5f, 0x44, 0x75, 0x42, 0x2a, 0x4a }, &real.scramble);
    try std.testing.expectEqual(@as(u32, 0x81fffffe), real.caps);
}

/// A greeting packet's body, as MariaDB 11.8 sends it: the server's
/// version, a connection id, the salt around the capability flags, and its
/// authentication plugin's name.
fn greeting(alloc: std.mem.Allocator, scramble_: [20]u8, plugin: []const u8, caps: u32) ![]u8 {
    var body: Io.Writer.Allocating = .init(alloc);
    const w = &body.writer;
    try w.writeByte(10);
    try w.writeAll("11.8.10-MariaDB\x00");
    try w.writeInt(u32, 42, .little);
    try w.writeAll(scramble_[0..8]);
    try w.writeByte(0);
    try w.writeInt(u16, @intCast(caps & 0xffff), .little);
    try w.writeByte(0x21);
    try w.writeInt(u16, 0x0002, .little);
    try w.writeInt(u16, @intCast(caps >> 16), .little);
    try w.writeByte(21);
    try w.writeAll(&([_]u8{0} ** 10));
    try w.writeAll(scramble_[8..20]);
    try w.writeByte(0);
    try w.writeAll(plugin);
    try w.writeByte(0);
    return body.toOwnedSlice();
}

test "login packet" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const auth = nativePassword("pw", salt);
    const login = try buildLogin(arena, "root", &auth, "app", native_plugin);
    try std.testing.expectEqual(@as(usize, 32 + 5 + 1 + 20 + 4 + native_plugin.len + 1), login.len);
    try std.testing.expectEqual(cap_long_password | cap_protocol_41 | cap_transactions | cap_secure_connection | cap_plugin_auth | cap_connect_with_db, std.mem.readInt(u32, login[0..4], .little));
    try std.testing.expectEqual(@as(u32, (1 << 24) - 1), std.mem.readInt(u32, login[4..8], .little));
    try std.testing.expectEqual(@as(u8, 45), login[8]);
    try std.testing.expectEqualStrings("root", login[32..36]);
    try std.testing.expectEqual(@as(u8, 20), login[37]);
    try std.testing.expectEqualStrings(&auth, login[38..58]);
    try std.testing.expectEqualStrings("app", login[58..61]);
    try std.testing.expectEqualStrings(native_plugin, login[62 .. 62 + native_plugin.len]);
    // Without a database, the flag goes and nothing is selected.
    const bare = try buildLogin(arena, "root", &auth, "", native_plugin);
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, bare[0..4], .little) & cap_connect_with_db);
    try std.testing.expectEqual(@as(usize, 32 + 5 + 1 + 20 + native_plugin.len + 1), bare.len);
    // The packet is the caller's, to send and free.
    const owned = try buildLogin(std.testing.allocator, "root", &auth, "app", native_plugin);
    try std.testing.expectEqualSlices(u8, login, owned);
    std.testing.allocator.free(owned);
}

test "packets round trip" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const wire = try std.mem.concat(arena, u8, &.{
        try frame(arena, 0, &[_]u8{ 0x0a, 'a' }),
        try frame(arena, 1, ""),
        try frame(arena, 2, "hello"),
    });
    var r: Io.Reader = .fixed(wire);
    var seq: u8 = 0;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x0a, 'a' }, try readPacket(std.testing.allocator, &r, &seq, &out));
    try std.testing.expectEqual(@as(u8, 1), seq);
    try std.testing.expectEqualSlices(u8, "", try readPacket(std.testing.allocator, &r, &seq, &out));
    try std.testing.expectEqualSlices(u8, "hello", try readPacket(std.testing.allocator, &r, &seq, &out));
    try std.testing.expectEqual(@as(u8, 3), seq);
    try std.testing.expectError(error.EndOfStream, readPacket(std.testing.allocator, &r, &seq, &out));
}

const Fake = struct {
    bodies: []const []const u8,
    i: usize = 0,
    fn recv(f: *Fake) Error![]const u8 {
        if (f.i >= f.bodies.len) return error.EndOfStream;
        const b = f.bodies[f.i];
        f.i += 1;
        return b;
    }
};

test "query replies" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var src: Fake = .{ .bodies = &.{
        // Two columns, their definitions, an EOF, two rows, an EOF.
        &[_]u8{0x02},
        "def app t t a a",
        "def app t t b b",
        &eof,
        &[_]u8{ 0x01, '1', 0xfb },
        &[_]u8{ 0x00, 0x01, 'x' },
        &eof,
        // A statement with no result set.
        &[_]u8{ 0x00, 0x01, 0x00, 0x02, 0x00, 0x00, 0x00 },
        // A refused statement.
        &[_]u8{ 0xff, 0x19, 0x04, '#', '4', '2', '0', '0', '0' } ++ "Unknown database 'x'",
    } };
    const r1 = try collectReply(arena, &src);
    try std.testing.expect(r1 == .rows);
    const rows = r1.rows;
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expectEqual(@as(usize, 2), rows[0].len);
    try std.testing.expectEqualStrings("1", rows[0][0].?);
    try std.testing.expect(rows[0][1] == null);
    // An empty first column starts a row with 0x00, like an OK packet.
    try std.testing.expectEqualStrings("", rows[1][0].?);
    try std.testing.expectEqualStrings("x", rows[1][1].?);
    const r2 = try collectReply(arena, &src);
    try std.testing.expectEqual(@as(usize, 0), r2.rows.len);
    const r3 = try collectReply(arena, &src);
    try std.testing.expectEqualStrings("ERROR 1049 (42000): Unknown database 'x'", r3.server_error);
}

test "error messages" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const err: []const u8 = "\xff\x10\x04#28000Access denied for user 'root'@'127.0.0.1' (using password: YES)";
    try std.testing.expectEqualStrings("ERROR 1040 (28000): Access denied for user 'root'@'127.0.0.1' (using password: YES)", try errorMessage(arena, err));
    try std.testing.expectEqualStrings("28000", errorSqlState(err).?);
    try std.testing.expectEqualStrings("ERROR 1064: syntax", try errorMessage(arena, "\xff\x28\x04syntax"));
    try std.testing.expect(errorSqlState(&[_]u8{ 0xff, 0x28, 0x04 }) == null);
}

/// Sends `body` as the packet `seq`, from the test's server.
fn sendPacket(w: *Io.Writer, arena: std.mem.Allocator, seq: u8, body: []const u8) !void {
    try w.writeAll(try frame(arena, seq, body));
    try w.flush();
}

/// What the test's server saw on its one connection.
const Seen = struct {
    /// The sequence numbers of the packets the client sent.
    login_seq: u8 = 0xff,
    cmd_seq: u8 = 0xff,
    quit_seq: u8 = 0xff,
    cmd: u8 = 0,
    user: []const u8 = "",
    auth: [20]u8 = @splat(0),
    database: []const u8 = "",
    sql: []const u8 = "",
};

/// Serves one connection as MariaDB does: a greeting, then an OK for the
/// login packet, or a refusal with `deny`, then one answer to a query. What
/// it saw is kept in `keep`, which outlives it.
fn serveOne(io: Io, server: *Io.net.Server, seen: *Seen, deny: bool, keep: std.mem.Allocator) void {
    const gpa = std.testing.allocator;
    const conn = server.accept(io) catch return;
    defer conn.close(io);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rbuf: [512]u8 = undefined;
    var wbuf: [512]u8 = undefined;
    var r = conn.reader(io, &rbuf);
    var w = conn.writer(io, &wbuf);
    var packets: std.ArrayList(u8) = .empty;
    defer packets.deinit(gpa);

    sendPacket(&w.interface, arena, 0, greeting(arena, salt, native_plugin, 0x81fffffe) catch return) catch return;
    // The login continues the greeting's sequence: this one is packet 1.
    var seq: u8 = 0;
    const login = readPacket(gpa, &r.interface, &seq, &packets) catch return;
    seen.login_seq = seq - 1;
    var lr: Io.Reader = .fixed(login);
    _ = lr.take(32) catch return;
    seen.user = keep.dupe(u8, (lr.takeDelimiter(0) catch return) orelse return) catch return;
    if ((lr.takeByte() catch return) != 20) return;
    seen.auth = (lr.takeArray(20) catch return).*;
    seen.database = keep.dupe(u8, (lr.takeDelimiter(0) catch return) orelse "") catch return;
    if (deny) {
        const refused: [72]u8 = ([_]u8{ 0xff, 0x15, 0x04, '#', '2', '8', '0', '0', '0' } ++ "Access denied for user 'root'@'127.0.0.1' (using password: YES)").*;
        sendPacket(&w.interface, arena, 2, &refused) catch return;
    } else {
        sendPacket(&w.interface, arena, 2, &.{ 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00 }) catch return;
    }
    // Every command starts the sequence over at 0.
    const cmd = readPacket(gpa, &r.interface, &seq, &packets) catch return;
    seen.cmd_seq = seq - 1;
    seen.cmd = cmd[0];
    if (cmd[0] != com_query) return;
    seen.sql = keep.dupe(u8, cmd[1..]) catch return;
    sendPacket(&w.interface, arena, 1, &.{1}) catch return;
    sendPacket(&w.interface, arena, 2, "def") catch return;
    sendPacket(&w.interface, arena, 3, &eof) catch return;
    sendPacket(&w.interface, arena, 4, &[_]u8{ 2, '4', '2' }) catch return;
    sendPacket(&w.interface, arena, 5, &eof) catch return;
    _ = readPacket(gpa, &r.interface, &seq, &packets) catch return;
    seen.quit_seq = seq - 1;
}

test "connect and query" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    for ([_]bool{ false, true }) |deny| {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const addr: Io.net.IpAddress = try .parse("127.0.0.1", 0);
        var listener = try addr.listen(io, .{});
        defer listener.deinit(io);
        var seen: Seen = .{};
        const server = try std.Thread.spawn(.{}, serveOne, .{ io, &listener, &seen, deny, arena });
        const opts: Options = .{ .host = "127.0.0.1", .port = listener.socket.address.getPort(), .user = "root", .password = "pw", .database = "app" };
        if (deny) {
            try std.testing.expectError(error.ServerError, Conn.connect(gpa, io, opts));
            try std.testing.expectEqualStrings("ERROR 1045 (28000): Access denied for user 'root'@'127.0.0.1' (using password: YES)", lastConnectError());
            try std.testing.expectEqualStrings("28000", lastConnectCode());
        } else {
            const c = try Conn.connect(gpa, io, opts);
            errdefer c.close();
            const rows = try c.query(arena, "select 42");
            c.close();
            try std.testing.expectEqual(@as(usize, 1), rows.len);
            try std.testing.expectEqualStrings("42", rows[0][0].?);
        }
        server.join();
        try std.testing.expectEqual(@as(u8, 1), seen.login_seq);
        try std.testing.expectEqualStrings("root", seen.user);
        try std.testing.expectEqualSlices(u8, &nativePassword("pw", salt), &seen.auth);
        try std.testing.expectEqualStrings("app", seen.database);
        try std.testing.expectEqual(@as(u8, 0), seen.cmd_seq);
        if (deny) {
            // The refusal is reported, and the connection ended politely.
            try std.testing.expectEqual(com_quit, seen.cmd);
        } else {
            try std.testing.expectEqual(com_query, seen.cmd);
            try std.testing.expectEqualStrings("select 42", seen.sql);
            try std.testing.expectEqual(@as(u8, 0), seen.quit_seq);
        }
    }
    // A failure before any login leaves no message from the last one: a
    // port nobody listens on.
    const unused: Io.net.IpAddress = try .parse("127.0.0.1", 0);
    var probe = try unused.listen(io, .{});
    const closed = probe.socket.address.getPort();
    probe.deinit(io);
    const nowhere: Options = .{ .host = "127.0.0.1", .port = closed, .user = "root", .password = "pw" };
    try std.testing.expectError(error.ConnectFailed, Conn.connect(gpa, io, nowhere));
    try std.testing.expectEqual(@as(usize, 0), lastConnectError().len);
    try std.testing.expectEqualStrings("00000", lastConnectCode());
}
