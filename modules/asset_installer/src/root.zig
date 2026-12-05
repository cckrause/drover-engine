//! Isolated asset installer. std-only storage/media; macOS presentation uses
//! system AppKit/WebKit from Zig, inside the caller's existing window.
pub const Store = @import("store.zig").Store;
pub const Kind = @import("store.zig").Kind;
pub const Disc = @import("store.zig").Disc;
pub const Discs = @import("store.zig").Discs;
pub const Retail = @import("store.zig").Retail;
pub const media = @import("media.zig");
pub const image = @import("image.zig");
pub const macos = @import("platform/macos.zig");
pub const web = @import("platform/web.zig");

test {
    _ = @import("media.zig");
    _ = @import("image.zig");
    _ = @import("store.zig");
    _ = @import("tests.zig");
}
