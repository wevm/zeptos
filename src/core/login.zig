//! One process's side of a subscription login shared by every `zeptos` process of one user: what it
//! does with the saved login after the provider answers a request with 401. The host reports an
//! event, `step` answers with a `Plan`, and the host carries out the plan: it loads and saves the
//! login file, takes and drops its lock, sends the request, and redeems the refresh token at the
//! issuer. Pure: no I/O, no clock, no allocation. The host names each access token by a `Token`
//! it derives from the token's bytes, and reads the refresh deadline against its own clock.
//!
//! Model: `specs/013-login/tla/Login.tla`. Laws: `specs/013-login/README.md` (G1 to G5). Each rule
//! below names its law. After a 401 a process takes the lock and reads the login again. It rotates
//! only when the saved access token is the rejected one or is past its refresh deadline, and
//! otherwise adopts it. Either way the request goes once more, and a second 401 fails it.
//!
//! One rule serves the Claude and ChatGPT lanes (`specs/013-login/README.md`, Decisions).
//!
//! A process checks that the lock still names it before it redeems (G6), since a waiter breaks
//! a stale lock file. A refusal reads
//! the login again and deletes it only when it still holds the refused token (G4), so a login
//! another process saved meanwhile is adopted instead.
const std = @import("std");

/// An access token, as the host names it: equal tokens have equal names.
pub const Token = u64;

/// The login file the host read under the lock.
pub const Saved = struct {
    token: Token,
    /// The access token is past its refresh deadline by the host's clock.
    expired: bool,
};

pub const Phase = enum(u8) {
    /// The process has not loaded the login.
    new,
    /// The request went out with the loaded access token.
    sent,
    /// A 401 came back, and the process waits for the lock.
    waitlock,
    /// The process holds the lock and reads the login.
    locked,
    /// The process holds the lock and redeems the refresh token.
    redeeming,
    /// The process saves what the issuer returned.
    saving,
    /// The issuer refused the refresh token, and the process reads the login again.
    rechecking,
    /// The request went out once more.
    resent,
    /// The request was answered.
    done,
    /// The request failed.
    failed,
};

pub const State = struct {
    phase: Phase = .new,
    /// The access token the request goes out with.
    held: ?Token = null,
    /// The access token the 401 rejected.
    rejected: ?Token = null,
    /// The access token of the login whose refresh token went to the issuer.
    redeemed: ?Token = null,
    /// What the issuer returned for the redeemed refresh token.
    got: ?Token = null,
    /// How many times the request went out again.
    resends: u8 = 0,
};

pub const Event = union(enum) {
    /// The host loaded the login file, or found none.
    loaded: ?Token,
    /// The provider answered the request.
    answered: enum { ok, unauthorized },
    /// The host took the login's lock.
    acquired,
    /// The host read the login file under the lock, or found none.
    read: ?Saved,
    /// Before redeeming, the host found that the lock no longer names this process.
    lock_lost,
    /// The issuer redeemed the refresh token and returned a new login.
    redeemed: Token,
    /// The issuer refused the refresh token: it revoked the login.
    refused,
    /// The issuer could not be reached, timed out, or its reply was lost, or the host could not
    /// make room to save the reply.
    unreachable_issuer,
    /// The host saved the new login, or failed to and keeps it only in memory.
    saved,
};

pub const Failure = enum {
    /// No saved login: `zeptos login` is needed.
    signed_out,
    /// The request was rejected after its one resend.
    unauthorized,
    /// The issuer could not be reached. The saved login stays.
    unreachable_issuer,
    /// A waiter broke the lock before the redemption. The saved login stays.
    lock_lost,
};

pub const Plan = union(enum) {
    none,
    /// Send the request with the held access token.
    send,
    /// Take the login's lock.
    lock,
    /// Read the login file, under the lock or after a refusal.
    read,
    /// Redeem the refresh token of the login whose access token this is.
    redeem: Token,
    /// Save the login the issuer returned.
    save: Token,
    /// Drop the lock and send the request once more with the held access token.
    resend,
    /// End with the answer.
    done,
    /// End with this failure. The process holds no lock.
    fail: Failure,
    /// Drop the lock and end with this failure.
    release_fail: Failure,
    /// Delete the login file, drop the lock, and end signed out.
    delete_fail,
};

pub fn step(state: *State, event: Event) Plan {
    std.debug.assert(state.resends <= 1);
    std.debug.assert(state.phase == .new or state.held != null or state.phase == .failed);
    switch (event) {
        .loaded => |token| {
            if (state.phase != .new) return .none;
            const held = token orelse {
                state.phase = .failed;
                return .{ .fail = .signed_out };
            };
            state.held = held;
            state.phase = .sent;
            return .send;
        },
        .answered => |answer| return answered(state, answer == .ok),
        .acquired => {
            if (state.phase != .waitlock) return .none;
            state.phase = .locked;
            return .read;
        },
        .read => |read| {
            if (state.phase == .rechecking) return recheck(state, read);
            if (state.phase != .locked) return .none;
            return decide(state, read);
        },
        .redeemed => |token| {
            if (state.phase != .redeeming) return .none;
            state.got = token;
            state.phase = .saving;
            return .{ .save = token };
        },
        .lock_lost => {
            if (state.phase != .redeeming) return .none;
            // G6: a process that lost its lock never reaches the issuer.
            state.phase = .failed;
            return .{ .fail = .lock_lost };
        },
        .refused => {
            if (state.phase != .redeeming) return .none;
            state.phase = .rechecking;
            return .read;
        },
        .unreachable_issuer => {
            if (state.phase != .redeeming) return .none;
            state.phase = .failed;
            // G4: a failed redemption keeps the login, so only the issuer's refusal deletes it.
            return .{ .release_fail = .unreachable_issuer };
        },
        .saved => {
            if (state.phase != .saving) return .none;
            state.held = state.got;
            state.phase = .resent;
            return .resend;
        },
    }
}

/// The provider answered the request, `ok` or with 401.
fn answered(state: *State, ok: bool) Plan {
    std.debug.assert(state.resends <= 1);
    std.debug.assert(state.held != null or state.phase != .sent);
    switch (state.phase) {
        .sent => {
            if (ok) {
                state.phase = .done;
                return .done;
            }
            state.rejected = state.held;
            state.phase = .waitlock;
            return .lock;
        },
        .resent => {
            state.resends += 1;
            if (ok) {
                state.phase = .done;
                return .done;
            }
            // G5: one resend, and a second 401 ends the request.
            state.phase = .failed;
            return .{ .fail = .unauthorized };
        },
        else => return .none,
    }
}

/// Under the lock: rotate the login read, adopt it, or end signed out.
fn decide(state: *State, read: ?Saved) Plan {
    std.debug.assert(state.phase == .locked);
    std.debug.assert(state.rejected != null);
    const saved = read orelse {
        state.phase = .failed;
        return .{ .release_fail = .signed_out };
    };
    // G3: decide on the login read under the lock, never the one loaded before it.
    const seen = saved.token;
    // G1: rotate only a token the gateway rejected or one past its refresh deadline.
    // G2: and so adopt only a token before its deadline.
    if (seen == state.rejected.? or saved.expired) {
        state.redeemed = seen;
        state.phase = .redeeming;
        return .{ .redeem = seen };
    }
    state.held = saved.token;
    state.phase = .resent;
    return .resend;
}

/// After the issuer refused the refresh token of `state.redeemed`: the login read again.
fn recheck(state: *State, read: ?Saved) Plan {
    std.debug.assert(state.phase == .rechecking);
    std.debug.assert(state.redeemed != null);
    state.phase = .failed;
    const saved = read orelse return .{ .release_fail = .signed_out };
    // G4: delete only the login whose own refresh token the issuer refused.
    if (saved.token == state.redeemed.?) return .delete_fail;
    // G2: adopt a login another process saved meanwhile only before its deadline.
    if (saved.expired) return .{ .release_fail = .unauthorized };
    state.held = saved.token;
    state.phase = .resent;
    return .resend;
}
