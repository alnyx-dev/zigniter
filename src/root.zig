const std = @import("std");

pub const version = @import("build_options").version;

pub const events = @import("core/events.zig");
pub const http = @import("core/http.zig");
pub const mojang = @import("core/mojang.zig");
pub const engine = @import("core/engine.zig");
pub const downloader = @import("core/downloader.zig");
pub const runner = @import("core/runner.zig");
pub const java = @import("core/java.zig");
pub const modloaders = @import("core/modloaders.zig");
pub const instance = @import("core/instance.zig");
pub const auth = @import("core/auth.zig");
pub const curseforge = @import("core/curseforge.zig");
pub const mrpack = @import("core/mrpack.zig");
pub const modrinth = @import("core/modrinth.zig");
pub const diagnostics = @import("core/diagnostics.zig");
pub const rpc = @import("core/rpc.zig");

pub const Engine = engine.Engine;
pub const Config = engine.Config;
pub const LaunchOptions = engine.LaunchOptions;
pub const Event = events.Event;
pub const EventType = events.EventType;
pub const Account = auth.Account;
pub const AuthProvider = auth.AuthProvider;

test {
    std.testing.refAllDecls(@This());
    _ = @import("core/modloaders/fabric.zig");
    _ = @import("core/modloaders/forge.zig");
    _ = @import("core/mrpack.zig");
    _ = @import("core/curseforge.zig");
    _ = @import("core/modrinth.zig");
    _ = @import("core/diagnostics.zig");
    _ = @import("core/rpc.zig");
}

test "engine init and deinit without leaks" {
    const eng = try Engine.init(std.testing.allocator, .{
        .root_dir = ".zig-cache/zigniter-test",
    });
    defer eng.deinit();
}
