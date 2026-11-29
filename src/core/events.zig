pub const EventType = enum(c_int) {
    progress = 1,
    stage = 2,
    game_log = 3,
    exit = 4,
    err = 5,
    auth_code = 6,
    crash_report = 7,
};

pub const Event = struct {
    type: EventType,
    current: u64 = 0,
    total: u64 = 0,
    code: i32 = 0,
    text: []const u8 = "",
};

pub const Callback = *const fn (event: Event, userdata: ?*anyopaque) void;
