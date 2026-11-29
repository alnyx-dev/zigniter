const std = @import("std");

fn testCrc32(data: []const u8) u32 {
    var crc: u32 = 0xFFFF_FFFF;
    for (data) |byte| {
        crc ^= byte;
        for (0..8) |_| {
            const mask = @as(u32, 0) -% (crc & 1);
            crc = (crc >> 1) ^ (0xEDB8_8320 & mask);
        }
    }
    return ~crc;
}

pub const ZipEntryInput = struct {
    name: []const u8,
    data: []const u8,
};

pub fn buildStoreZip(a: std.mem.Allocator, entries: []const ZipEntryInput) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);

    const CentralEntry = struct {
        name: []const u8,
        crc: u32,
        len: u32,
        offset: u32,
    };
    var central: std.ArrayList(CentralEntry) = .empty;
    defer central.deinit(a);

    for (entries) |ent| {
        const offset: u32 = @intCast(out.items.len);
        const crc = testCrc32(ent.data);
        const len: u32 = @intCast(ent.data.len);
        const nlen: u16 = @intCast(ent.name.len);

        try out.appendSlice(a, &.{ 0x50, 0x4b, 0x03, 0x04 }); // local header
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 20)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0))); // store
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, crc)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, len)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, len)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, nlen)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0)));
        try out.appendSlice(a, ent.name);
        try out.appendSlice(a, ent.data);

        try central.append(a, .{ .name = ent.name, .crc = crc, .len = len, .offset = offset });
    }

    const cd_offset: u32 = @intCast(out.items.len);
    for (central.items) |c| {
        const nlen: u16 = @intCast(c.name.len);
        try out.appendSlice(a, &.{ 0x50, 0x4b, 0x01, 0x02 });
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 20)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 20)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, c.crc)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, c.len)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, c.len)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, nlen)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, 0)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, c.offset)));
        try out.appendSlice(a, c.name);
    }

    const cd_size: u32 = @intCast(out.items.len - cd_offset);
    const count: u16 = @intCast(central.items.len);
    try out.appendSlice(a, &.{ 0x50, 0x4b, 0x05, 0x06 });
    try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0)));
    try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0)));
    try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, count)));
    try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, count)));
    try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, cd_size)));
    try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, cd_offset)));
    try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0)));
    return try out.toOwnedSlice(a);
}
pub fn cacheVanilla(a: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) !void {
    const runtime = "runtimes/jre-legacy";
    const executable = runtime ++ "/bin/" ++ if (@import("builtin").os.tag == .windows) "java.exe" else "java";
    for ([_][]const u8{ "versions/test-game", "assets/indexes", runtime ++ "/bin" }) |path| {
        try dir.createDirPath(io, path);
    }
    const index = "{\"objects\":{}}";
    var digest: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(index, &digest, .{});
    const hash = std.fmt.bytesToHex(digest, .lower);
    const metadata = try std.fmt.allocPrint(a,
        \\{{"id":"test-game","mainClass":"Vanilla","assetIndex":{{"id":"fixture","sha1":"{s}","size":{d},"url":""}}}}
    , .{ &hash, index.len });
    defer a.free(metadata);
    try dir.writeFile(io, .{ .sub_path = "assets/indexes/fixture.json", .data = index });
    try dir.writeFile(io, .{ .sub_path = "versions/test-game/test-game.json", .data = metadata });
    try dir.writeFile(io, .{ .sub_path = "versions/test-game/test-game.jar", .data = "local artifact" });
    try dir.writeFile(io, .{ .sub_path = executable, .data = "" });
    try dir.writeFile(io, .{ .sub_path = runtime ++ "/.zigniter-stamp", .data = "major=8\nfixture" });
}
