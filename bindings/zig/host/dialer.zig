//! What the clients of `std.http` need besides Zig 0.17.1's own: `over`, a connect on macOS that a
//! late cancel signal does not break, `abandon`, the end of a request that failed, and `offline`,
//! whether it failed for want of a network.
//!
//! `std.Io.Threaded` interrupts a canceled call with a signal, which can arrive after that call
//! ended. When it interrupts the thread's next `connect`, `posixConnect` calls `connect` again.
//! macOS keeps connecting after the interrupt, so the second call finds the socket connected and
//! fails with `EISCONN`. A Debug program then panics with `programmer bug caused syscall error:
//! ISCONN`, and a release build loses the connection. Linux restarts the call.
const std = @import("std");
const builtin = @import("builtin");

const Io = std.Io;
const Threaded = Io.Threaded;
const net = Io.net;
const posix = std.posix;
const assert = std.debug.assert;

/// How long one wait for the socket lasts before it looks for a cancel again.
const poll_ms = 50;

/// `io` with a connect that a signal does not break. Any other `Io` than `std.Io.Threaded`, such as
/// a simulation's, and any other system than Darwin keep their own.
pub fn over(io: Io) Io {
    if (comptime !builtin.os.tag.isDarwin()) return io;
    if (!std.meta.eql(io.vtable.*, standard)) return io;
    return .{ .userdata = io.userdata, .vtable = &patched };
}

/// Ends a request that failed before its answer's head, and closes its connection. `deinit` alone
/// returns a connection whose request was cut off inside its body to the client's pool, and the
/// server then reads the next request as the rest of that body (Zig 0.17.1).
pub fn abandon(request: *std.http.Client.Request) void {
    if (request.connection) |connection| connection.closing = true;
    request.deinit();
}

/// An address of each family that no network answers (RFC 5737, RFC 3849).
const probes = [_]net.IpAddress{
    .{ .ip4 = .{ .bytes = .{ 192, 0, 2, 1 }, .port = 9 } },
    .{ .ip6 = .{ .bytes = .{ 0x20, 0x01, 0x0d, 0xb8 } ++ @as([12]u8, @splat(0)), .port = 9 } },
};

/// What `std.http` can fail a connect or a send with.
pub const Cause = std.http.Client.RequestError ||
    std.http.Client.Request.ReceiveHeadError ||
    Io.Writer.Error;

/// Whether a connect failed with `err` because the machine has no network. A name server that did
/// not answer says so. macOS reports a wrong name and a machine without a network alike, so any
/// other error counts only without a route.
pub fn offline(io: Io, err: Cause) bool {
    return switch (err) {
        error.NameServerFailure => true,
        error.HostUnreachable,
        error.NetworkDown,
        error.NetworkUnreachable,
        error.UnknownHostName,
        => !routed(io),
        else => false,
    };
}

/// Whether the machine can send to the internet. A datagram socket that connects sends nothing and
/// fails without a route. macOS keeps routes over idle tunnels, which own only a link-local
/// address.
fn routed(io: Io) bool {
    for (probes) |probe| {
        const stream = probe.connect(io, .{ .mode = .dgram, .protocol = .udp }) catch |err| {
            if (err == error.Canceled) io.recancel();
            continue;
        };
        defer stream.close(io);
        const local = stream.socket.address;
        if (local != .ip6) return true;
        if (local.ip6.bytes[0] != 0xfe or local.ip6.bytes[1] & 0xc0 != 0x80) return true;
    }
    return false;
}

const standard: Io.VTable = Threaded.io(undefined).vtable.*;
const patched: Io.VTable = blk: {
    var vtable = standard;
    vtable.netConnectIp = connect;
    break :blk vtable;
};

/// Connects a socket that does not block and waits for it, so no signal interrupts a `connect`.
fn connect(
    userdata: ?*anyopaque,
    address: *const net.IpAddress,
    options: net.IpAddress.ConnectOptions,
) net.IpAddress.ConnectError!net.Socket {
    if (options.timeout != .none) return error.OptionUnsupported;
    const io: Io = .{ .userdata = userdata, .vtable = &standard };
    try io.checkCancel();
    const family = Threaded.posixAddressFamily(address);
    const mode, const protocol =
        try Threaded.posixSocketModeProtocol(family, options.mode, options.protocol);
    const opened = std.c.socket(family, mode, protocol);
    if (opened < 0) return failure(posix.errno(opened));
    const fd: posix.fd_t = opened;
    errdefer Threaded.closeFd(fd);
    _ = std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
    const flags = std.c.fcntl(fd, std.c.F.GETFL, @as(c_int, 0));
    const nonblock: c_int = @bitCast(@as(u32, @bitCast(posix.O{ .NONBLOCK = true })));
    if (flags < 0) return error.Unexpected;
    if (std.c.fcntl(fd, std.c.F.SETFL, flags | nonblock) < 0) return error.Unexpected;

    var storage: Threaded.PosixAddress = undefined;
    var len = Threaded.addressToPosix(address, &storage);
    switch (posix.errno(std.c.connect(fd, &storage.any, len))) {
        .SUCCESS, .ISCONN => {},
        .INPROGRESS, .INTR, .ALREADY => try writable(io, fd),
        else => |code| return failure(code),
    }

    // The reader and the writer of the stream block, as on every other socket of `Threaded`.
    if (std.c.fcntl(fd, std.c.F.SETFL, flags) < 0) return error.Unexpected;
    if (std.c.getsockname(fd, &storage.any, &len) != 0) return error.Unexpected;
    return .{ .handle = fd, .address = Threaded.addressFromPosix(&storage) };
}

/// Returns once the connect of `fd` ended, or with its error. The system bounds the connect.
fn writable(io: Io, fd: posix.fd_t) net.IpAddress.ConnectError!void {
    var fds = [_]std.c.pollfd{.{ .fd = fd, .events = std.c.POLL.OUT, .revents = 0 }};
    while (true) {
        // A signal ends the wait early, which only looks for the cancel sooner.
        const ready = std.c.poll(&fds, fds.len, poll_ms);
        try io.checkCancel();
        if (ready > 0) break;
    }
    var code: c_int = 0;
    var size: posix.socklen_t = @sizeOf(c_int);
    if (std.c.getsockopt(fd, posix.SOL.SOCKET, posix.SO.ERROR, &code, &size) != 0)
        return error.Unexpected;
    assert(size == @sizeOf(c_int));
    if (code != 0) return failure(@fromBackingInt(@as(u16, @intCast(code))));
}

fn failure(code: posix.E) net.IpAddress.ConnectError {
    return switch (code) {
        .ACCES, .PERM => error.AccessDenied,
        .ADDRNOTAVAIL => error.AddressUnavailable,
        .AFNOSUPPORT => error.AddressFamilyUnsupported,
        .CONNREFUSED => error.ConnectionRefused,
        .CONNRESET => error.ConnectionResetByPeer,
        .HOSTUNREACH => error.HostUnreachable,
        .MFILE => error.ProcessFdQuotaExceeded,
        .NETDOWN => error.NetworkDown,
        .NETUNREACH => error.NetworkUnreachable,
        .NFILE => error.SystemFdQuotaExceeded,
        .NOBUFS, .NOMEM => error.SystemResources,
        .TIMEDOUT => error.Timeout,
        else => error.Unexpected,
    };
}
