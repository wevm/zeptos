//! The saved subscription logins in `<home>`: `claude.json` authorizes the anthropic provider and
//! `chatgpt.json` the codex harness's ChatGPT lane in place of an API key, each shared by every
//! `zeptos` process of one user. The file is the login record: `version` 1, `access_token`,
//! `refresh_token`, and `expires_at_ms`.
//!
//! After the provider answers 401, `Login.recover` runs `bindings/zig/core/login.zig` (`specs/013-login`, G1
//! to G6): it takes an exclusive `flock` on `<name>.lock` and then the `node-lock` file that
//! `zeptos/login` takes, so Node processes are excluded too (`takeLock`), waiting at most
//! `lock_wait_ms` for both, reads the file again, and either adopts the access token another
//! process saved or redeems the refresh token at the issuer and saves what it returns. Before it
//! redeems it checks that the `node-lock` still names it and stamps it (`owns`), and writes the
//! temporary file the reply goes into (`reserve`), so a full disk fails the refresh before the
//! refresh token is spent. The save then overwrites that file with mode 0600, renames it, and
//! syncs the directory, so a power loss brings back no spent refresh token. The caller sends the request once more with the token `recover` leaves in `access`.
//!
//! The refresh request is a JSON body with `grant_type` `refresh_token`, the refresh token,
//! Claude Code's client id, and its scopes without `org:create_api_key`, sent to
//! `platform.claude.com/v1/oauth/token`. An issuer that answers 400 or 401 refused the refresh
//! token, and the login is read again and deleted only when it still holds that token (G4). Any
//! other failure keeps it. A save that fails after the issuer answered still resends with the new
//! tokens, which then live only in this process (`specs/013-login/README.md`, What no client can
//! close).
//!
//! A ChatGPT refresh is a request to `auth.openai.com/oauth/token` that reads the answer as
//! `redeemChatGpt` states, and keeps the login's `account_id`.
//!
//! `signIn` saves a Claude login with PKCE and S256, the authorization URL below, the code from
//! a redirect to a loopback listener or pasted as `code#state`, and the `authorization_code`
//! grant. `signOut` deletes the login, then revokes its refresh token at `<token_url>/revoke`.
//! A ChatGPT sign-in takes a listener on port 1455, else 1457, at `/auth/callback`, the
//! authorization URL below, a form-encoded code exchange, and an `id_token` that must name the
//! ChatGPT account. Its sign-out deletes the file and revokes nothing.
//!
//! Design choices: the rule of `bindings/zig/core/login.zig` decides. A token past its deadline
//! is refreshed after its 401, not before the request, and the scopes do not carry
//! `user:projects:*` grants forward. Each issuer call ends after `issuer_wait_ms`, below
//! `lock_wait_ms`, so a refresh that stalls under the lock releases it before a waiting process
//! gives up, and keeps the login as any other unreachable issuer does. A sign-in still waits for
//! its redirect with no time limit. A sign-in checks no profile, since the login record keeps no
//! account. A login lives in one file, not a revisioned envelope, so an
//! unfinished sign-in leaves nothing behind. A ChatGPT sign-in answers a request for another
//! path with 404 and keeps listening, as the Claude one does. It waits with no time limit, and
//! saves the login record with the account.
const std = @import("std");
const dialer = @import("dialer.zig");
const spawnPlain = @import("spawn.zig").plain;
const core = @import("core");
const engine = @import("engine");
const json = core.json;
const machine = core.login;

/// Where a sign-in is authorized and a code or refresh token redeemed, and as which client.
pub const Issuer = struct {
    /// Whose refresh request and answer: Claude's, or ChatGPT's with its account.
    kind: enum { claude, chatgpt } = .claude,
    authorize_url: []const u8,
    token_url: []const u8,
    /// The redirect of a sign-in whose code the user pastes.
    manual_redirect: []const u8,
    client_id: []const u8,
    /// The scopes a sign-in asks for.
    login_scope: []const u8,
    /// The scopes a refresh asks for.
    scope: []const u8,
    /// The loopback ports a sign-in listens on, the first free one in order. Empty takes any.
    callback_ports: []const u16 = &.{},
    /// The path the issuer redirects a sign-in to.
    callback_path: []const u8 = "/callback",
    /// The issuer's origin for a device code sign-in, as Codex CLI's `issuer`. Empty when the
    /// issuer offers none.
    device_url: []const u8 = "",
};

/// The Claude subscription issuer.
pub const claude: Issuer = .{
    .authorize_url = "https://claude.com/cai/oauth/authorize",
    .token_url = "https://platform.claude.com/v1/oauth/token",
    .manual_redirect = "https://platform.claude.com/oauth/code/callback",
    .client_id = "9d1c250a-e61b-44d9-88ed-5944d1962f5e",
    .login_scope = "org:create_api_key user:profile user:inference user:sessions:claude_code " ++
        "user:mcp_servers user:file_upload user:plugins",
    .scope = "user:profile user:inference user:sessions:claude_code user:mcp_servers " ++
        "user:file_upload user:plugins",
};

/// The ChatGPT issuer. A refresh posts to `<issuer>/oauth/token`.
pub const chatgpt: Issuer = .{
    .kind = .chatgpt,
    .authorize_url = "https://auth.openai.com/oauth/authorize",
    .token_url = "https://auth.openai.com/oauth/token",
    .manual_redirect = "",
    .client_id = "app_EMoamEEZ73f0CkXaXp7hrann",
    .login_scope = "openid profile email offline_access api.connectors.read api.connectors.invoke",
    .scope = "",
    .callback_ports = &.{ 1455, 1457 },
    .callback_path = "/auth/callback",
    .device_url = "https://auth.openai.com",
};

/// Where a process finds the shared login: the directory, the file name, and its issuer.
pub const Source = struct {
    home: []const u8,
    name: []const u8,
    issuer: Issuer,
};

/// Whether `url` is plain HTTP to a loopback address with a port. An issuer set through the
/// environment must be such a URL, so a variable cannot send refresh tokens to another host.
pub fn isLoopbackHttp(url: []const u8) bool {
    const uri = std.Uri.parse(url) catch return false;
    if (!std.ascii.eqlIgnoreCase(
        uri.scheme,
        "http",
    ) or uri.user != null or uri.password != null or uri.port == null) return false;
    var buffer: [std.Io.net.HostName.max_len]u8 = undefined;
    const host = (uri.host orelse return false).toRaw(&buffer) catch return false;
    return std.mem.eql(
        u8,
        host,
        "127.0.0.1",
    ) or std.ascii.eqlIgnoreCase(host, "localhost") or std.mem.eql(u8, host, "[::1]");
}

/// The longest wait for another process's refresh, in milliseconds.
pub const lock_wait_ms = 30_000;

/// The age of a `node-lock` stamp past which a waiter breaks the lock: an issuer call, which the
/// holder stamps before, plus 5,000 ms of slack for the save after it.
const stale_ms = issuer_wait_ms + 5_000;

/// A lock waiter's first and longest poll interval. Each wait is a random share, from half to all,
/// of an interval that doubles from the first to the longest.
const poll_first_ms = 20;
const poll_max_ms = 640;

comptime {
    std.debug.assert(stale_ms < lock_wait_ms);
    std.debug.assert(poll_first_ms < poll_max_ms);
}

pub const Record = struct {
    /// Owned by the allocator passed to `load`.
    access_token: []const u8,
    refresh_token: []const u8,
    expires_at_ms: i64,
    /// The ChatGPT account the tokens act for, sent as `chatgpt-account-id`. Empty for Claude.
    account_id: []const u8 = "",
};

pub const LoadError = error{ OutOfMemory, InvalidLogin };

/// The login saved as `name` in `dir`, or null when there is none. A file that is not a login
/// record, or names another version, is `error.InvalidLogin`.
pub fn load(
    arena: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    name: []const u8,
) LoadError!?Record {
    const bytes = dir.readFileAlloc(
        io,
        name,
        arena,
        .limited(64 << 10),
    ) catch |err| return switch (err) {
        error.FileNotFound => null,
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidLogin,
    };
    const Saved = struct {
        version: json.Uint(u32),
        access_token: json.String,
        refresh_token: ?json.String = null,
        expires_at_ms: ?json.Uint(u63) = null,
        account_id: ?json.String = null,
    };
    const record = json.parse(Saved, arena, bytes) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidLogin,
    };
    if (record.version.value != 1 or record.access_token.value.len == 0) return error.InvalidLogin;
    return .{
        .access_token = record.access_token.value,
        .refresh_token = if (record.refresh_token) |r| r.value else "",
        .expires_at_ms = if (record.expires_at_ms) |e| e.value else 0,
        .account_id = if (record.account_id) |a| a.value else "",
    };
}

/// The most bytes a saved login takes.
const record_bytes = 8192;

/// The random name of a lock's holder, in hexadecimal.
pub const Token = [token_len]u8;

/// Saves `record` as `name` in `dir` with mode 0600, through a temporary file of the holder
/// `token` and a rename, so a reader sees the old login or the new one whole.
fn save(
    io: std.Io,
    dir: std.Io.Dir,
    name: []const u8,
    lock: Lock,
    record: Record,
) !void {
    const reserved = try reserve(io, dir, name, &lock.token);
    errdefer discard(io, dir, reserved);
    try commit(io, name, lock, reserved, record, .fail);
    // A first sign-in made the home itself.
    settle(io, dir, "..");
}

/// A temporary file and its name, `<name>.<token>.tmp`. A holder that slept past its lease may
/// still write one while the lock's next holder writes another, so no two holders share a file.
const Reserved = struct { file: std.Io.File, path: [256]u8, len: u8 };

/// A temporary file older than this belongs to no live holder, since `lock_wait_ms` and the
/// issuer's deadline bound a refresh.
const leftover_ms = 10 * 60 * 1000;

/// A file with mode 0600, filled with `record_bytes` spaces and synced, so a later `commit`
/// overwrites blocks the file already holds. Owned by the caller, who passes it to `commit` or
/// `discard`. Deletes what holders that died left behind.
fn reserve(io: std.Io, dir: std.Io.Dir, name: []const u8, token: *const Token) !Reserved {
    sweep(io, dir, name);
    var reserved: Reserved = undefined;
    const path = try std.fmt.bufPrint(&reserved.path, "{s}.{s}.tmp", .{ name, token });
    reserved.len = @intCast(path.len);
    reserved.file = try dir.createFile(io, path, .{ .permissions = @fromBackingInt(0o600) });
    errdefer discard(io, dir, reserved);
    // Filled at run time, since a constant of spaces would put 8 KB into the binary.
    var blank: [record_bytes]u8 = undefined;
    @memset(&blank, ' ');
    try reserved.file.writePositionalAll(io, &blank, 0);
    try reserved.file.sync(io);
    return reserved;
}

/// Writes `record` into the reserved file, syncs it, and renames it to `name`. Closes the file on
/// success. An earlier holder that wakes later finds its own temporary file gone, so it cannot
/// rename an older login over this one. A holder that lost the lock itself fails with `.fail`, as
/// a sign-in, and leaves the login to the lock's next owner. With `.save` it still renames its
/// file, since no other process can learn the login it redeemed.
fn commit(
    io: std.Io,
    name: []const u8,
    lock: Lock,
    reserved: Reserved,
    record: Record,
    lost: enum { fail, save },
) !void {
    const dir = lock.dir;
    const file = reserved.file;
    var buffer: [record_bytes]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    // The login record, in its field order.
    try std.json.Stringify.value(
        .{
            .version = 1,
            .access_token = record.access_token,
            .refresh_token = record.refresh_token,
            .expires_at_ms = record.expires_at_ms,
            .account_id = if (record.account_id.len > 0) record.account_id else null,
        },
        .{},
        &w,
    );
    std.debug.assert(w.buffered().len <= record_bytes);
    try file.writePositionalAll(io, w.buffered(), 0);
    try file.setLength(io, w.buffered().len);
    try file.sync(io);
    const path = reserved.path[0..reserved.len];
    if (!deleteOthers(io, lock, name, path) and lost == .fail) return error.LockLost;
    try dir.rename(path, dir, name, io);
    file.close(io);
    settle(io, dir, ".");
}

/// Syncs the directory `path` of `dir`, so a power loss takes back no rename or deletion in it.
/// Every process already sees the change, so a file system that refuses the sync fails nothing.
fn settle(io: std.Io, dir: std.Io.Dir, path: []const u8) void {
    std.debug.assert(path.len > 0);
    // `iterate` opens it for reading, since an `O_PATH` handle refuses `fsync`.
    const self = dir.openDir(io, path, .{ .iterate = true }) catch |err|
        return if (err == error.Canceled) io.recancel();
    defer self.close(io);
    const file: std.Io.File = .{ .handle = self.handle, .flags = .{ .nonblocking = false } };
    file.sync(io) catch |err| if (err == error.Canceled) io.recancel();
}

/// Closes a reserved file and deletes it.
fn discard(io: std.Io, dir: std.Io.Dir, reserved: Reserved) void {
    reserved.file.close(io);
    dir.deleteFile(io, reserved.path[0..reserved.len]) catch {};
}

/// Deletes the temporary files of `name` that are older than `leftover_ms`.
fn sweep(io: std.Io, dir: std.Io.Dir, name: []const u8) void {
    std.debug.assert(name.len > 0);
    var home = dir.openDir(io, ".", .{ .iterate = true }) catch return;
    defer home.close(io);
    var it = home.iterate();
    while (it.next(io) catch return) |entry| {
        if (!isTemporary(entry.name, name)) continue;
        const stat = dir.statFile(io, entry.name, .{}) catch continue;
        if (ageMs(io, stat.mtime) > leftover_ms) dir.deleteFile(io, entry.name) catch {};
    }
}

/// Deletes every temporary file of `name` but `mine`, for the holder of `lock`. Whether it still
/// holds the lock then. Each file is listed before the check of the lock. The next owner creates its file
/// after it took the lock, so a holder that sleeps anywhere in here never deletes that file.
fn deleteOthers(io: std.Io, lock: Lock, name: []const u8, mine: []const u8) bool {
    std.debug.assert(name.len > 0);
    var home = lock.dir.openDir(io, ".", .{ .iterate = true }) catch return owns(io, lock, .stamp);
    defer home.close(io);
    var it = home.iterate();
    while (it.next(io) catch null) |entry| {
        if (!isTemporary(entry.name, name) or std.mem.eql(u8, entry.name, mine)) continue;
        if (!owns(io, lock, .check)) return false;
        lock.dir.deleteFile(io, entry.name) catch {};
    }
    return owns(io, lock, .stamp);
}

fn isTemporary(entry: []const u8, name: []const u8) bool {
    return std.mem.startsWith(u8, entry, name) and std.mem.endsWith(u8, entry, ".tmp");
}

/// The name `bindings/zig/core/login.zig` gives an access token: equal tokens have equal names.
fn tokenName(access: []const u8) machine.Token {
    return std.hash.Wyhash.hash(0, access);
}

pub const RecoverError = error{
    /// No saved login, or the issuer refused its refresh token: `zeptos login` is needed.
    SignedOut,
    /// The issuer could not be reached or answered something else, or the reply had no room on
    /// disk. The saved login stays.
    IssuerUnreachable,
    /// Another process held the lock past `lock_wait_ms`, or broke it before the redemption.
    LockTimeout,
    OutOfMemory,
};

/// One process's view of the shared login.
pub const Login = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// `source.home`, open until `deinit`.
    dir: std.Io.Dir,
    name: []const u8,
    issuer: Issuer,
    /// The access token requests go out with, owned by `gpa`.
    access: []u8,
    /// The saved login's `account_id`, owned by `gpa`. A refresh keeps it.
    account: []u8,

    /// The login `source` names, or null when it has none.
    pub fn open(
        gpa: std.mem.Allocator,
        io: std.Io,
        source: Source,
    ) (LoadError || error{NoHome})!?Login {
        const dir = std.Io.Dir.cwd().openDir(io, source.home, .{}) catch return error.NoHome;
        errdefer dir.close(io);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const record = try load(arena.allocator(), io, dir, source.name) orelse {
            dir.close(io);
            return null;
        };
        const access = try gpa.dupe(u8, record.access_token);
        errdefer gpa.free(access);
        return .{
            .gpa = gpa,
            .io = io,
            .dir = dir,
            .name = source.name,
            .issuer = source.issuer,
            .access = access,
            .account = try gpa.dupe(u8, record.account_id),
        };
    }

    pub fn deinit(self: *Login) void {
        self.gpa.free(self.access);
        self.gpa.free(self.account);
        self.dir.close(self.io);
    }

    /// After the provider rejected `access` with 401: leaves the token to send the request with
    /// once more in `access`, or fails. Blocks on the lock and the issuer.
    pub fn recover(self: *Login, client: *std.http.Client) RecoverError!void {
        std.debug.assert(self.access.len > 0);
        std.debug.assert(self.name.len > 0);
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var state: machine.State = .{ .phase = .sent, .held = tokenName(self.access) };
        var lock: ?Lock = null;
        defer if (lock) |f| unlock(self.io, f);
        // The temporary file the issuer's reply goes into, written before the redemption.
        var reserved: ?Reserved = null;
        defer if (reserved) |r| discard(self.io, self.dir, r);
        // What the plan refers to by token name: the login read under the lock, and the one
        // the issuer returned.
        var read: ?Record = null;
        var got: ?Record = null;
        var plan = machine.step(&state, .{ .answered = .unauthorized });
        while (true) plan = switch (plan) {
            .lock => blk: {
                lock = try takeLock(self.io, self.dir, arena, self.name);
                break :blk machine.step(&state, .acquired);
            },
            .read => blk: {
                read = load(arena, self.io, self.dir, self.name) catch null;
                const saved: ?machine.Saved = if (read) |r| .{ .token = tokenName(r.access_token), .expired = r.expires_at_ms <= std.Io.Clock.real.now(self.io).toMilliseconds() } else null;
                break :blk machine.step(&state, .{ .read = saved });
            },
            .redeem => blk: {
                // The file comes before the check, so a sign-out during a sleep between the two
                // either deletes the file or fails the check.
                reserved = reserve(self.io, self.dir, self.name, &lock.?.token) catch
                    break :blk machine.step(&state, .unreachable_issuer);
                // G6: a holder whose lock a waiter broke never reaches the issuer.
                if (!owns(self.io, lock.?, .stamp)) break :blk machine.step(&state, .lock_lost);
                const event: machine.Event = if (self.redeem(arena, client, read.?)) |r| ok: {
                    got = r;
                    break :ok .{ .redeemed = tokenName(r.access_token) };
                } else |err| switch (err) {
                    error.Refused => .refused,
                    else => .unreachable_issuer,
                };
                break :blk machine.step(&state, event);
            },
            .save => blk: {
                // A failed save keeps the new login in this process for the resend, since no other
                // process can learn it (G3). So does a save that a sign-in, a sign-out, or
                // another refresh overtook, whose login stays as they left it.
                if (commit(self.io, self.name, lock.?, reserved.?, got.?, .save)) |_| {
                    reserved = null;
                } else |_| {}
                break :blk machine.step(&state, .saved);
            },
            .resend => {
                const access = if (got) |g| g.access_token else read.?.access_token;
                const owned = try self.gpa.dupe(u8, access);
                self.gpa.free(self.access);
                self.access = owned;
                return;
            },
            .delete_fail => {
                // G4: a holder whose lock a waiter broke leaves the login to the lock's owner, which
                // may be about to save the token's successor.
                if (owns(self.io, lock.?, .check)) self.dir.deleteFile(self.io, self.name) catch {};
                return error.SignedOut;
            },
            .fail, .release_fail => |failure| return switch (failure) {
                .signed_out, .unauthorized => error.SignedOut,
                .unreachable_issuer => error.IssuerUnreachable,
                .lock_lost => error.LockTimeout,
            },
            .none, .send, .done => unreachable,
        };
    }

    /// Redeems the refresh token of `saved` at the issuer. `error.Refused` revokes the login.
    fn redeem(
        self: *Login,
        arena: std.mem.Allocator,
        client: *std.http.Client,
        saved: Record,
    ) error{ Refused, Unreachable, OutOfMemory }!Record {
        // Only a build with the openai family links the ChatGPT refresh.
        if (engine.serves(.codex) and self.issuer.kind == .chatgpt) return self.redeemChatGpt(
            arena,
            client,
            saved,
        );
        const refresh_token = saved.refresh_token;
        const body = std.json.Stringify.valueAlloc(
            arena,
            .{
                .grant_type = "refresh_token",
                .refresh_token = refresh_token,
                .client_id = self.issuer.client_id,
                .scope = self.issuer.scope,
            },
            .{},
        ) catch return error.OutOfMemory;
        const answer = post(
            arena,
            client,
            self.issuer.token_url,
            "application/json",
            body,
        ) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Unreachable,
        };
        if (answer.status == 400 or answer.status == 401) return error.Refused;
        if (answer.status != 200) return error.Unreachable;
        const Tokens = struct {
            access_token: json.String,
            refresh_token: json.String,
            expires_in: json.Uint(u32),
        };
        const tokens = json.parse(Tokens, arena, answer.body) catch return error.Unreachable;
        if (tokens.access_token.value.len == 0 or
            tokens.expires_in.value == 0) return error.Unreachable;
        return .{
            .access_token = tokens.access_token.value,
            .refresh_token = tokens.refresh_token.value,
            .expires_at_ms = std.Io.Clock.real.now(
                self.io,
            ).toMilliseconds() + @as(i64, tokens.expires_in.value) * std.time.ms_per_s,
        };
    }

    /// The ChatGPT refresh, a JSON body of the client id and refresh token. A 401, or one of four
    /// terminal codes, refuses the refresh token. A missing `refresh_token` keeps the saved one,
    /// and a missing `expires_in` takes the access token's JWT `exp`. A token with neither has no
    /// known deadline. An `id_token` that names another account is not adopted.
    fn redeemChatGpt(
        self: *Login,
        arena: std.mem.Allocator,
        client: *std.http.Client,
        saved: Record,
    ) error{ Refused, Unreachable, OutOfMemory }!Record {
        const body = std.json.Stringify.valueAlloc(
            arena,
            .{
                .client_id = self.issuer.client_id,
                .grant_type = "refresh_token",
                .refresh_token = saved.refresh_token,
            },
            .{},
        ) catch return error.OutOfMemory;
        const answer = post(
            arena,
            client,
            self.issuer.token_url,
            "application/json",
            body,
        ) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Unreachable,
        };
        if (answer.status / 100 != 2) {
            if (answer.status == 401) return error.Refused;
            for ([_][]const u8{
                "\"refresh_token_expired\"",
                "\"refresh_token_reused\"",
                "\"refresh_token_invalidated\"",
                "\"invalid_grant\"",
            }) |code| {
                if (std.mem.indexOf(u8, answer.body, code) != null) return error.Refused;
            }
            return error.Unreachable;
        }
        const Tokens = struct {
            access_token: json.String,
            refresh_token: ?json.String = null,
            expires_in: ?json.Uint(u32) = null,
            id_token: ?json.String = null,
        };
        const tokens = json.parse(Tokens, arena, answer.body) catch return error.Unreachable;
        if (tokens.access_token.value.len == 0) return error.Unreachable;
        if (tokens.id_token) |id| if (claim(arena, id.value, AccountClaims)) |claims| {
            if (claims.@"https://api.openai.com/auth") |auth| if (auth.chatgpt_account_id) |account| {
                if (!std.mem.eql(u8, account.value, saved.account_id)) return error.Unreachable;
            };
        };
        return .{
            .access_token = tokens.access_token.value,
            .refresh_token = if (tokens.refresh_token) |r| r.value else saved.refresh_token,
            .expires_at_ms = chatGptDeadline(
                arena,
                self.io,
                tokens.expires_in,
                tokens.access_token.value,
            ),
            .account_id = saved.account_id,
        };
    }
};

/// The deadline of a token that names none.
const no_deadline = std.math.maxInt(i63);

/// The claims of a ChatGPT ID token that name its account.
const AccountClaims = struct {
    @"https://api.openai.com/auth": ?struct { chatgpt_account_id: ?json.String = null } = null,
};

/// When a ChatGPT access token expires: `expires_in` from now, else the token's JWT `exp`, else
/// never.
fn chatGptDeadline(
    arena: std.mem.Allocator,
    io: std.Io,
    expires_in: ?json.Uint(u32),
    access: []const u8,
) i64 {
    if (expires_in) |e| return std.Io.Clock.real.now(
        io,
    ).toMilliseconds() + @as(i64, e.value) * std.time.ms_per_s;
    const claims = claim(
        arena,
        access,
        struct { exp: ?json.Uint(u32) = null },
    ) orelse return no_deadline;
    return if (claims.exp) |exp| @as(i64, exp.value) * std.time.ms_per_s else no_deadline;
}

/// The claims of the JWT `token` read as `T`, or null when it is not a JWT whose payload is
/// unpadded base64url JSON.
fn claim(arena: std.mem.Allocator, token: []const u8, comptime T: type) ?T {
    var parts = std.mem.splitScalar(u8, token, '.');
    _ = parts.next();
    const payload = parts.next() orelse return null;
    if (payload.len == 0) return null;
    // Unpadded base64url, decoded with the encoder's alphabet. std's decoder would link its
    // tables for every alphabet.
    if (payload.len % 4 == 1) return null;
    // The token comes from outside, so a payload past a `u32` count is refused, not asserted.
    if (payload.len > std.math.maxInt(u32)) return null;
    const bytes = arena.alloc(u8, payload.len * 3 / 4) catch return null;
    var bits: u32 = 0;
    var held: u5 = 0;
    var n: u32 = 0;
    for (payload) |c| {
        const value = std.mem.indexOfScalar(
            u8,
            std.base64.url_safe_alphabet_chars[0..],
            c,
        ) orelse return null;
        bits = bits << 6 | @as(u32, @intCast(value));
        held += 6;
        if (held >= 8) {
            held -= 8;
            bytes[n] = @truncate(bits >> held);
            n += 1;
        }
    }
    return json.parse(T, arena, bytes[0..n]) catch null;
}

/// The lock of the login `name` in `dir`: an exclusive `flock` on `<name>.lock`, which `zeptos`
/// processes share, then `claude.node-lock` or `chatgpt.node-lock` created exclusively, which
/// `zeptos/login` takes since Node has no `flock`. The `node-lock` holds `token`, 16 random bytes
/// in hex, and its holder deletes it only while it holds them. Each is polled with `Backoff`
/// until another process lets go, both within one `lock_wait_ms`. A `node-lock` whose stamp is
/// older than `stale_ms` belongs to a process that died or stopped holding it, and `breakStale`
/// removes it, as Node does (`specs/013-login/README.md`, The lock file).
const Lock = struct {
    file: std.Io.File,
    dir: std.Io.Dir,
    node_path: []const u8,
    token: Token,
};

const token_len = 32;

/// A lock waiter's sleeps: a random share, from half to all, of an interval that doubles from
/// `poll_first_ms` to `poll_max_ms`, drawn from the host's entropy so waiters spread out.
const Backoff = struct {
    io: std.Io,
    waited_ms: u64 = 0,
    interval_ms: u64 = poll_first_ms,

    /// Sleeps once. False once the waits reach `lock_wait_ms`, or on a cancel.
    fn wait(b: *Backoff) bool {
        std.debug.assert(b.interval_ms >= poll_first_ms);
        std.debug.assert(b.interval_ms <= poll_max_ms);
        if (b.waited_ms >= lock_wait_ms) return false;
        var bytes: [8]u8 = undefined;
        b.io.random(&bytes);
        const half = b.interval_ms / 2;
        const ms = half + std.mem.readInt(u64, &bytes, .little) % (half + 1);
        b.io.sleep(.fromMilliseconds(@intCast(ms)), .awake) catch return false;
        b.waited_ms += ms;
        b.interval_ms = @min(b.interval_ms * 2, poll_max_ms);
        return true;
    }
};

fn takeLock(
    io: std.Io,
    dir: std.Io.Dir,
    arena: std.mem.Allocator,
    name: []const u8,
) error{ LockTimeout, OutOfMemory }!Lock {
    const path = try arena.print("{s}.lock", .{name});
    // Node names the lock by the login without `.json`, `claude.node-lock` for `claude.json`.
    const node_path = try arena.print(
        "{s}.node-lock",
        .{if (std.mem.endsWith(u8, name, ".json")) name[0 .. name.len - 5] else name},
    );
    var file: ?std.Io.File = null;
    errdefer if (file) |f| f.close(io);
    var backoff: Backoff = .{ .io = io };
    const flocked: ?std.Io.File = while (true) {
        // `macOS` returned ENOENT for this O_CREAT open in 6 of 240 runs of four processes, while
        // another renamed `<name>.tmp` over `<name>` in the same directory. Nothing unlinks the
        // lock file, so the open is tried again within the wait.
        if (file == null) file = dir.createFile(
            io,
            path,
            .{ .truncate = false, .permissions = @fromBackingInt(0o600) },
        ) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return error.LockTimeout,
        };
        if (file) |f| if (f.tryLock(io, .exclusive) catch false) break f;
        if (!backoff.wait()) break null;
    };
    const held = flocked orelse return error.LockTimeout;
    var random: [token_len / 2]u8 = undefined;
    io.random(&random);
    const token = std.fmt.bytesToHex(random, .lower);
    while (true) {
        if (dir.createFile(
            io,
            node_path,
            .{ .exclusive = true, .permissions = @fromBackingInt(0o600) },
        )) |node| {
            defer node.close(io);
            node.writePositionalAll(io, &token, 0) catch {};
            return .{ .file = held, .dir = dir, .node_path = node_path, .token = token };
        } else |err| switch (err) {
            error.PathAlreadyExists => breakStale(io, dir, node_path, &token),
            // The same ENOENT as above, in the same directory.
            error.FileNotFound => {},
            else => break,
        }
        if (!backoff.wait()) break;
    }
    held.unlock(io);
    return error.LockTimeout;
}

/// How long ago `mtime` was, by the wall clock, in milliseconds.
fn ageMs(io: std.Io, mtime: std.Io.Timestamp) i64 {
    return std.Io.Clock.real.now(io).toMilliseconds() - mtime.toMilliseconds();
}

/// Removes `node_path` when its stamp is older than `stale_ms`.
fn breakStale(
    io: std.Io,
    dir: std.Io.Dir,
    node_path: []const u8,
    token: *const Token,
) void {
    std.debug.assert(node_path.len > 0);
    std.debug.assert(token.len == token_len);
    const stat = dir.statFile(io, node_path, .{}) catch return;
    if (ageMs(io, stat.mtime) > stale_ms) remove(io, dir, node_path, token, .stale);
}

/// Removes `node_path` while it is `which`: a stale lock, or the one that holds `token`. Another
/// process may have replaced the file since the caller looked, so it is renamed to a name of the
/// caller's own and looked at again. A lock that is not `which` is linked back, and its holder
/// finds it gone or another's when it checks before redeeming (`owns`, G6).
fn remove(
    io: std.Io,
    dir: std.Io.Dir,
    node_path: []const u8,
    token: *const Token,
    which: enum { mine, stale },
) void {
    std.debug.assert(node_path.len > 0);
    std.debug.assert(token.len == token_len);
    var aside_buffer: [256]u8 = undefined;
    const aside = std.fmt.bufPrint(&aside_buffer, "{s}.{s}", .{ node_path, token }) catch return;
    dir.rename(node_path, dir, aside, io) catch return;
    const back = switch (which) {
        .mine => !holds(io, dir, aside, token),
        .stale => if (dir.statFile(io, aside, .{})) |s| ageMs(io, s.mtime) <= stale_ms else |_| false,
    };
    if (back) dir.hardLink(aside, dir, node_path, io, .{}) catch {};
    dir.deleteFile(io, aside) catch {};
}

/// Whether the file at `path` holds `token`.
fn holds(io: std.Io, dir: std.Io.Dir, path: []const u8, token: *const Token) bool {
    std.debug.assert(path.len > 0);
    std.debug.assert(token.len == token_len);
    var buffer: [token_len + 1]u8 = undefined;
    const bytes = dir.readFile(io, path, &buffer) catch return false;
    return std.mem.eql(u8, bytes, token);
}

/// Whether the `node-lock` still holds this process's token. With `.stamp` it also writes the
/// token again, which moves the file's `mtime`, so no waiter finds a live holder stale. A holder
/// back from a sleep of `issuer_wait_ms` or more has lost the lock even with its token there,
/// since a waiter may have found it stale and be about to move it.
fn owns(io: std.Io, lock: Lock, mode: enum { check, stamp }) bool {
    std.debug.assert(lock.node_path.len > 0);
    std.debug.assert(lock.token.len == token_len);
    const file = lock.dir.openFile(io, lock.node_path, .{ .mode = .read_write }) catch return false;
    defer file.close(io);
    var buffer: [token_len + 1]u8 = undefined;
    const n = file.readPositional(io, &.{&buffer}, 0) catch return false;
    if (!std.mem.eql(u8, buffer[0..n], &lock.token)) return false;
    if (mode == .stamp) {
        const stat = file.stat(io) catch return false;
        if (ageMs(io, stat.mtime) >= issuer_wait_ms) return false;
        file.writePositionalAll(io, &lock.token, 0) catch return false;
    }
    return true;
}

fn unlock(io: std.Io, lock: Lock) void {
    if (owns(io, lock, .check)) remove(io, lock.dir, lock.node_path, &lock.token, .mine);
    lock.file.unlock(io);
    lock.file.close(io);
}

/// The longest issuer answer read.
const max_answer_bytes = 64 << 10;

/// The longest an issuer call may take, from connecting to the last byte of its answer. A
/// refresh runs under the login lock, so a stalled one must end and release it before another
/// process's wait of `lock_wait_ms` runs out.
pub const issuer_wait_ms = 20_000;

comptime {
    std.debug.assert(issuer_wait_ms > 0);
    std.debug.assert(issuer_wait_ms < lock_wait_ms);
}

const Answer = struct { status: u32, body: []const u8 };

/// `send` within `issuer_wait_ms`. A missed deadline is `error.IssuerTimedOut`, which each
/// caller reads as an unreachable issuer, so the saved login stays.
fn post(
    arena: std.mem.Allocator,
    client: *std.http.Client,
    url: []const u8,
    content_type: []const u8,
    body: []u8,
) !Answer {
    std.debug.assert(url.len > 0);
    std.debug.assert(content_type.len > 0);
    return within(client.io, issuer_wait_ms, send, .{ arena, client, url, content_type, body }) orelse return error.IssuerTimedOut;
}

/// POSTs `body` of `content_type` to `url` and reads the whole answer into `arena`. It asks for
/// identity
/// encoding and reads without a decompressor, as `Net` does. `Client.fetch` links std's flate
/// and zstd decoders, about 80 KB of each `zeptos` build.
fn send(
    arena: std.mem.Allocator,
    client: *std.http.Client,
    url: []const u8,
    content_type: []const u8,
    body: []u8,
) !Answer {
    const uri = try std.Uri.parse(url);
    var request = try client.request(.POST, uri, .{
        .headers = .{
            .content_type = .{ .override = content_type },
            .accept_encoding = .{ .override = "identity" },
        },
        .redirect_behavior = .unhandled,
    });
    var response = head: {
        errdefer dialer.abandon(&request);
        request.transfer_encoding = .{ .content_length = body.len };
        try request.sendBodyComplete(body);
        break :head try request.receiveHead(&.{});
    };
    defer request.deinit();
    const status: u32 = @backingInt(response.head.status);
    var transfer: [1024]u8 = undefined;
    const reader = response.reader(&transfer);
    return .{
        .status = status,
        .body = try reader.allocRemaining(arena, .limited(max_answer_bytes)),
    };
}

/// Runs `function` beside a timer of `ms` milliseconds, and returns its result, or null once the
/// timer ends first, after the canceled call returned. Without a unit of concurrency, as in a
/// single-threaded build, the call runs alone with no deadline.
pub fn within(
    io: std.Io,
    ms: u64,
    comptime function: anytype,
    args: std.meta.ArgsTuple(@TypeOf(function)),
) ?@typeInfo(@TypeOf(function)).@"fn".return_type.? {
    const Result = @typeInfo(@TypeOf(function)).@"fn".return_type.?;
    const U = union(enum) { done: Result, timer: std.Io.Cancelable!void };
    var buffer: [2]U = undefined;
    var select: std.Io.Select(U) = .init(io, &buffer);
    select.concurrent(
        .timer,
        std.Io.sleep,
        .{ io, .fromMilliseconds(@intCast(ms)), .awake },
    ) catch return @call(.auto, function, args);
    select.concurrent(.done, function, args) catch {
        select.cancelDiscard();
        return @call(.auto, function, args);
    };
    // The caller of a canceled wait sees a timeout, and its next wait reports the cancelation.
    const first: U = select.await() catch .{ .timer = error.Canceled };
    switch (first) {
        .done => |result| {
            select.cancelDiscard();
            return result;
        },
        .timer => |ended| {
            defer if (ended) |_| {} else |_| io.recancel();
            // A call that ended while it was canceled may hold a connection, so a success is kept
            // rather than leaked. A failure is what the cancelation made of it, and is dropped.
            while (select.cancel()) |late| switch (late) {
                .done => |result| if (result) |_| return result else |_| {},
                .timer => {},
            };
            return null;
        },
    }
}

/// Unpadded base64url. Naming `std.base64.url_safe_no_pad`
/// links its two decoders too, 4.5 KB of `zeptos`.
const base64url = std.base64.Base64Encoder.init(std.base64.url_safe_alphabet_chars, null);

/// The browser pages of a Claude sign-in, naming zeptos.
const signed_in_page = "<!doctype html><title>zeptos</title><p>Signed in to Claude. You can close " ++
    "this tab and return to zeptos.</p>";
const failed_page = "<!doctype html><title>zeptos</title><p>Claude sign-in failed. Return to zeptos for " ++
    "details.</p>";
/// The ChatGPT callback answers, plain text.
const chatgpt_signed_in_page = "ChatGPT login completed. You can close this window.";
const chatgpt_failed_page = "ChatGPT login failed. Return to the terminal for details.";
/// The longest callback request head or pasted text.
const max_callback_bytes = 16 << 10;
/// A token must outlive the refresh margin, 5 minutes.
const refresh_margin_ms = 5 * std.time.ms_per_min;

pub const SignInError = error{
    /// The redirect or the pasted text carried no code for this sign-in.
    InvalidCallback,
    /// The issuer refused the code.
    Refused,
    /// The issuer could not be reached, or answered something other than a login.
    IssuerUnreachable,
    /// The home directory, the listener, or the entropy source failed.
    Host,
    /// None of the issuer's callback ports was free.
    CallbackUnavailable,
    LockTimeout,
    OutOfMemory,
};

pub const SignInOptions = struct {
    /// Read the code the user pastes from `input`, instead of listening for the redirect.
    manual: bool = false,
    /// Open the authorization URL in a browser.
    browser: bool = true,
    /// Where the authorization URL goes.
    out: *std.Io.Writer,
    /// Where a pasted code comes from.
    input: *std.Io.Reader,
};

/// Signs in at `source.issuer` with PKCE and saves the login as `source.name` in `source.home`,
/// under its lock. The code arrives at a loopback listener, or as text the user pastes. A
/// ChatGPT sign-in takes no pasted code.
pub fn signIn(
    gpa: std.mem.Allocator,
    io: std.Io,
    client: *std.http.Client,
    source: Source,
    options: SignInOptions,
) SignInError!void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    std.Io.Dir.cwd().createDirPath(io, source.home) catch return error.Host;
    const dir = std.Io.Dir.cwd().openDir(io, source.home, .{}) catch return error.Host;
    defer dir.close(io);

    const verifier = try secret(arena, io);
    const state = try secret(arena, io);
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(verifier, &digest, .{});
    var challenge: [base64url.calcSize(digest.len)]u8 = undefined;
    _ = base64url.encode(&challenge, &digest);

    const is_chatgpt = source.issuer.kind == .chatgpt;
    if (is_chatgpt) std.debug.assert(!options.manual);
    var listener: ?std.Io.net.Server = null;
    defer if (listener) |*l| l.deinit(io);
    const origin, const redirect = if (options.manual) .{
        "",
        source.issuer.manual_redirect,
    } else blk: {
        listener = try listen(io, source.issuer.callback_ports);
        const origin = try arena.print(
            "http://localhost:{d}",
            .{listener.?.socket.address.getPort()},
        );
        break :blk .{ origin, try arena.print("{s}{s}", .{ origin, source.issuer.callback_path }) };
    };

    const url = try authorizationUrl(arena, source.issuer, redirect, &challenge, state);
    // The texts that point the user at the authorization URL.
    const name = if (is_chatgpt) "ChatGPT" else "Claude";
    if (options.browser and (openUrl(io, url) catch return error.Host))
        options.out.print(
            "opened {s} sign-in in your browser, and if it did not appear, visit {s}\n",
            .{ name, url },
        ) catch {}
    else
        options.out.print("visit {s} for {s} sign-in\n", .{ url, name }) catch {};
    if (options.manual) options.out.writeAll("paste the code here: ") catch {};
    options.out.flush() catch {};

    if (options.manual) {
        const line = (options.input.takeDelimiter(
            '\n',
        ) catch return error.InvalidCallback) orelse return error.InvalidCallback;
        const code = try parseCallback(arena, line, redirect, state);
        return finish(arena, io, client, dir, source, code, redirect, verifier, state);
    }
    while (true) {
        const stream = listener.?.accept(io) catch return error.Host;
        defer stream.close(io);
        var in_buffer: [max_callback_bytes]u8 = undefined;
        var reader = stream.reader(io, &in_buffer);
        var out_buffer: [512]u8 = undefined;
        var writer = stream.writer(io, &out_buffer);
        const target = requestTarget(&reader.interface) orelse "";
        const path_end = std.mem.indexOfScalar(u8, target, '?') orelse target.len;
        if (!std.mem.eql(u8, target[0..path_end], source.issuer.callback_path)) {
            respond(&writer.interface, "404 Not Found", "text/html", "");
            continue;
        }
        const result = if (parseCallback(
            arena,
            try arena.print("{s}{s}", .{ origin, target }),
            redirect,
            state,
        )) |code|
            finish(arena, io, client, dir, source, code, redirect, verifier, state)
        else |err|
            err;
        if (is_chatgpt)
            respond(
                &writer.interface,
                if (result) |_| "200 OK" else |_| "400 Bad Request",
                "text/plain",
                if (result) |_| chatgpt_signed_in_page else |_| chatgpt_failed_page,
            )
        else
            respond(
                &writer.interface,
                "200 OK",
                "text/html",
                if (result) |_| signed_in_page else |_| failed_page,
            );
        return result;
    }
}

/// A device code sign-in under way: the page to open, the code to enter there, and what the
/// poll sends back. Strings are owned by the arena passed to `requestDeviceCode`.
pub const DeviceCode = struct {
    /// `<device_url>/codex/device`, where the user enters `user_code`.
    verification_url: []const u8,
    user_code: []const u8,
    device_auth_id: []const u8,
    /// Seconds between polls, as the issuer asks.
    interval_s: u32,
};

/// The longest a device code sign-in waits for the user, as Codex CLI's `poll_for_token`.
pub const device_wait_ms = 15 * std.time.ms_per_min;

/// Asks the issuer for a device code, as Codex CLI's `request_user_code`: a JSON body of the
/// client id posted to `<device_url>/api/accounts/deviceauth/usercode`. It needs no local port,
/// so it signs in where the callback ports are taken.
pub fn requestDeviceCode(
    arena: std.mem.Allocator,
    client: *std.http.Client,
    issuer: Issuer,
) SignInError!DeviceCode {
    std.debug.assert(issuer.kind == .chatgpt);
    std.debug.assert(issuer.device_url.len > 0);
    const base = std.mem.trimEnd(u8, issuer.device_url, "/");
    const body = try std.json.Stringify.valueAlloc(
        arena,
        .{ .client_id = issuer.client_id },
        .{},
    );
    const url = try arena.print("{s}/api/accounts/deviceauth/usercode", .{base});
    const answer = post(arena, client, url, "application/json", body) catch |err|
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.IssuerUnreachable,
        };
    if (answer.status / 100 != 2) return error.IssuerUnreachable;
    // Codex CLI reads `user_code` or `usercode`, and the interval as a string of seconds.
    const Issued = struct {
        device_auth_id: json.String,
        user_code: ?json.String = null,
        usercode: ?json.String = null,
        interval: ?json.String = null,
    };
    const parsed = json.parse(Issued, arena, answer.body) catch return error.IssuerUnreachable;
    const named = parsed.user_code orelse parsed.usercode orelse return error.IssuerUnreachable;
    const code = named.value;
    if (code.len == 0 or parsed.device_auth_id.value.len == 0) return error.IssuerUnreachable;
    const interval = if (parsed.interval) |i|
        std.fmt.parseUnsigned(u32, std.mem.trim(u8, i.value, " "), 10) catch 5
    else
        5;
    return .{
        .verification_url = try arena.print("{s}/codex/device", .{base}),
        .user_code = code,
        .device_auth_id = parsed.device_auth_id.value,
        .interval_s = std.math.clamp(interval, 1, 60),
    };
}

/// Waits for the user to enter `code`, then saves the login as `source.name` in `source.home`,
/// as Codex CLI's `complete_device_code_login`: it polls `deviceauth/token` every interval while
/// the issuer answers 403 or 404, for at most `device_wait_ms`, and exchanges the code it
/// returns with the verifier it returns and the `<device_url>/deviceauth/callback` redirect.
pub fn finishDeviceCode(
    gpa: std.mem.Allocator,
    io: std.Io,
    client: *std.http.Client,
    source: Source,
    code: DeviceCode,
) SignInError!void {
    std.debug.assert(source.issuer.kind == .chatgpt);
    std.debug.assert(code.interval_s > 0);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    std.Io.Dir.cwd().createDirPath(io, source.home) catch return error.Host;
    const dir = std.Io.Dir.cwd().openDir(io, source.home, .{}) catch return error.Host;
    defer dir.close(io);
    const base = std.mem.trimEnd(u8, source.issuer.device_url, "/");
    const url = try arena.print("{s}/api/accounts/deviceauth/token", .{base});
    const body = try std.json.Stringify.valueAlloc(arena, .{
        .device_auth_id = code.device_auth_id,
        .user_code = code.user_code,
    }, .{});
    const Granted = struct { authorization_code: json.String, code_verifier: json.String };
    // The polls are bounded by the wait and the interval, at least a second apart.
    const polls = device_wait_ms / (@as(u64, code.interval_s) * std.time.ms_per_s) + 1;
    var poll: u64 = 0;
    while (poll < polls) : (poll += 1) {
        const answer = post(arena, client, url, "application/json", body) catch |err|
            return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.IssuerUnreachable,
            };
        if (answer.status / 100 == 2) {
            const granted = json.parse(
                Granted,
                arena,
                answer.body,
            ) catch return error.IssuerUnreachable;
            return finishChatGpt(
                arena,
                io,
                client,
                dir,
                source,
                granted.authorization_code.value,
                try arena.print("{s}/deviceauth/callback", .{base}),
                granted.code_verifier.value,
            );
        }
        // 403 and 404 mean the user has not entered the code yet. Anything else ends it.
        if (answer.status != 403 and answer.status != 404) return error.Refused;
        std.Io.sleep(io, .fromSeconds(code.interval_s), .awake) catch return error.Host;
    }
    return error.Refused;
}

/// A loopback listener on the first free port of `ports`, or on any port when `ports` is empty,
/// in order.
fn listen(io: std.Io, ports: []const u16) SignInError!std.Io.net.Server {
    if (ports.len == 0) {
        const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        return address.listen(io, .{}) catch error.Host;
    }
    for (ports, 0..) |port, i| {
        const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
        var attempts: u32 = 0;
        while (true) {
            // `tokio`'s `bind` sets `SO_REUSEADDR` on Unix, so a port a past sign-in left in
            // `TIME_WAIT` stays usable.
            return address.listen(io, .{ .reuse_address = true }) catch |err| {
                if (err != error.AddressInUse) break;
                // Codex CLI's `bind_server`: another sign-in may hold the first port, such as
                // a `codex login` left waiting, so it is asked once to cancel, and the bind is
                // tried `bind_attempts` times, `bind_retry_ms` apart, before the next port.
                if (attempts == 0 and i == 0) cancelLogin(io, port);
                attempts += 1;
                if (attempts >= bind_attempts) break;
                std.Io.sleep(io, .fromMilliseconds(bind_retry_ms), .awake) catch return error.Host;
                continue;
            };
        }
    }
    return error.CallbackUnavailable;
}

/// How often a busy callback port is tried, and how long apart, as Codex CLI's `bind_server`.
const bind_attempts = 10;
const bind_retry_ms = 200;

/// Asks the sign-in listening on `port` to stop, as Codex CLI's `send_cancel_request` does: a
/// `GET /cancel`, which Codex CLI's login server answers by exiting. Any failure is ignored,
/// since the bind that follows says whether the port came free.
fn cancelLogin(io: std.Io, port: u16) void {
    std.debug.assert(port > 0);
    // Zig 0.17.1 panics on a connect with a timeout, so `within` bounds the whole request at
    // Codex CLI's 2 s for the connect, the write, and the read.
    _ = within(io, 2_000, sendCancel, .{ io, port });
}

/// The request of `cancelLogin`: Codex CLI reads up to 64 bytes of the answer and ignores them,
/// so its server has answered before the port is tried again.
fn sendCancel(io: std.Io, port: u16) !void {
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    const stream = try address.connect(dialer.over(io), .{ .mode = .stream });
    defer stream.close(io);
    var out_buffer: [128]u8 = undefined;
    var writer = stream.writer(io, &out_buffer);
    try writer.interface.print(
        "GET /cancel HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nConnection: close\r\n\r\n",
        .{port},
    );
    try writer.interface.flush();
    var in_buffer: [64]u8 = undefined;
    var reader = stream.reader(io, &in_buffer);
    _ = reader.interface.peekGreedy(1) catch {};
}

/// Redeems `code` and saves the login under its lock.
fn finish(
    arena: std.mem.Allocator,
    io: std.Io,
    client: *std.http.Client,
    dir: std.Io.Dir,
    source: Source,
    code: []const u8,
    redirect: []const u8,
    verifier: []const u8,
    state: []const u8,
) SignInError!void {
    if (engine.serves(.codex) and source.issuer.kind == .chatgpt) return finishChatGpt(
        arena,
        io,
        client,
        dir,
        source,
        code,
        redirect,
        verifier,
    );
    // A build without the claude harness signs in to ChatGPT only (`zeptos login` checks it).
    if (!engine.serves(.claude)) unreachable;
    // The code exchange body, in its field order.
    const body = std.json.Stringify.valueAlloc(
        arena,
        .{
            .grant_type = "authorization_code",
            .code = code,
            .redirect_uri = redirect,
            .client_id = source.issuer.client_id,
            .code_verifier = verifier,
            .state = state,
        },
        .{},
    ) catch return error.OutOfMemory;
    const answer = post(
        arena,
        client,
        source.issuer.token_url,
        "application/json",
        body,
    ) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.IssuerUnreachable,
    };
    if (answer.status == 400 or answer.status == 401) return error.Refused;
    if (answer.status != 200) return error.IssuerUnreachable;
    const Tokens = struct {
        access_token: json.String,
        refresh_token: json.String,
        expires_in: json.Uint(u32),
        scope: json.String,
        token_type: ?json.String = null,
    };
    const tokens = json.parse(Tokens, arena, answer.body) catch return error.IssuerUnreachable;
    // A token answer needs both tokens and a lifetime past the refresh margin.
    const lifetime_ms = @as(i64, tokens.expires_in.value) * std.time.ms_per_s;
    if (tokens.access_token.value.len == 0 or tokens.refresh_token.value.len == 0 or
        lifetime_ms <= refresh_margin_ms) return error.IssuerUnreachable;
    if (tokens.token_type) |t| if (!std.ascii.eqlIgnoreCase(
        t.value,
        "bearer",
    )) return error.IssuerUnreachable;
    for ([_][]const u8{ "user:profile", "user:inference" }) |required| {
        var it = std.mem.tokenizeScalar(u8, tokens.scope.value, ' ');
        while (it.next()) |granted| {
            if (std.mem.eql(u8, granted, required)) break;
        } else return error.IssuerUnreachable;
    }
    const lock = try takeLock(io, dir, arena, source.name);
    defer unlock(io, lock);
    save(io, dir, source.name, lock, .{
        .access_token = tokens.access_token.value,
        .refresh_token = tokens.refresh_token.value,
        .expires_at_ms = std.Io.Clock.real.now(io).toMilliseconds() + lifetime_ms,
    }) catch |err| return if (err == error.LockLost) error.LockTimeout else error.Host;
}

/// The ChatGPT code exchange: a form body in its field order, and an answer whose `id_token`
/// names the ChatGPT account. The deadline comes from the answer as a refresh's does
/// (`chatGptDeadline`).
fn finishChatGpt(
    arena: std.mem.Allocator,
    io: std.Io,
    client: *std.http.Client,
    dir: std.Io.Dir,
    source: Source,
    code: []const u8,
    redirect: []const u8,
    verifier: []const u8,
) SignInError!void {
    var form: std.Io.Writer.Allocating = .init(arena);
    const pairs = [_][2][]const u8{
        .{ "grant_type", "authorization_code" },
        .{ "code", code },
        .{ "redirect_uri", redirect },
        .{ "client_id", source.issuer.client_id },
        .{ "code_verifier", verifier },
    };
    for (pairs, 0..) |pair, i| {
        if (i > 0) form.writer.writeByte('&') catch return error.OutOfMemory;
        formEncode(&form.writer, pair[0]) catch return error.OutOfMemory;
        form.writer.writeByte('=') catch return error.OutOfMemory;
        formEncode(&form.writer, pair[1]) catch return error.OutOfMemory;
    }
    const answer = post(
        arena,
        client,
        source.issuer.token_url,
        "application/x-www-form-urlencoded",
        form.written(),
    ) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.IssuerUnreachable,
    };
    if (answer.status == 400 or answer.status == 401) return error.Refused;
    if (answer.status / 100 != 2) return error.IssuerUnreachable;
    const Tokens = struct {
        id_token: json.String,
        access_token: json.String,
        refresh_token: json.String,
        expires_in: ?json.Uint(u32) = null,
    };
    const tokens = json.parse(Tokens, arena, answer.body) catch return error.IssuerUnreachable;
    // An ID token without a ChatGPT account is not a login.
    const claims = claim(
        arena,
        tokens.id_token.value,
        AccountClaims,
    ) orelse return error.IssuerUnreachable;
    const auth = claims.@"https://api.openai.com/auth" orelse return error.IssuerUnreachable;
    const account = auth.chatgpt_account_id orelse return error.IssuerUnreachable;
    if (tokens.access_token.value.len == 0 or
        account.value.len == 0) return error.IssuerUnreachable;
    const lock = try takeLock(io, dir, arena, source.name);
    defer unlock(io, lock);
    save(io, dir, source.name, lock, .{
        .access_token = tokens.access_token.value,
        .refresh_token = tokens.refresh_token.value,
        .expires_at_ms = chatGptDeadline(arena, io, tokens.expires_in, tokens.access_token.value),
        .account_id = account.value,
    }) catch |err| return if (err == error.LockLost) error.LockTimeout else error.Host;
}

/// Deletes the login `source` names under its lock, then revokes a Claude login's refresh token
/// at the issuer: the revocation's answer is ignored. A ChatGPT sign-out revokes nothing. False
/// when no login was saved.
pub fn signOut(
    gpa: std.mem.Allocator,
    io: std.Io,
    client: *std.http.Client,
    source: Source,
) error{ LockTimeout, OutOfMemory }!bool {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = std.Io.Dir.cwd().openDir(io, source.home, .{}) catch return false;
    defer dir.close(io);
    const record, const existed = blk: {
        const lock = try takeLock(io, dir, arena, source.name);
        defer unlock(io, lock);
        const record = load(arena, io, dir, source.name) catch null;
        // A refresh that slept past its lease then has nothing to save. The next owner may be about
        // to save one, which would undo a sign-out that lost the lock itself.
        if (!deleteOthers(io, lock, source.name, "")) return error.LockTimeout;
        // Another process may have deleted the login without a sync, so this one always syncs.
        defer settle(io, dir, ".");
        dir.deleteFile(
            io,
            source.name,
        ) catch |err| break :blk .{ record, err != error.FileNotFound };
        break :blk .{ record, true };
    };
    if (record) |r| if (r.refresh_token.len != 0 and source.issuer.kind == .claude) {
        const body = try std.json.Stringify.valueAlloc(
            arena,
            .{
                .token = r.refresh_token,
                .token_type_hint = "refresh_token",
                .client_id = source.issuer.client_id,
            },
            .{},
        );
        const url = try arena.print(
            "{s}/revoke",
            .{std.mem.trimEnd(u8, source.issuer.token_url, "/")},
        );
        _ = post(arena, client, url, "application/json", body) catch {};
    };
    return existed;
}

/// 32 random bytes in unpadded base64url.
fn secret(arena: std.mem.Allocator, io: std.Io) SignInError![]const u8 {
    var bytes: [32]u8 = undefined;
    io.randomSecure(&bytes) catch return error.Host;
    const out = try arena.alloc(u8, base64url.calcSize(bytes.len));
    _ = base64url.encode(out, &bytes);
    return out;
}

/// The authorization URL: its query pairs in their order, form-encoded as the `url` crate's
/// `query_pairs_mut` writes them.
fn authorizationUrl(
    arena: std.mem.Allocator,
    issuer: Issuer,
    redirect: []const u8,
    challenge: []const u8,
    state: []const u8,
) error{OutOfMemory}![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    // The ChatGPT pairs.
    const chatgpt_pairs = [_][2][]const u8{
        .{ "response_type", "code" },
        .{ "client_id", issuer.client_id },
        .{ "redirect_uri", redirect },
        .{ "scope", issuer.login_scope },
        .{ "code_challenge", challenge },
        .{ "code_challenge_method", "S256" },
        .{ "id_token_add_organizations", "true" },
        .{ "codex_cli_simplified_flow", "true" },
        .{ "state", state },
        .{ "originator", "codex_cli_rs" },
    };
    const claude_pairs = [_][2][]const u8{
        .{ "code", "true" },
        .{ "client_id", issuer.client_id },
        .{ "response_type", "code" },
        .{ "redirect_uri", redirect },
        .{ "scope", issuer.login_scope },
        .{ "code_challenge", challenge },
        .{ "code_challenge_method", "S256" },
        .{ "state", state },
    };
    const pairs: []const [2][]const u8 =
        if (issuer.kind == .chatgpt) &chatgpt_pairs else &claude_pairs;
    w.writeAll(issuer.authorize_url) catch return error.OutOfMemory;
    for (pairs, 0..) |pair, i| {
        w.writeByte(
            if (i == 0 and std.mem.indexOfScalar(
                u8,
                issuer.authorize_url,
                '?',
            ) == null) '?' else '&',
        ) catch return error.OutOfMemory;
        formEncode(w, pair[0]) catch return error.OutOfMemory;
        w.writeByte('=') catch return error.OutOfMemory;
        formEncode(w, pair[1]) catch return error.OutOfMemory;
    }
    return out.written();
}

/// application/x-www-form-urlencoded, as the `url` crate's `byte_serialize`.
fn formEncode(w: *std.Io.Writer, value: []const u8) std.Io.Writer.Error!void {
    for (value) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '*', '-', '.', '_' => try w.writeByte(c),
        ' ' => try w.writeByte('+'),
        else => try w.print("%{X:0>2}", .{c}),
    };
}

/// The form-decoded `value`, or null when a percent escape is cut short.
fn formDecode(arena: std.mem.Allocator, value: []const u8) error{OutOfMemory}!?[]const u8 {
    // The value comes from a request, so one past a `u32` count is refused, not asserted.
    if (value.len > std.math.maxInt(u32)) return null;
    const out = try arena.alloc(u8, value.len);
    var n: u32 = 0;
    var i: u32 = 0;
    while (i < value.len) : (i += 1) {
        out[n] = switch (value[i]) {
            '+' => ' ',
            '%' => blk: {
                if (i + 2 >= value.len) return null;
                const byte = std.fmt.parseUnsigned(u8, value[i + 1 .. i + 3], 16) catch return null;
                i += 2;
                break :blk byte;
            },
            else => |c| c,
        };
        n += 1;
    }
    return out[0..n];
}

fn componentText(component: std.Uri.Component) []const u8 {
    return switch (component) {
        inline else => |text| text,
    };
}

/// The code in `input`, a redirect to `redirect` or a pasted `code#state`, when it carries
/// `state`.
fn parseCallback(
    arena: std.mem.Allocator,
    input: []const u8,
    redirect: []const u8,
    state: []const u8,
) SignInError![]const u8 {
    if (input.len > max_callback_bytes) return error.InvalidCallback;
    const text = std.mem.trim(u8, input, " \t\r\n");
    var code: ?[]const u8 = null;
    var got: ?[]const u8 = null;
    if (std.mem.indexOf(u8, text, "://") != null) {
        const uri = std.Uri.parse(text) catch return error.InvalidCallback;
        const want = std.Uri.parse(redirect) catch return error.InvalidCallback;
        const same_origin = std.ascii.eqlIgnoreCase(
            uri.scheme,
            want.scheme,
        ) and uri.port == want.port and
            uri.host != null and want.host != null and std.ascii.eqlIgnoreCase(
            componentText(uri.host.?),
            componentText(want.host.?),
        );
        if (!same_origin or !std.mem.eql(u8, componentText(uri.path), componentText(want.path)) or
            uri.fragment != null or uri.user != null or
            uri.password != null) return error.InvalidCallback;
        var pairs = std.mem.splitScalar(
            u8,
            componentText(uri.query orelse return error.InvalidCallback),
            '&',
        );
        while (pairs.next()) |pair| {
            const eq = std.mem.indexOfScalar(u8, pair, '=') orelse pair.len;
            const key = try formDecode(arena, pair[0..eq]) orelse return error.InvalidCallback;
            const value = try formDecode(
                arena,
                if (eq < pair.len) pair[eq + 1 ..] else "",
            ) orelse return error.InvalidCallback;
            if (std.mem.eql(u8, key, "error")) return error.InvalidCallback;
            const slot = if (std.mem.eql(
                u8,
                key,
                "code",
            )) &code else if (std.mem.eql(u8, key, "state")) &got else continue;
            if (slot.* != null) return error.InvalidCallback;
            slot.* = value;
        }
    } else {
        const hash = std.mem.indexOfScalar(u8, text, '#') orelse return error.InvalidCallback;
        code = text[0..hash];
        got = text[hash + 1 ..];
    }
    const c = code orelse return error.InvalidCallback;
    if (!std.mem.eql(
        u8,
        got orelse return error.InvalidCallback,
        state,
    ) or c.len == 0 or c.len > 8192) return error.InvalidCallback;
    for (c) |b| if (std.ascii.isControl(b)) return error.InvalidCallback;
    return c;
}

/// The target of a `GET` request head, read to its blank line, or null.
fn requestTarget(reader: *std.Io.Reader) ?[]const u8 {
    const line = reader.takeDelimiterInclusive('\n') catch return null;
    var parts = std.mem.splitScalar(u8, std.mem.trimEnd(u8, line, "\r\n"), ' ');
    if (!std.mem.eql(u8, parts.next() orelse "", "GET")) return null;
    const target = parts.next() orelse return null;
    // The target stays in the reader's buffer, and the rest of the head is never read.
    return target;
}

/// Writes the callback answer and ignores a failure.
fn respond(w: *std.Io.Writer, status: []const u8, content_type: []const u8, body: []const u8) void {
    w.print(
        "HTTP/1.1 {s}\r\nContent-Type: {s}; charset=utf-8\r\nContent-Length: {d}\r\nConnection: " ++
            "close\r\n\r\n{s}",
        .{ status, content_type, body.len, body },
    ) catch return;
    w.flush() catch {};
}

/// Opens `url` in the user's browser with `open` on macOS or `xdg-open` elsewhere. True
/// once the launcher ran. A cancel ends the launcher.
fn openUrl(io: std.Io, url: []const u8) error{Canceled}!bool {
    const launcher = if (@import("builtin").os.tag == .macos) "open" else "xdg-open";
    var child = spawnPlain(
        io,
        .{ .argv = &.{ launcher, url }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore },
    ) catch |err| return if (err == error.Canceled) error.Canceled else false;
    // A canceled `wait` forgets the process without reaping it.
    var launched = child;
    const term = child.wait(io) catch |err| {
        if (err != error.Canceled) return false;
        launched.kill(io);
        return error.Canceled;
    };
    return term.success();
}

test "a saved login reads its access token, and a missing or foreign file does not" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;
    try std.testing.expectEqual(null, try load(arena.allocator(), io, tmp.dir, "claude.json"));
    // A login record, in the field order the save writes.
    try tmp.dir.writeFile(
        io,
        .{
            .sub_path = "claude.json",
            .data = "{\"version\":1,\"access_token\":\"tok-a\",\"refresh_token\":\"r\",\"expires" ++
                "_at_ms\":1234,\"account_id\":null}",
        },
    );
    const read = (try load(arena.allocator(), io, tmp.dir, "claude.json")).?;
    try std.testing.expectEqualStrings("tok-a", read.access_token);
    try std.testing.expectEqualStrings("r", read.refresh_token);
    try std.testing.expectEqual(@as(i64, 1234), read.expires_at_ms);
    try tmp.dir.writeFile(
        io,
        .{ .sub_path = "claude.json", .data = "{\"version\":2,\"access_token\":\"tok-a\"}" },
    );
    try std.testing.expectError(
        error.InvalidLogin,
        load(arena.allocator(), io, tmp.dir, "claude.json"),
    );
    try tmp.dir.writeFile(
        io,
        .{ .sub_path = "claude.json", .data = "{\"claude\":{\"revision\":1}}" },
    );
    try std.testing.expectError(
        error.InvalidLogin,
        load(arena.allocator(), io, tmp.dir, "claude.json"),
    );
}

test "a saved login is written whole, with mode 0600, and reads back" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;
    const lock = try takeLock(io, tmp.dir, arena.allocator(), "claude.json");
    defer unlock(io, lock);
    try save(
        io,
        tmp.dir,
        "claude.json",
        lock,
        .{ .access_token = "a-2", .refresh_token = "r-2", .expires_at_ms = 99 },
    );
    const bytes = try tmp.dir.readFileAlloc(io, "claude.json", arena.allocator(), .limited(1024));
    try std.testing.expectEqualStrings(
        "{\"version\":1,\"access_token\":\"a-2\",\"refresh_token\":\"r-2\",\"expires_at_ms\":99," ++
            "\"account_id\":null}",
        bytes,
    );
    const stat = try tmp.dir.statFile(io, "claude.json", .{});
    try std.testing.expectEqual(
        @as(u32, 0o600),
        @as(u32, @intCast(stat.permissions.toMode() & 0o777)),
    );
}
