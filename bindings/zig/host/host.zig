//! The native shell on `std.Io`: everything the engine asks a host to do on a real machine.
const std = @import("std");
pub const dialer = @import("dialer.zig");
pub const net = @import("net.zig");
pub const drive = @import("drive.zig");
pub const workspace = @import("workspace.zig");
pub const environment = @import("environment.zig");
pub const journal = @import("journal.zig");
pub const inbox = @import("inbox.zig");
pub const tree = @import("tree.zig");
pub const login = @import("login.zig");
pub const hand = @import("hand.zig");
pub const hand_server = @import("hand_server.zig");
pub const trajectory = @import("trajectory.zig");
pub const cell = @import("cell.zig");
pub const cell_steps = @import("cell_steps.zig");
pub const mcp = @import("mcp.zig");
/// Both sides of the hand protocol.
pub const protocol = @import("hand");
pub const pricing = protocol.pricing;
pub const heap = @import("heap.zig");
pub const spawn = @import("spawn.zig");
pub const postgres = @import("postgres.zig");

/// A lowercase version 4 UUID for a session, request, or sandbox run, as `crypto.randomUUID()`.
pub fn uuid(io: std.Io) [36]u8 {
    var bytes: [16]u8 = undefined;
    io.random(&bytes);
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    const hex = std.fmt.bytesToHex(bytes, .lower);
    var out: [36]u8 = undefined;
    @memcpy(out[0..8], hex[0..8]);
    out[8] = '-';
    @memcpy(out[9..13], hex[8..12]);
    out[13] = '-';
    @memcpy(out[14..18], hex[12..16]);
    out[18] = '-';
    @memcpy(out[19..23], hex[16..20]);
    out[23] = '-';
    @memcpy(out[24..36], hex[20..32]);
    return out;
}

test {
    _ = net;
    _ = drive;
    _ = workspace;
    _ = environment;
    _ = journal;
    _ = inbox;
    _ = tree;
    _ = login;
    _ = hand;
    _ = hand_server;
    _ = trajectory;
}
