//! Conformance lab for `bindings/zig/core/login.zig` against `specs/013-login/tla/Login.tla`.
//!
//! Usage: login_lab <graph.dot>
//!
//! Walks the real module along every edge of TLC's state graph (the shortest path to the edge's
//! source, then the edge) and along seeded random walks. Each process of the model has its own
//! `login.State`, and the lab rebuilds the world the model records (the issuer, the gateway, the
//! saved login, the lock) from the plans `step` returns, since the host acts on plans and nothing
//! else. A token is named by its generation. After each step it compares the two through
//! `refines`. A mismatch prints the path and exits 1. Same mechanism as `inbox_lab.zig`.
const std = @import("std");
const login = @import("login");
const graph = @import("graph");

/// The most processes a config may have (`ASSUME P \in 1..4` in the model).
const max_p = 4;

/// The model's `NoLogin`.
const no_login = 99;

const Lab = struct {
    cores: [max_p]login.State = @splat(.{}),
    dead: [max_p]bool = @splat(false),
    /// Whether each process found the lock naming it before it redeems, as the host checks.
    verified: [max_p]bool = @splat(false),
    /// The refresh token each process's last plan asked to redeem.
    redeem: [max_p]?login.Token = @splat(null),
    gen: u32 = 0,
    spent: u32 = 0,
    login_revoked: bool = false,
    revoked: u32 = 0,
    expired: u32 = 0,
    unreachable_issuer: bool = false,
    saved: ?login.Token = 0,
    lock: u32 = 0,
    paused: u32 = 0,
    stale: u32 = 0,
    excused: u32 = 0,
    env_used: u32 = 0,
    redundant: bool = false,
    stale_adopt: bool = false,
    bad_reuse: bool = false,
    refused_own: bool = false,
    broke: bool = false,
    signed_out: bool = false,
    n: usize,

    fn has(set: u32, t: login.Token) bool {
        return t < 32 and set & (@as(u32, 1) << @intCast(t)) != 0;
    }

    /// The model's `Accepts`: the gateway takes only the newest live token.
    fn accepts(lab: Lab, t: ?login.Token) bool {
        const v = t orelse return false;
        return !lab.login_revoked and v == lab.gen and !has(
            lab.revoked,
            v,
        ) and !has(lab.expired, v);
    }

    fn bit(t: anytype) u32 {
        std.debug.assert(t < 32);
        return @as(u32, 1) << @intCast(t);
    }

    /// The host lets go of the lock file only when it names `p`.
    fn release(lab: *Lab, p: usize) void {
        if (lab.lock == p + 1) lab.lock = 0;
    }

    fn answer(lab: Lab, p: usize) login.Event {
        return .{ .answered = if (lab.accepts(lab.cores[p].held)) .ok else .unauthorized };
    }

    /// Carries out the host's part of a plan for process `p`. Returns false for a plan the host
    /// cannot carry out in this phase of the model.
    fn carry(lab: *Lab, p: usize, plan: login.Plan) bool {
        switch (plan) {
            .none => return false,
            .read => if (lab.cores[p].phase != .rechecking) return false,
            .send, .lock, .done, .fail => {},
            .redeem => |t| lab.redeem[p] = t,
            .save => {},
            .resend, .release_fail => lab.release(p),
            .delete_fail => {
                lab.refused_own = lab.refused_own or lab.saved == lab.cores[p].redeemed;
                lab.saved = null;
                lab.release(p);
            },
        }
        return true;
    }

    /// A waiter breaks the lock of a dead or paused holder and takes it, as `Break` in the model.
    fn breakLock(lab: *Lab, p: usize) bool {
        if (lab.lock == 0) return false;
        const h: usize = lab.lock - 1;
        if (!lab.dead[h] and lab.paused & bit(h) == 0) return false;
        if (login.step(&lab.cores[p], .acquired) != .read) return false;
        const holder = pc(lab.*, h);
        if (std.mem.eql(u8, holder, "saving")) lab.excused |= bit(lab.cores[h].redeemed.?);
        if (std.mem.eql(u8, holder, "posting")) lab.stale |= bit(h);
        lab.lock = @intCast(p + 1);
        lab.broke = true;
        return true;
    }

    /// The issuer redeems the refresh token `p` asked for, as `Redeem` in the model.
    fn redeemAt(lab: *Lab, p: usize) bool {
        if (!lab.verified[p]) return false;
        const r = lab.redeem[p] orelse return false;
        lab.verified[p] = false;
        lab.redundant = lab.redundant or lab.accepts(r);
        const event: login.Event = if (lab.unreachable_issuer)
            .unreachable_issuer
        else if (lab.login_revoked or has(lab.spent, r)) blk: {
            const excused = has(lab.excused, r) or lab.stale & bit(p) != 0;
            lab.bad_reuse = lab.bad_reuse or (has(lab.spent, r) and !excused);
            lab.login_revoked = true;
            break :blk .refused;
        } else blk: {
            lab.gen += 1;
            lab.spent |= bit(r);
            if (lab.stale & bit(p) != 0) lab.excused |= bit(r);
            break :blk .{ .redeemed = lab.gen };
        };
        const plan = login.step(&lab.cores[p], event);
        return plan != .none and lab.carry(p, plan);
    }

    /// The issuer commits the redemption and the reply never arrives, as `LostReply`.
    fn lostReply(lab: *Lab, p: usize) bool {
        if (!lab.verified[p]) return false;
        const r = lab.redeem[p] orelse return false;
        lab.verified[p] = false;
        lab.redundant = lab.redundant or lab.accepts(r);
        lab.gen += 1;
        lab.spent |= bit(r);
        lab.excused |= bit(r);
        lab.env_used += 1;
        const plan = login.step(&lab.cores[p], .unreachable_issuer);
        return plan == .release_fail and lab.carry(p, plan);
    }

    /// The saved login read under the lock, by generation.
    fn readSaved(lab: Lab) ?login.Saved {
        const t = lab.saved orelse return null;
        return .{ .token = t, .expired = has(lab.expired, t) };
    }

    /// Applies one environment action, or returns null for a process's own step.
    fn applyEnv(lab: *Lab, label: []const u8) ?bool {
        if (std.mem.eql(u8, label, "Idle")) return true;
        if (std.mem.eql(u8, label, "RevokeNewest")) {
            lab.revoked |= bit(lab.gen);
            lab.env_used += 1;
            return true;
        }
        if (std.mem.eql(u8, label, "ExpireNewest")) {
            lab.expired |= bit(lab.gen);
            lab.env_used += 1;
            return true;
        }
        if (std.mem.eql(u8, label, "Unreach")) {
            lab.unreachable_issuer = true;
            lab.env_used += 1;
            return true;
        }
        if (std.mem.eql(u8, label, "SignOut")) {
            lab.saved = null;
            lab.signed_out = true;
            lab.revoked |= bit(lab.gen);
            lab.env_used += 1;
            return true;
        }
        const p: usize = argument(label) - 1;
        const core = &lab.cores[p];
        if (prefixed(label, "Kill(")) {
            if (core.phase == .saving) lab.excused |= bit(core.redeemed.?);
            lab.dead[p] = true;
            lab.env_used += 1;
            return true;
        }
        if (prefixed(label, "Pause(")) {
            if (lab.lock != p + 1) return false;
            lab.paused |= bit(p);
            lab.env_used += 1;
            return true;
        }
        if (prefixed(label, "LostReply(")) return lab.lostReply(p);
        if (prefixed(label, "SaveFail(")) {
            if (core.phase != .saving) return false;
            lab.excused |= bit(core.redeemed.?);
            lab.env_used += 1;
            const plan = login.step(core, .saved);
            return plan == .resend and lab.carry(p, plan);
        }
        return null;
    }

    /// Applies one model action. Returns false when a plan contradicts the action.
    fn apply(lab: *Lab, label: []const u8) bool {
        if (lab.applyEnv(label)) |ok| return ok;
        const p: usize = argument(label) - 1;
        const core = &lab.cores[p];
        if (prefixed(label, "Break(")) return lab.breakLock(p);
        if (prefixed(label, "Verify(")) {
            if (core.phase != .redeeming or lab.verified[p]) return false;
            if (lab.lock == p + 1) {
                lab.verified[p] = true;
                return true;
            }
            const plan = login.step(core, .lock_lost);
            return plan == .fail and lab.carry(p, plan);
        }
        if (prefixed(label, "Redeem(")) return lab.redeemAt(p);
        if (prefixed(label, "Recheck(")) {
            if (core.phase != .rechecking) return false;
            const plan = login.step(core, .{ .read = lab.readSaved() });
            return plan != .none and lab.carry(p, plan);
        }
        if (prefixed(label, "Start(")) {
            const plan = login.step(core, .{ .loaded = lab.saved });
            return (plan == .send or plan == .fail) and lab.carry(p, plan);
        }
        if (prefixed(label, "Send(") or prefixed(label, "Replay(")) {
            const plan = login.step(core, lab.answer(p));
            return plan != .none and lab.carry(p, plan);
        }
        if (prefixed(label, "TakeLock(")) {
            if (lab.lock != 0 or login.step(core, .acquired) != .read) return false;
            lab.lock = @intCast(p + 1);
            return true;
        }
        if (prefixed(label, "Decide(")) {
            const read = lab.readSaved();
            const plan = login.step(core, .{ .read = read });
            if (plan == .resend) lab.stale_adopt = lab.stale_adopt or read.?.expired;
            return plan != .none and lab.carry(p, plan);
        }
        if (prefixed(label, "Save(")) {
            const got = core.got orelse return false;
            const plan = login.step(core, .saved);
            if (plan != .resend) return false;
            lab.saved = got;
            return lab.carry(p, plan);
        }
        std.debug.panic("unmapped action {s}", .{label});
    }
};

fn prefixed(label: []const u8, prefix: []const u8) bool {
    return std.mem.startsWith(u8, label, prefix);
}

/// The process number in a label such as `Send(2)`.
fn argument(label: []const u8) u32 {
    const open = std.mem.indexOfScalar(
        u8,
        label,
        '(',
    ) orelse std.debug.panic("bad label {s}", .{label});
    return std.fmt.parseInt(
        u32,
        label[open + 1 .. label.len - 1],
        10,
    ) catch std.debug.panic("bad label {s}", .{label});
}

/// The model's `pc` for process `p`: `dead`, or the module's phase under the model's names.
fn pc(lab: Lab, p: usize) []const u8 {
    if (lab.dead[p]) return "dead";
    return switch (lab.cores[p].phase) {
        .sent => "idle",
        .resent => "replay",
        .rechecking => "recheck",
        .redeeming => if (lab.verified[p]) "posting" else "redeeming",
        else => |phase| @tagName(phase),
    };
}

fn token(t: ?login.Token) u32 {
    return if (t) |v| @intCast(v) else no_login;
}

fn mask(value: []const u8) u32 {
    var out: u32 = 0;
    var items = std.mem.tokenizeAny(u8, value, "{}, ");
    while (items.next()) |item| out |= @as(
        u32,
        1,
    ) << @intCast(
        std.fmt.parseInt(
            u5,
            item,
            10,
        ) catch std.debug.panic("{s} is not a set of numbers", .{value}),
    );
    return out;
}

/// A set of process numbers as a mask of process indices: `{1, 3}` is bits 0 and 2.
fn procMask(value: []const u8) u32 {
    const numbers = mask(value);
    std.debug.assert(numbers & 1 == 0);
    return numbers >> 1;
}

fn tupleInt(value: []const u8, k: usize) u32 {
    return std.fmt.parseInt(
        u32,
        graph.element(value, k),
        10,
    ) catch std.debug.panic("{s} is not a tuple of numbers", .{value});
}

/// The refinement mapping: `pc`, `held`, `rejected`, `read`, `got`, and `resends` are the
/// module's state, with `posting` the host's check of the lock. Every other variable except
/// `peek`, which only a planted model defect reads, is the world rebuilt from plans.
fn refines(lab: Lab, node: graph.Node) ?[]const u8 {
    for (0..lab.n) |p| {
        const core = lab.cores[p];
        if (!std.mem.eql(u8, pc(lab, p), graph.element(node.get("pc"), p))) return "pc";
        if (token(core.held) != tupleInt(node.get("held"), p)) return "held";
        if (token(core.rejected) != tupleInt(node.get("rejected"), p)) return "rejected";
        if (token(core.got) != tupleInt(node.get("got"), p)) return "got";
        if (token(core.redeemed) != tupleInt(node.get("read"), p)) return "read";
        if (core.resends != tupleInt(node.get("resends"), p)) return "resends";
    }
    if (lab.gen != node.int("gen")) return "gen";
    if (lab.spent != mask(node.get("spent"))) return "spent";
    if (lab.revoked != mask(node.get("revoked"))) return "revoked";
    if (lab.expired != mask(node.get("expired"))) return "expired";
    if (lab.login_revoked != node.boolean("loginRevoked")) return "loginRevoked";
    if (lab.unreachable_issuer != node.boolean("unreachable")) return "unreachable";
    if (token(lab.saved) != node.int("saved")) return "saved";
    if (lab.lock != node.int("lock")) return "lock";
    if (lab.paused != procMask(node.get("paused"))) return "paused";
    if (lab.stale != procMask(node.get("stale"))) return "stale";
    if (lab.excused != mask(node.get("excused"))) return "excused";
    if (lab.env_used != node.int("envUsed")) return "envUsed";
    if (lab.redundant != node.boolean("redundant")) return "redundant";
    if (lab.stale_adopt != node.boolean("staleAdopt")) return "staleAdopt";
    if (lab.bad_reuse != node.boolean("badReuse")) return "badReuse";
    if (lab.refused_own != node.boolean("refusedOwn")) return "refusedOwn";
    if (lab.broke != node.boolean("broke")) return "broke";
    if (lab.signed_out != node.boolean("signedOut")) return "signedOut";
    return null;
}

const Failure = error{Mismatch};

fn replay(g: graph.Graph, path: []const usize) Failure!void {
    const first = g.nodes[g.initials[0]];
    var lab: Lab = .{ .n = graph.tupleLen(first.get("pc")) };
    if (refines(lab, first)) |field| return report(g, path, 0, field, lab);
    for (path, 1..) |e, i| {
        const edge = g.edges[e];
        if (!lab.apply(edge.label)) return report(g, path, i, "plan", lab);
        if (refines(lab, g.nodes[edge.to])) |field| return report(g, path, i, field, lab);
    }
}

fn report(g: graph.Graph, path: []const usize, at: usize, field: []const u8, lab: Lab) Failure {
    std.debug.print("MISMATCH on {s} after {d} steps:", .{ field, at });
    for (path[0..at]) |e| std.debug.print(" {s}", .{g.edges[e].label});
    std.debug.print(
        "\n  module: gen={d} saved={d} lock={d}\n",
        .{ lab.gen, token(lab.saved), lab.lock },
    );
    for (0..lab.n) |p| std.debug.print(
        "  process {d}: {s} held={d} rejected={d} got={d} resends={d}\n",
        .{
            p + 1,
            pc(lab, p),
            token(lab.cores[p].held),
            token(lab.cores[p].rejected),
            token(lab.cores[p].got),
            lab.cores[p].resends,
        },
    );
    if (at > 0) {
        const node = g.nodes[g.edges[path[at - 1]].to];
        std.debug.print(
            "  model:  gen={s} saved={s} lock={s} pc={s} held={s}\n",
            .{
                node.get("gen"),
                node.get("saved"),
                node.get("lock"),
                node.get("pc"),
                node.get("held"),
            },
        );
    }
    return error.Mismatch;
}

/// The shortest path from the initial state to `target`, written into `out`.
fn pathInto(
    g: graph.Graph,
    out: *std.ArrayList(usize),
    arena: std.mem.Allocator,
    target: usize,
) !void {
    out.clearRetainingCapacity();
    var at = target;
    while (g.parent[at]) |e| : (at = g.edges[e].from) try out.append(arena, e);
    if (!g.nodes[at].initial) return error.Unreachable;
    std.mem.reverse(usize, out.items);
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) {
        std.debug.print("usage: login_lab <graph.dot>\n", .{});
        std.process.exit(2);
    }
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(1 << 30));
    const g = try graph.Graph.parse(arena, text);
    if (g.initials.len != 1) return error.OneInitialState;
    if (graph.tupleLen(g.nodes[g.initials[0]].get("pc")) > max_p) return error.TooManyProcesses;

    // Every edge, by the shortest path to its source.
    var walked: usize = 0;
    var path: std.ArrayList(usize) = .empty;
    for (g.edges, 0..) |edge, e| {
        try pathInto(g, &path, arena, edge.from);
        try path.append(arena, e);
        replay(g, path.items) catch std.process.exit(1);
        walked += 1;
    }

    // Seeded random walks, preferring edges taken less often.
    var rng: std.Random.DefaultPrng = .init(20261119);
    const random = rng.random();
    const taken = try arena.alloc(u32, g.edges.len);
    @memset(taken, 0);
    var walks: usize = 0;
    while (walks < 1000) : (walks += 1) {
        path.clearRetainingCapacity();
        var at = g.initials[0];
        for (0..60) |_| {
            const out = g.outgoing[at];
            if (out.len == 0) break;
            var total: f64 = 0;
            for (out) |e| total += 1.0 / @as(f64, @floatFromInt(1 + taken[e]));
            var pick = random.float(f64) * total;
            const chosen = for (out) |e| {
                pick -= 1.0 / @as(f64, @floatFromInt(1 + taken[e]));
                if (pick <= 0) break e;
            } else out[out.len - 1];
            taken[chosen] += 1;
            try path.append(arena, chosen);
            at = g.edges[chosen].to;
        }
        replay(g, path.items) catch std.process.exit(1);
    }
    std.debug.print(
        "conformance: {d} states, {d} edges walked, {d} random walks of up to 60 steps\n",
        .{ g.nodes.len, walked, walks },
    );
}
