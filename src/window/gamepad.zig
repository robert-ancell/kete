//! Games controllers (gamepads), each as a W3C "Standard Gamepad":
//! seventeen buttons (A, B, X, Y, the shoulder buttons, the triggers,
//! select, start, the sticks pressed in, the D-pad's four and home) and
//! four axes (the left stick across and down, then the right's), from -1
//! to 1.
//!
//! On Linux they are read from their input devices (/dev/input/eventN),
//! as games do: Wayland has no protocol for them, so compositors leave
//! them to apps. The user may read a controller's node (systemd's logind
//! gives the seat's user them; Dazzle gives its user every input device).
//! Elsewhere there are none yet.
//!
//!     var pads: kete.window.Gamepads = undefined;
//!     pads.init(display);
//!     defer pads.deinit();
//!     // ... after each wait:
//!     for (pads.takeEvents()) |e| switch (e) { .button => |b| ..., else => {} };
//!
//! A controller is read wherever the app's window is: like a keyboard's
//! keys, an app should act on it only while its window is the active one.
//!
//! The kernel's drivers name a controller's buttons by where they are
//! (BTN_SOUTH, the bottom one, is A) and its sticks by their axes; a
//! generic one (HID's own driver's) may have its right stick as Z and RZ,
//! its triggers as the brake and the gas, and its D-pad as a hat. Each is
//! mapped to the standard layout (`Mapping`), and only what changed is
//! reported.

const std = @import("std");
const builtin = @import("builtin");
const window = @import("window.zig");

const linux = std.os.linux;
const is_linux = builtin.os.tag == .linux;

/// The standard gamepad's buttons, in its order.
pub const Button = enum(u8) {
    a,
    b,
    x,
    y,
    left_shoulder,
    right_shoulder,
    left_trigger,
    right_trigger,
    select,
    start,
    left_stick,
    right_stick,
    up,
    down,
    left,
    right,
    home,
};

/// The standard gamepad's axes, in its order: from -1 (left, up) to 1.
pub const Axis = enum(u8) { left_x, left_y, right_x, right_y };

/// What a controller did. `pad` is which (from 0, while it is connected);
/// `frame` ends a group of changes that happened together.
pub const Event = union(enum) {
    added: u8,
    removed: u8,
    /// A button pressed, or let go: `value` is how far (0 to 1: a
    /// trigger's may be part way).
    button: struct { pad: u8, button: Button, pressed: bool, value: f32 },
    axis: struct { pad: u8, axis: Axis, value: f32 },
    frame: u8,
};

/// The most controllers read at once.
pub const max_pads = 4;

/// The controllers connected: found when made, and as they are plugged
/// in (or paired), and dropped when they go. Their nodes are watched on
/// the display given to `init`, so its windows' waits wake for them.
/// It must not move after `init`.
pub const Gamepads = struct {
    display: window.Display,
    pads: [max_pads]Pad = undefined,
    open: [max_pads]bool = @splat(false),
    /// Watching /dev/input for nodes made, or given to the user.
    nodes: ?Watch = null,
    events: [256]Event = undefined,
    len: usize = 0,

    pub fn init(g: *Gamepads, display: window.Display) void {
        g.* = .{ .display = display };
        if (!is_linux) return;
        const rc = linux.inotify_init1(linux.IN.NONBLOCK | linux.IN.CLOEXEC);
        if (linux.errno(rc) == .SUCCESS) {
            const fd: linux.fd_t = @intCast(rc);
            if (linux.errno(linux.inotify_add_watch(fd, "/dev/input", linux.IN.CREATE | linux.IN.ATTRIB)) == .SUCCESS) {
                g.nodes = .{ .gamepads = g, .fd = fd };
                display.watch(g.nodes.?.source(), true);
            } else _ = linux.close(fd);
        }
        g.scan();
    }

    pub fn deinit(g: *Gamepads) void {
        if (!is_linux) return;
        for (&g.pads, g.open) |*p, open| if (open) g.drop(p);
        if (g.nodes) |*w| {
            g.display.watch(w.source(), false);
            _ = linux.close(w.fd);
        }
        g.nodes = null;
    }

    /// What the controllers did since the last call (with those that came
    /// and went).
    pub fn takeEvents(g: *Gamepads) []const Event {
        defer g.len = 0;
        return g.events[0..g.len];
    }

    /// Whether `pad` is connected.
    pub fn connected(g: *const Gamepads, pad: u8) bool {
        return pad < max_pads and g.open[pad];
    }

    /// A connected controller's name, as its driver gives it.
    pub fn name(g: *const Gamepads, pad: u8) []const u8 {
        if (!g.connected(pad)) return "";
        return std.mem.sliceTo(&g.pads[pad].name, 0);
    }

    fn push(g: *Gamepads, e: Event) void {
        if (g.len == g.events.len) return;
        g.events[g.len] = e;
        g.len += 1;
    }

    /// Opens the controllers among /dev/input's nodes not open yet.
    fn scan(g: *Gamepads) void {
        const dir_rc = linux.open("/dev/input", .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
        if (linux.errno(dir_rc) != .SUCCESS) return;
        const dir: linux.fd_t = @intCast(dir_rc);
        defer _ = linux.close(dir);
        var buf: [2048]u8 align(8) = undefined;
        while (true) {
            const rc = linux.getdents64(dir, &buf, buf.len);
            if (linux.errno(rc) != .SUCCESS or rc == 0) return;
            var at: usize = 0;
            while (at < rc) {
                const reclen = std.mem.readInt(u16, buf[at + 16 ..][0..2], .native);
                const node = std.mem.sliceTo(buf[at + 19 .. at + reclen], 0);
                at += reclen;
                if (eventNumber(node)) |n| g.openNode(n);
            }
        }
    }

    /// Opens /dev/input/event`n` if it is a controller not open yet.
    fn openNode(g: *Gamepads, n: u16) void {
        for (g.pads, g.open) |p, open| if (open and p.number == n) return;
        const slot = std.mem.indexOfScalar(bool, &g.open, false) orelse return;
        var path_buf: [32]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&path_buf, "/dev/input/event{d}", .{n}, 0) catch return;
        const rc = linux.open(path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true }, 0);
        if (linux.errno(rc) != .SUCCESS) return;
        const fd: linux.fd_t = @intCast(rc);
        const mapping = probe(fd) orelse {
            _ = linux.close(fd);
            return;
        };
        const p = &g.pads[slot];
        p.* = .{ .gamepads = g, .index = @intCast(slot), .number = n, .fd = fd, .mapping = mapping };
        _ = linux.ioctl(fd, linux.IOCTL.IOR('E', 0x06, [64]u8), @intFromPtr(&p.name));
        p.name[p.name.len - 1] = 0;
        g.open[slot] = true;
        g.display.watch(p.source(), true);
        g.push(.{ .added = p.index });
    }

    /// A controller gone (unplugged, disconnected).
    fn drop(g: *Gamepads, p: *Pad) void {
        g.display.watch(p.source(), false);
        _ = linux.close(p.fd);
        g.open[p.index] = false;
        g.push(.{ .removed = p.index });
    }
};

/// linux/input.h's struct input_event (its time as two longs).
const RawEvent = extern struct { sec: usize, usec: usize, type: u16, code: u16, value: i32 };

/// One controller, read through the display's waits.
const Pad = struct {
    gamepads: *Gamepads,
    index: u8,
    /// N of its node, /dev/input/eventN.
    number: u16,
    fd: linux.fd_t,
    mapping: Mapping,
    name: [64]u8 = @splat(0),
    raw: [32]RawEvent = undefined,
    vec: [1][]u8 = undefined,

    fn source(p: *Pad) window.Source {
        return .{ .ctx = p, .fd = p.fd, .read = read, .done = done };
    }

    fn read(ctx: *anyopaque) ?std.Io.Operation {
        const p: *Pad = @ptrCast(@alignCast(ctx));
        p.vec = .{std.mem.sliceAsBytes(&p.raw)};
        return .{ .file_read_streaming = .{ .file = .{ .handle = p.fd, .flags = .{ .nonblocking = true } }, .data = &p.vec } };
    }

    fn done(ctx: *anyopaque, result: std.Io.Operation.Result) void {
        const p: *Pad = @ptrCast(@alignCast(ctx));
        const g = p.gamepads;
        const n = result.file_read_streaming catch |err| {
            if (err != error.WouldBlock and err != error.Canceled) g.drop(p);
            return;
        };
        if (n == 0) return g.drop(p);
        for (p.raw[0 .. n / @sizeOf(RawEvent)]) |r| {
            var changes: [8]Mapping.Change = undefined;
            for (p.mapping.feed(r.type, r.code, r.value, &changes)) |c| g.push(switch (c) {
                .button => |b| .{ .button = .{ .pad = p.index, .button = b.button, .pressed = b.pressed, .value = b.value } },
                .axis => |a| .{ .axis = .{ .pad = p.index, .axis = a.axis, .value = a.value } },
                .frame => .{ .frame = p.index },
            });
        }
    }
};

/// The watch on /dev/input: read, it scans for new controllers.
const Watch = struct {
    gamepads: *Gamepads,
    fd: linux.fd_t,
    buf: [1024]u8 align(@alignOf(linux.inotify_event)) = undefined,
    vec: [1][]u8 = undefined,

    fn source(w: *Watch) window.Source {
        return .{ .ctx = w, .fd = w.fd, .read = read, .done = done };
    }

    fn read(ctx: *anyopaque) ?std.Io.Operation {
        const w: *Watch = @ptrCast(@alignCast(ctx));
        w.vec = .{&w.buf};
        return .{ .file_read_streaming = .{ .file = .{ .handle = w.fd, .flags = .{ .nonblocking = true } }, .data = &w.vec } };
    }

    fn done(ctx: *anyopaque, result: std.Io.Operation.Result) void {
        const w: *Watch = @ptrCast(@alignCast(ctx));
        _ = result.file_read_streaming catch return;
        w.gamepads.scan();
    }
};

/// N for a node named "eventN".
fn eventNumber(node: []const u8) ?u16 {
    if (!std.mem.startsWith(u8, node, "event")) return null;
    return std.fmt.parseInt(u16, node["event".len..], 10) catch null;
}

// linux/input-event-codes.h's.
const ev_syn = 0x00;
const ev_key = 0x01;
const ev_abs = 0x03;
const syn_report = 0;
const btn_joystick = 0x120;
const btn_south = 0x130;
const btn_east = 0x131;
const btn_north = 0x133;
const btn_west = 0x134;
const btn_tl = 0x136;
const btn_tr = 0x137;
const btn_tl2 = 0x138;
const btn_tr2 = 0x139;
const btn_select = 0x13a;
const btn_start = 0x13b;
const btn_mode = 0x13c;
const btn_thumbl = 0x13d;
const btn_thumbr = 0x13e;
const btn_dpad_up = 0x220;
const btn_dpad_down = 0x221;
const btn_dpad_left = 0x222;
const btn_dpad_right = 0x223;
const abs_x = 0x00;
const abs_y = 0x01;
const abs_z = 0x02;
const abs_rx = 0x03;
const abs_ry = 0x04;
const abs_rz = 0x05;
const abs_gas = 0x09;
const abs_brake = 0x0a;
const abs_hat0x = 0x10;
const abs_hat0y = 0x11;
/// The axes a controller's sticks, triggers and hat may be.
const abs_count = abs_hat0y + 1;

/// linux/input.h's struct input_absinfo.
const AbsInfo = extern struct { value: i32, minimum: i32, maximum: i32, fuzz: i32, flat: i32, resolution: i32 };

/// How a node's buttons and axes map to the standard gamepad's, if it is
/// a controller (it has a gamepad's A button, or a joystick's trigger).
fn probe(fd: linux.fd_t) ?Mapping {
    var keys: [btn_south / 8 + 1]u8 = @splat(0);
    if (linux.errno(linux.ioctl(fd, linux.IOCTL.IOR('E', 0x20 + ev_key, @TypeOf(keys)), @intFromPtr(&keys))) != .SUCCESS) return null;
    if (!isController(&keys)) return null;
    var abs_bits: [8]u8 = @splat(0);
    _ = linux.ioctl(fd, linux.IOCTL.IOR('E', 0x20 + ev_abs, [8]u8), @intFromPtr(&abs_bits));
    var ranges: [abs_count]?Range = @splat(null);
    for (&ranges, 0..) |*r, code| {
        if (!hasBit(&abs_bits, @intCast(code))) continue;
        var info: AbsInfo = undefined;
        if (linux.errno(linux.ioctl(fd, linux.IOCTL.IOR('E', @intCast(0x40 + code), AbsInfo), @intFromPtr(&info))) != .SUCCESS) continue;
        r.* = .{ .min = info.minimum, .max = info.maximum, .flat = info.flat };
    }
    return .init(ranges);
}

fn hasBit(bits: []const u8, bit: u16) bool {
    return bit / 8 < bits.len and bits[bit / 8] & (@as(u8, 1) << @intCast(bit % 8)) != 0;
}

/// Whether a device with these key bits is a controller.
fn isController(keys: []const u8) bool {
    return hasBit(keys, btn_south) or hasBit(keys, btn_joystick);
}

/// An absolute axis's range, and how near its middle counts as the
/// middle.
pub const Range = struct { min: i32, max: i32, flat: i32 = 0 };

/// How one controller's buttons and axes are the standard gamepad's, and
/// what they were last.
pub const Mapping = struct {
    /// Which of its axes each standard one is, and each trigger.
    sticks: [4]?Source = @splat(null),
    triggers: [2]?Source = @splat(null),
    pressed: [17]bool = @splat(false),
    values: [17]f32 = @splat(0),
    axis_values: [4]f32 = @splat(0),
    /// Changed since the last frame.
    changed: bool = false,

    const Source = struct { code: u16, range: Range };

    /// What changed.
    pub const Change = union(enum) {
        button: struct { button: Button, pressed: bool, value: f32 },
        axis: struct { axis: Axis, value: f32 },
        frame,
    };

    /// For a controller with these axes (null: it has not that one).
    pub fn init(ranges: [abs_count]?Range) Mapping {
        var m: Mapping = .{};
        const pick = struct {
            fn f(rs: [abs_count]?Range, code: u16) ?Source {
                const r = rs[code] orelse return null;
                return if (r.max > r.min) .{ .code = code, .range = r } else null;
            }
        }.f;
        m.sticks[0] = pick(ranges, abs_x);
        m.sticks[1] = pick(ranges, abs_y);
        if (ranges[abs_rx] != null and ranges[abs_ry] != null) {
            // The right stick as RX and RY: Z and RZ are the triggers.
            m.sticks[2] = pick(ranges, abs_rx);
            m.sticks[3] = pick(ranges, abs_ry);
            m.triggers = .{ pick(ranges, abs_z), pick(ranges, abs_rz) };
        } else {
            // A generic controller's: the right stick as Z and RZ, the
            // triggers as the brake and the gas.
            m.sticks[2] = pick(ranges, abs_z);
            m.sticks[3] = pick(ranges, abs_rz);
            m.triggers = .{ pick(ranges, abs_brake), pick(ranges, abs_gas) };
        }
        return m;
    }

    /// An event from the controller: what it changed (in `out`).
    pub fn feed(m: *Mapping, ev_type: u16, code: u16, value: i32, out: *[8]Change) []Change {
        var n: usize = 0;
        switch (ev_type) {
            ev_key => {
                // 2 is a key's own repeat.
                if (value != 0 and value != 1) return out[0..0];
                const b = buttonOf(code) orelse return out[0..0];
                n = m.button(b, value == 1, if (value == 1) 1 else 0, out, n);
            },
            ev_abs => switch (code) {
                // The D-pad as a hat: -1, 0 or 1 across, and down.
                abs_hat0x => {
                    n = m.button(.left, value < 0, if (value < 0) 1 else 0, out, n);
                    n = m.button(.right, value > 0, if (value > 0) 1 else 0, out, n);
                },
                abs_hat0y => {
                    n = m.button(.up, value < 0, if (value < 0) 1 else 0, out, n);
                    n = m.button(.down, value > 0, if (value > 0) 1 else 0, out, n);
                },
                else => {
                    for (m.sticks, 0..) |maybe, i| if (maybe) |src| if (src.code == code) {
                        const v = centred(src.range, value);
                        if (v != m.axis_values[i]) {
                            m.axis_values[i] = v;
                            m.changed = true;
                            out[n] = .{ .axis = .{ .axis = @fromBackingInt(@intCast(i)), .value = v } };
                            n += 1;
                        }
                    };
                    for (m.triggers, [_]Button{ .left_trigger, .right_trigger }) |maybe, b| if (maybe) |src| if (src.code == code) {
                        const v = fraction(src.range, value);
                        n = m.button(b, v > 0.1, v, out, n);
                    };
                },
            },
            ev_syn => if (code == syn_report and m.changed) {
                m.changed = false;
                out[n] = .frame;
                n += 1;
            },
            else => {},
        }
        return out[0..n];
    }

    fn button(m: *Mapping, b: Button, pressed: bool, value: f32, out: *[8]Change, n: usize) usize {
        const i = @backingInt(b);
        if (m.pressed[i] == pressed and m.values[i] == value) return n;
        m.pressed[i] = pressed;
        m.values[i] = value;
        m.changed = true;
        out[n] = .{ .button = .{ .button = b, .pressed = pressed, .value = value } };
        return n + 1;
    }
};

/// The standard button a key code is: a gamepad's, or a joystick's (its
/// first twelve, in order).
fn buttonOf(code: u16) ?Button {
    return switch (code) {
        btn_south => .a,
        btn_east => .b,
        btn_west => .x,
        btn_north => .y,
        btn_tl => .left_shoulder,
        btn_tr => .right_shoulder,
        btn_tl2 => .left_trigger,
        btn_tr2 => .right_trigger,
        btn_select => .select,
        btn_start => .start,
        btn_thumbl => .left_stick,
        btn_thumbr => .right_stick,
        btn_dpad_up => .up,
        btn_dpad_down => .down,
        btn_dpad_left => .left,
        btn_dpad_right => .right,
        btn_mode => .home,
        btn_joystick...btn_joystick + 11 => @fromBackingInt(@intCast(code - btn_joystick)),
        else => null,
    };
}

/// A stick's position, from -1 to 1 (0 within its flat middle).
fn centred(r: Range, value: i32) f32 {
    const min: f32 = @floatFromInt(r.min);
    const max: f32 = @floatFromInt(r.max);
    const half = (max - min) / 2;
    const d = @as(f32, @floatFromInt(value)) - (min + half);
    const flat: f32 = @floatFromInt(@max(r.flat, 0));
    if (@abs(d) <= flat or half <= flat) return 0;
    return std.math.clamp(std.math.sign(d) * (@abs(d) - flat) / (half - flat), -1, 1);
}

/// A trigger's, from 0 to 1.
fn fraction(r: Range, value: i32) f32 {
    const v = @as(f32, @floatFromInt(value - r.min)) / @as(f32, @floatFromInt(r.max - r.min));
    return std.math.clamp(v, 0, 1);
}

const testing = std.testing;

/// Feeds `events` ({type, code, value}); all they changed.
fn feedAll(m: *Mapping, events: []const [3]i32, out: []Mapping.Change) []Mapping.Change {
    var n: usize = 0;
    for (events) |e| {
        var some: [8]Mapping.Change = undefined;
        for (m.feed(@intCast(e[0]), @intCast(e[1]), e[2], &some)) |c| {
            out[n] = c;
            n += 1;
        }
    }
    return out[0..n];
}

test "a controller's buttons and sticks, as the standard gamepad's" {
    var ranges: [abs_count]?Range = @splat(null);
    for ([_]u16{ abs_x, abs_y, abs_rx, abs_ry }) |c| ranges[c] = .{ .min = -32768, .max = 32767, .flat = 4000 };
    for ([_]u16{ abs_z, abs_rz }) |c| ranges[c] = .{ .min = 0, .max = 255 };
    for ([_]u16{ abs_hat0x, abs_hat0y }) |c| ranges[c] = .{ .min = -1, .max = 1 };
    var m: Mapping = .init(ranges);
    var out: [16]Mapping.Change = undefined;
    // A pressed, and the left stick all the way left; then a frame.
    const a = feedAll(&m, &.{ .{ ev_key, btn_south, 1 }, .{ ev_abs, abs_x, -32768 }, .{ ev_syn, syn_report, 0 } }, &out);
    try testing.expectEqual(3, a.len);
    try testing.expectEqual(Button.a, a[0].button.button);
    try testing.expect(a[0].button.pressed);
    try testing.expectEqual(Axis.left_x, a[1].axis.axis);
    try testing.expectEqual(-1, a[1].axis.value);
    try testing.expect(a[2] == .frame);
    // Within the flat middle: the middle. Nothing new: no frame.
    const middle = feedAll(&m, &.{ .{ ev_abs, abs_x, 3000 }, .{ ev_syn, syn_report, 0 } }, &out);
    try testing.expectEqual(0, middle[0].axis.value);
    try testing.expectEqual(0, feedAll(&m, &.{ .{ ev_abs, abs_x, 2000 }, .{ ev_syn, syn_report, 0 } }, &out).len);
    // The right stick (RX, RY), a trigger half pulled (Z), the hat up.
    const more = feedAll(&m, &.{ .{ ev_abs, abs_ry, 32767 }, .{ ev_abs, abs_z, 128 }, .{ ev_abs, abs_hat0y, -1 } }, &out);
    try testing.expectEqual(Axis.right_y, more[0].axis.axis);
    try testing.expectEqual(1, more[0].axis.value);
    try testing.expectEqual(Button.left_trigger, more[1].button.button);
    try testing.expectApproxEqAbs(0.5, more[1].button.value, 0.01);
    try testing.expect(more[1].button.pressed);
    try testing.expectEqual(Button.up, more[2].button.button);
    // The hat back: up let go (down was never pressed: nothing).
    const back = feedAll(&m, &.{.{ ev_abs, abs_hat0y, 0 }}, &out);
    try testing.expectEqual(1, back.len);
    try testing.expect(!back[0].button.pressed);
    // A key's repeat is not a press.
    try testing.expectEqual(0, feedAll(&m, &.{.{ ev_key, btn_south, 2 }}, &out).len);
}

test "a generic controller's right stick is Z and RZ" {
    var ranges: [abs_count]?Range = @splat(null);
    for ([_]u16{ abs_x, abs_y, abs_z, abs_rz }) |c| ranges[c] = .{ .min = 0, .max = 255 };
    var m: Mapping = .init(ranges);
    var out: [4]Mapping.Change = undefined;
    const r = feedAll(&m, &.{.{ ev_abs, abs_rz, 0 }}, &out);
    try testing.expectEqual(Axis.right_y, r[0].axis.axis);
    try testing.expectEqual(-1, r[0].axis.value);
    try testing.expect(m.triggers[0] == null);
}

test "controllers are told from other devices by their buttons" {
    var keys: [btn_south / 8 + 1]u8 = @splat(0);
    try testing.expect(!isController(&keys));
    keys[btn_south / 8] |= 1 << (btn_south % 8);
    try testing.expect(isController(&keys));
    try testing.expectEqual(Button.right_shoulder, buttonOf(btn_tr).?);
    try testing.expectEqual(Button.b, buttonOf(btn_joystick + 1).?);
    try testing.expect(buttonOf(0x110) == null);
    try testing.expectEqual(3, eventNumber("event3").?);
    try testing.expect(eventNumber("js0") == null);
}
