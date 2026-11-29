const std = @import("std");
const zon = @import("build.zig.zon");

pub fn build(b: *std.Build) void {
    const semver = std.SemanticVersion.parse(zon.version) catch @panic("Invalid version in build.zig.zon");
    const build_opts = b.addOptions();
    build_opts.addOption([]const u8, "version", zon.version);
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const linkage = b.option(
        std.builtin.LinkMode,
        "linkage",
        "Static or dynamic linkage for libzigniter (default: dynamic)",
    ) orelse .dynamic;

    const versioned_lib = b.option(
        bool,
        "versioned-lib",
        "Emit versioned .so/.dylib symlinks (requires symlink privileges on Windows host)",
    ) orelse (@import("builtin").os.tag != .windows);

    const core_mod = b.addModule("zigniter", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    core_mod.addOptions("build_options", build_opts);

    const capi_mod = b.createModule(.{
        .root_source_file = b.path("src/c_api.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "zigniter", .module = core_mod },
        },
    });

    const lib = b.addLibrary(.{
        .name = "zigniter",
        .linkage = linkage,
        .root_module = capi_mod,
        .version = if (target.result.os.tag != .windows and versioned_lib)
            .{ .major = semver.major, .minor = semver.minor, .patch = semver.patch }
        else
            null,
    });
    lib.installHeader(b.path("include/zigniter.h"), "zigniter.h");
    b.installArtifact(lib);

    const cli_mod = b.createModule(.{
        .root_source_file = b.path("src/cli/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zigniter", .module = core_mod },
        },
    });

    const exe = b.addExecutable(.{
        .name = "zigniter",
        .root_module = cli_mod,
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run Zigniter CLI");
    run_step.dependOn(&run_cmd.step);

    const core_tests = b.addTest(.{
        .root_module = core_mod,
    });
    const capi_tests = b.addTest(.{
        .root_module = capi_mod,
    });
    const cli_tests = b.addTest(.{
        .root_module = cli_mod,
    });

    const test_step = b.step("test", "Run Zigniter core, C-ABI and CLI tests");
    test_step.dependOn(&b.addRunArtifact(core_tests).step);
    test_step.dependOn(&b.addRunArtifact(capi_tests).step);
    test_step.dependOn(&b.addRunArtifact(cli_tests).step);
}
