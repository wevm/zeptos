//! What a session shared through a remote store decides outside its engine, for the Zig SDK, the
//! TypeScript package, and the Swift package: a device's side of it (`device.zig`) and the rules of
//! the store server (`rules.zig`). `wasm.zig` exports both.
//!
//! Neither file does I/O. Each binding carries out the plans on its own stores and HTTP.
const device = @import("device.zig");

pub const Device = device.Device;
pub const Plan = device.Plan;
pub const isPendingBase = device.isBase;
pub const rules = @import("rules.zig");
