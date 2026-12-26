//! What a session shared through a remote store decides outside its engine, for the Zig SDK, the
//! TypeScript package, and the Swift package: a device's side of it (`device.zig`), the files its
//! prompts name (`files.zig`), and the rules of the store server (`rules.zig`). `wasm.zig` exports
//! them.
//!
//! None of them does I/O. Each binding carries out the plans on its own stores and HTTP.
const device = @import("device.zig");

pub const Device = device.Device;
pub const Id = device.Id;
pub const Plan = device.Plan;
pub const isPendingBase = device.isBase;
pub const files = @import("files.zig");
pub const rules = @import("rules.zig");
