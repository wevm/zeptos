//! What a model call costs at its provider's list price. Pure, with no allocation.
//!
//! A price is a text, so a host passes on what the catalog or a caller wrote and only this file
//! reads it: `INPUT/OUTPUT/CACHE_READ/CACHE_WRITE` in dollars for a million tokens, such as
//! `4/20/0.2/5`. A cache part may be missing or empty, and then costs what input costs. A longer
//! context may cost more: `2/10/0.2>272000:4/15/0.4` charges the second rates for a whole call
//! whose input, cached tokens included, passes 272,000 tokens.
//!
//! Costs add up in pico-dollars, millionths of a dollar for a million tokens, so the sums are exact.
const std = @import("std");
const assert = std.debug.assert;
const Usage = @import("protocol/anthropic_messages.zig").Usage;

/// The most rates one price holds: its own and those of longer contexts.
const max_tiers = 4;
/// The highest rate, a million dollars for a million tokens. It keeps a call's cost in a u64.
const max_rate: u64 = 1_000_000 * 1_000_000;

/// Pico-dollars for one token of each kind.
const Rates = struct { input: u64, output: u64, cache_read: u64, cache_write: u64 };

pub const Price = struct {
    tiers: [max_tiers]struct { above: u64 = 0, rates: Rates = undefined } = @splat(.{}),
    count: u8,

    /// Reads a price's text, or null when it has another form.
    pub fn parse(text: []const u8) ?Price {
        var price: Price = .{ .count = 0 };
        var parts = std.mem.splitScalar(u8, text, '>');
        while (parts.next()) |part| : (price.count += 1) {
            if (price.count == max_tiers) return null;
            const tier = &price.tiers[price.count];
            tier.* = .{};
            var written = part;
            if (price.count > 0) {
                const at = std.mem.findScalar(u8, part, ':') orelse return null;
                tier.above = std.fmt.parseInt(u32, part[0..at], 10) catch return null;
                if (tier.above <= price.tiers[price.count - 1].above) return null;
                written = part[at + 1 ..];
            }
            tier.rates = readRates(written) orelse return null;
        }
        assert(price.count > 0);
        return price;
    }

    /// The cost of one call in pico-dollars.
    pub fn of(price: *const Price, usage: Usage) u64 {
        assert(price.count > 0);
        assert(price.count <= max_tiers);
        const context = usage.input_tokens +| usage.cache_read_tokens +| usage.cache_write_tokens;
        var rates = price.tiers[0].rates;
        for (price.tiers[1..price.count]) |tier| if (context > tier.above) {
            rates = tier.rates;
        };
        return usage.input_tokens *| rates.input +| usage.output_tokens *| rates.output +|
            usage.cache_read_tokens *| rates.cache_read +|
            usage.cache_write_tokens *| rates.cache_write;
    }
};

fn readRates(text: []const u8) ?Rates {
    var parts = std.mem.splitScalar(u8, text, '/');
    const input = readRate(parts.first()) orelse return null;
    const output = readRate(parts.next() orelse return null) orelse return null;
    const cache_read = parts.next() orelse "";
    const cache_write = parts.next() orelse "";
    if (parts.next() != null) return null;
    return .{
        .input = input,
        .output = output,
        .cache_read = if (cache_read.len == 0) input else readRate(cache_read) orelse return null,
        .cache_write = if (cache_write.len == 0) input else readRate(cache_write) orelse return null,
    };
}

/// Dollars with at most six decimals, as pico-dollars for a token.
fn readRate(text: []const u8) ?u64 {
    const dot = std.mem.findScalar(u8, text, '.') orelse text.len;
    const whole = std.fmt.parseInt(u32, text[0..dot], 10) catch return null;
    var rate = @as(u64, whole) * 1_000_000;
    if (dot < text.len) {
        const decimals = text[dot + 1 ..];
        if (decimals.len == 0 or decimals.len > 6) return null;
        var unit: u64 = 100_000;
        for (decimals) |digit| {
            if (!std.ascii.isDigit(digit)) return null;
            rate += (digit - '0') * unit;
            unit /= 10;
        }
    }
    return if (rate > max_rate) null else rate;
}

/// Writes pico-dollars as dollars, a JSON number without an exponent or trailing zeros.
pub fn write(out: *@import("json.zig").Out, pico: u64) @import("json.zig").Error!void {
    const dollar = 1_000_000_000_000;
    try out.int(pico / dollar);
    var rest = pico % dollar;
    if (rest == 0) return;
    try out.byte('.');
    var unit: u64 = dollar / 10;
    // Each turn takes one of twelve decimals.
    while (rest > 0) : (unit /= 10) {
        assert(unit > 0);
        try out.byte('0' + @as(u8, @intCast(rest / unit)));
        rest %= unit;
    }
}
