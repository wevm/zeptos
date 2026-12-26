//! SHA-256 and XXH64 for a Claude subscription request: the device id, the billing
//! fingerprint, and the body checksum. Pure and allocation-free.
//!
//! Both are written as plain loops. The standard library's `Sha256` and `XxHash64` unroll their
//! rounds, which cost 6,800 and 3,300 bytes of the anthropic wasm build where these cost a few
//! hundred, `zig build wasm -Dfamilies=anthropic`. A fuzz test checks both against the standard
//! library's, from a corpus of every input length that crosses a block, stripe, lane, or padding
//! boundary.
const std = @import("std");

/// SHA-256 of the parts joined (FIPS 180-4).
pub fn sha256(parts: []const []const u8) [32]u8 {
    var hash: Sha256 = .{};
    for (parts) |part| hash.update(part);
    return hash.finalResult();
}

/// SHA-256 of bytes that arrive in pieces, with the calls of the standard library's.
pub const Sha256 = struct {
    state: [8]u32 = .{
        0x6a09e667,
        0xbb67ae85,
        0x3c6ef372,
        0xa54ff53a,
        0x510e527f,
        0x9b05688c,
        0x1f83d9ab,
        0x5be0cd19,
    },
    block: [64]u8 = undefined,
    /// The bytes in `block`, always below 64 between bytes.
    fill: u32 = 0,
    total: u64 = 0,

    pub fn update(hash: *Sha256, bytes: []const u8) void {
        for (bytes) |byte| {
            std.debug.assert(hash.fill < 64);
            hash.block[hash.fill] = byte;
            hash.fill += 1;
            hash.total += 1;
            if (hash.fill == 64) {
                compress(&hash.state, &hash.block);
                hash.fill = 0;
            }
        }
    }

    pub fn finalResult(hash: *Sha256) [32]u8 {
        // A one bit, zeros to 56 bytes modulo 64, then the length in bits, big-endian.
        std.debug.assert(hash.fill < 64);
        std.debug.assert(hash.fill == hash.total % 64);
        hash.block[hash.fill] = 0x80;
        hash.fill += 1;
        if (hash.fill > 56) {
            @memset(hash.block[hash.fill..], 0);
            compress(&hash.state, &hash.block);
            hash.fill = 0;
        }
        std.debug.assert(hash.fill <= 56);
        @memset(hash.block[hash.fill..56], 0);
        std.mem.writeInt(u64, hash.block[56..64], hash.total * 8, .big);
        compress(&hash.state, &hash.block);
        var out: [32]u8 = undefined;
        for (hash.state, 0..) |word, i| std.mem.writeInt(u32, out[i * 4 ..][0..4], word, .big);
        return out;
    }
};

const k: [64]u32 = .{
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
};

fn compress(state: *[8]u32, block: *const [64]u8) void {
    var w: [64]u32 = undefined;
    for (0..16) |i| w[i] = std.mem.readInt(u32, block[i * 4 ..][0..4], .big);
    for (16..64) |i| {
        const s0 = std.math.rotr(
            u32,
            w[i - 15],
            7,
        ) ^ std.math.rotr(u32, w[i - 15], 18) ^ (w[i - 15] >> 3);
        const s1 = std.math.rotr(
            u32,
            w[i - 2],
            17,
        ) ^ std.math.rotr(u32, w[i - 2], 19) ^ (w[i - 2] >> 10);
        w[i] = w[i - 16] +% s0 +% w[i - 7] +% s1;
    }
    var v = state.*;
    for (0..64) |i| {
        const s1 = std.math.rotr(
            u32,
            v[4],
            6,
        ) ^ std.math.rotr(u32, v[4], 11) ^ std.math.rotr(u32, v[4], 25);
        const choose = (v[4] & v[5]) ^ (~v[4] & v[6]);
        const t1 = v[7] +% s1 +% choose +% k[i] +% w[i];
        const s0 = std.math.rotr(
            u32,
            v[0],
            2,
        ) ^ std.math.rotr(u32, v[0], 13) ^ std.math.rotr(u32, v[0], 22);
        const majority = (v[0] & v[1]) ^ (v[0] & v[2]) ^ (v[1] & v[2]);
        // A new array first: assigning the literal to `v` would write `v` while reading it.
        const next: [8]u32 = .{
            t1 +% s0 +% majority,
            v[0],
            v[1],
            v[2],
            v[3] +% t1,
            v[4],
            v[5],
            v[6],
        };
        v = next;
    }
    for (state, v) |*word, add| word.* +%= add;
}

const prime_1: u64 = 0x9E3779B185EBCA87;
const prime_2: u64 = 0xC2B2AE3D27D4EB4F;
const prime_3: u64 = 0x165667B19E3779F9;
const prime_4: u64 = 0x85EBCA77C2B2AE63;
const prime_5: u64 = 0x27D4EB2F165667C5;

/// XXH64 of `bytes` with `seed`.
pub fn xxh64(bytes: []const u8, seed: u64) u64 {
    var rest = bytes;
    var hash: u64 = seed +% prime_5;
    std.debug.assert(rest.len == bytes.len);
    if (bytes.len >= 32) {
        var acc: [4]u64 = .{ seed +% prime_1 +% prime_2, seed +% prime_2, seed, seed -% prime_1 };
        while (rest.len >= 32) : (rest = rest[32..]) {
            for (&acc, 0..) |*a, i| a.* = round(
                a.*,
                std.mem.readInt(u64, rest[i * 8 ..][0..8], .little),
            );
        }
        std.debug.assert(rest.len < 32);
        std.debug.assert(rest.len == bytes.len % 32);
        hash = std.math.rotl(
            u64,
            acc[0],
            1,
        ) +% std.math.rotl(
            u64,
            acc[1],
            7,
        ) +% std.math.rotl(u64, acc[2], 12) +% std.math.rotl(u64, acc[3], 18);
        for (acc) |a| hash = (hash ^ round(0, a)) *% prime_1 +% prime_4;
    }
    hash +%= bytes.len;
    while (rest.len >= 8) : (rest = rest[8..]) {
        hash ^= round(0, std.mem.readInt(u64, rest[0..8], .little));
        hash = std.math.rotl(u64, hash, 27) *% prime_1 +% prime_4;
    }
    std.debug.assert(rest.len < 8);
    if (rest.len >= 4) {
        hash ^= @as(u64, std.mem.readInt(u32, rest[0..4], .little)) *% prime_1;
        hash = std.math.rotl(u64, hash, 23) *% prime_2 +% prime_3;
        rest = rest[4..];
    }
    std.debug.assert(rest.len < 4);
    for (rest) |byte| {
        hash ^= @as(u64, byte) *% prime_5;
        hash = std.math.rotl(u64, hash, 11) *% prime_1;
    }
    hash ^= hash >> 33;
    hash *%= prime_2;
    hash ^= hash >> 29;
    hash *%= prime_3;
    hash ^= hash >> 32;
    return hash;
}

fn round(acc: u64, lane: u64) u64 {
    return std.math.rotl(u64, acc +% lane *% prime_2, 31) *% prime_1;
}

test "fuzz: both digests equal the standard library's" {
    // Fuzzed with `zig build fuzz --fuzz`. Without it, the corpus runs once.
    try std.testing.fuzz({}, fuzzOne, .{ .corpus = &corpus });
}

/// Checks both digests of the input against the standard library's, with the input hashed in two
/// parts split at a fuzzed point, so the parts must join.
fn fuzzOne(_: void, smith: *std.testing.Smith) anyerror!void {
    var input_buffer: [1024]u8 = undefined;
    const input = input_buffer[0..smith.slice(&input_buffer)];
    const split = smith.value(u16) % (input.len + 1);
    try std.testing.expectEqual(
        std.hash.XxHash64.hash(0x4d659218e32a3268, input),
        xxh64(input, 0x4d659218e32a3268),
    );
    try std.testing.expectEqual(std.hash.XxHash64.hash(0, input), xxh64(input, 0));
    var want: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(input, &want, .{});
    try std.testing.expectEqual(want, sha256(&.{ input[0..split], input[split..] }));
}

/// The corpus: one input of each length that crosses the 32-byte stripe, the 8- and 4-byte tails,
/// and SHA-256's 55, 56, 63, and 64-byte padding cases, split at a third, as `fuzzOne` reads it
/// through `Smith` (the length as a little-endian u32, the bytes, then the split as a u64).
const corpus = blk: {
    @setEvalBranchQuota(20_000);
    const lengths = [_]u32{
        0,
        1,
        3,
        4,
        5,
        7,
        8,
        9,
        31,
        32,
        33,
        39,
        40,
        55,
        56,
        57,
        63,
        64,
        65,
        96,
        119,
        120,
        127,
        128,
        129,
        200,
    };
    var entries: [lengths.len][]const u8 = undefined;
    for (lengths, &entries) |n, *entry| {
        var bytes: [n]u8 = undefined;
        for (&bytes, 0..) |*b, i| b.* = @truncate(i *% 131 +% 7);
        const encoded = std.mem.toBytes(std.mem.nativeToLittle(u32, n)) ++ bytes ++
            std.mem.toBytes(std.mem.nativeToLittle(u64, n / 3));
        const final = encoded;
        entry.* = &final;
    }
    const final = entries;
    break :blk final;
};
