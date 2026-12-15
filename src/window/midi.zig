//! MIDI instruments and controllers (keyboards, pads, knobs, drum kits):
//! the notes played on them and the controls moved, from every one there
//! is, USB or Bluetooth.
//!
//! On Linux they are read from the ALSA sequencer (/dev/snd/seq), as
//! desktop MIDI programs do: the app is a sequencer client, and subscribes
//! to every MIDI port that sends, and to those that come later (plugged
//! in, or paired). Elsewhere there are none yet.
//!
//!     var midi: kete.window.Midi = undefined;
//!     midi.init(display, "My App");
//!     defer midi.deinit();
//!     // ... after each wait:
//!     for (midi.takeMessages()) |m| switch (m) { .note_on => |n| ..., else => {} };

const std = @import("std");
const builtin = @import("builtin");
const window = @import("window.zig");

const linux = std.os.linux;
const is_linux = builtin.os.tag == .linux;

/// A note played (`note`: 60 is middle C), or let go.
pub const Note = struct { channel: u4, note: u7, velocity: u7 };

/// What an instrument or controller did.
pub const Message = union(enum) {
    /// A note played (a velocity from 1 to 127: how hard).
    note_on: Note,
    /// A note let go (also a note played with velocity 0, as many send it).
    note_off: Note,
    /// How hard a held note is pressed now (`velocity`).
    key_pressure: Note,
    /// A knob, slider or pedal moved (controller 64: the sustain pedal).
    control: struct { channel: u4, controller: u7, value: u7 },
    /// A sound chosen.
    program: struct { channel: u4, program: u7 },
    /// How hard the keys are pressed now, all of them.
    channel_pressure: struct { channel: u4, value: u7 },
    /// The pitch wheel: from -8192 (down) to 8191; 0 in the middle.
    pitch_bend: struct { channel: u4, value: i14 },
    /// The clock (24 a beat), and its transport.
    clock,
    start,
    @"continue",
    stop,
};

/// The MIDI instruments and controllers: read through the waits of the
/// display given to `init`. It must not move after `init`.
pub const Midi = struct {
    display: window.Display,
    /// The sequencer, if it could be opened.
    fd: ?linux.fd_t = null,
    client: u8 = 0,
    port: u8 = 0,
    messages: [256]Message = undefined,
    len: usize = 0,
    buf: [4096]u8 align(4) = undefined,
    vec: [1][]u8 = undefined,

    /// Starts reading every instrument, as a sequencer client called `name`.
    pub fn init(m: *Midi, display: window.Display, name: []const u8) void {
        m.* = .{ .display = display };
        if (!is_linux) return;
        m.open(name) catch {
            if (m.fd) |fd| _ = linux.close(fd);
            m.fd = null;
            return;
        };
        display.watch(m.source(), true);
    }

    pub fn deinit(m: *Midi) void {
        if (!is_linux) return;
        const fd = m.fd orelse return;
        m.display.watch(m.source(), false);
        _ = linux.close(fd);
        m.fd = null;
    }

    /// What was played since the last call.
    pub fn takeMessages(m: *Midi) []const Message {
        defer m.len = 0;
        return m.messages[0..m.len];
    }

    fn open(m: *Midi, name: []const u8) !void {
        const rc = linux.open("/dev/snd/seq", .{ .ACCMODE = .RDWR, .NONBLOCK = true, .CLOEXEC = true }, 0);
        if (linux.errno(rc) != .SUCCESS) return error.NoSequencer;
        const fd: linux.fd_t = @intCast(rc);
        m.fd = fd;
        var id: c_int = 0;
        try check(linux.ioctl(fd, ioctl_client_id, @intFromPtr(&id)));
        m.client = @intCast(id);

        var info = std.mem.zeroes(ClientInfo);
        info.client = id;
        try check(linux.ioctl(fd, ioctl_get_client_info, @intFromPtr(&info)));
        setName(&info.name, name);
        try check(linux.ioctl(fd, ioctl_set_client_info, @intFromPtr(&info)));

        var port = std.mem.zeroes(PortInfo);
        port.addr.client = m.client;
        setName(&port.name, name);
        port.capability = cap_write | cap_subs_write;
        port.type = type_midi_generic | type_software | type_application;
        try check(linux.ioctl(fd, ioctl_create_port, @intFromPtr(&port)));
        m.port = port.addr.port;

        // Told of ports as they come.
        m.subscribe(.{ .client = system_client, .port = system_announce });
        // And those there are.
        var client = std.mem.zeroes(ClientInfo);
        client.client = -1;
        while (linux.errno(linux.ioctl(fd, ioctl_query_next_client, @intFromPtr(&client))) == .SUCCESS) {
            var p = std.mem.zeroes(PortInfo);
            p.addr = .{ .client = @intCast(client.client), .port = 255 };
            while (linux.errno(linux.ioctl(fd, ioctl_query_next_port, @intFromPtr(&p))) == .SUCCESS) m.portFound(&p);
        }
    }

    /// Subscribes to port `p` if it sends MIDI (and is not this app's own).
    fn portFound(m: *Midi, p: *const PortInfo) void {
        if (!sendsMidi(p.*, m.client)) return;
        m.subscribe(p.addr);
    }

    fn subscribe(m: *Midi, from: Addr) void {
        var s = std.mem.zeroes(Subscribe);
        s.sender = from;
        s.dest = .{ .client = m.client, .port = m.port };
        _ = linux.ioctl(m.fd.?, ioctl_subscribe_port, @intFromPtr(&s));
    }

    fn push(m: *Midi, msg: Message) void {
        if (m.len == m.messages.len) return;
        m.messages[m.len] = msg;
        m.len += 1;
    }

    fn source(m: *Midi) window.Source {
        return .{ .ctx = m, .fd = m.fd.?, .read = read, .done = done };
    }

    fn read(ctx: *anyopaque) ?std.Io.Operation {
        const m: *Midi = @ptrCast(@alignCast(ctx));
        m.vec = .{&m.buf};
        return .{ .file_read_streaming = .{ .file = .{ .handle = m.fd.?, .flags = .{ .nonblocking = true } }, .data = &m.vec } };
    }

    fn done(ctx: *anyopaque, result: std.Io.Operation.Result) void {
        const m: *Midi = @ptrCast(@alignCast(ctx));
        const n = result.file_read_streaming catch return;
        var i: usize = 0;
        while (i + @sizeOf(Event) <= n) {
            var e: Event = undefined;
            @memcpy(std.mem.asBytes(&e), m.buf[i..][0..@sizeOf(Event)]);
            i += @sizeOf(Event);
            // A variable length's bytes follow it.
            if (e.flags & length_mask == length_variable) i += @intCast(@max(0, e.int(0)));
            if (e.type == ev_port_start) {
                var p = std.mem.zeroes(PortInfo);
                p.addr = .{ .client = e.data[0], .port = e.data[1] };
                if (linux.errno(linux.ioctl(m.fd.?, ioctl_get_port_info, @intFromPtr(&p))) == .SUCCESS) m.portFound(&p);
                continue;
            }
            if (messageOf(&e)) |msg| m.push(msg);
        }
    }
};

/// Whether port `p` (not client `self`'s) sends MIDI to subscribers: not a
/// MIDI 2.0 endpoint (its groups' ports send the same, as MIDI 1.0).
fn sendsMidi(p: PortInfo, self: u8) bool {
    if (p.addr.client == system_client or p.addr.client == self) return false;
    if (p.capability & (cap_read | cap_subs_read) != cap_read | cap_subs_read) return false;
    if (p.capability & (cap_no_export | cap_inactive | cap_ump_endpoint) != 0) return false;
    return p.type & type_midi_generic != 0;
}

/// The message for sequencer event `e`, if it is one.
fn messageOf(e: *const Event) ?Message {
    const ch: u4 = @truncate(e.data[0]);
    const value = e.int(8);
    const v7: u7 = @intCast(std.math.clamp(value, 0, 127));
    const note: Note = .{ .channel = ch, .note = @truncate(e.data[1]), .velocity = @truncate(e.data[2]) };
    return switch (e.type) {
        ev_noteon => if (note.velocity == 0) .{ .note_off = note } else .{ .note_on = note },
        ev_noteoff => .{ .note_off = note },
        ev_keypress => .{ .key_pressure = note },
        ev_controller => .{ .control = .{ .channel = ch, .controller = @truncate(@as(u32, @bitCast(e.int(4)))), .value = v7 } },
        ev_pgmchange => .{ .program = .{ .channel = ch, .program = v7 } },
        ev_chanpress => .{ .channel_pressure = .{ .channel = ch, .value = v7 } },
        ev_pitchbend => .{ .pitch_bend = .{ .channel = ch, .value = @intCast(std.math.clamp(value, -8192, 8191)) } },
        ev_clock => .clock,
        ev_start => .start,
        ev_continue => .@"continue",
        ev_stop => .stop,
        else => null,
    };
}

fn check(rc: usize) !void {
    if (linux.errno(rc) != .SUCCESS) return error.SequencerFailed;
}

fn setName(field: *[64]u8, name: []const u8) void {
    const n = @min(name.len, field.len - 1);
    @memcpy(field[0..n], name[0..n]);
    field[n] = 0;
}

// The ALSA sequencer's (sound/asequencer.h).
const Addr = extern struct { client: u8, port: u8 };

const ClientInfo = extern struct {
    client: c_int,
    type: c_int,
    name: [64]u8,
    filter: c_uint,
    multicast_filter: [8]u8,
    event_filter: [32]u8,
    num_ports: c_int,
    event_lost: c_int,
    card: c_int,
    pid: c_int,
    midi_version: c_uint,
    group_filter: c_uint,
    reserved: [48]u8,
};

const PortInfo = extern struct {
    addr: Addr,
    name: [64]u8,
    capability: c_uint,
    type: c_uint,
    midi_channels: c_int,
    midi_voices: c_int,
    synth_voices: c_int,
    read_use: c_int,
    write_use: c_int,
    kernel: ?*anyopaque,
    flags: c_uint,
    time_queue: u8,
    direction: u8,
    ump_group: u8,
    reserved: [57]u8,
};

const Subscribe = extern struct {
    sender: Addr,
    dest: Addr,
    voices: c_uint,
    flags: c_uint,
    queue: u8,
    pad: [3]u8,
    reserved: [64]u8,
};

/// An event: its data are a note (channel, note, velocity), a controller
/// (channel, then the parameter and value as 32-bit numbers at 4 and 8),
/// or an address (client, port: an announcement's).
const Event = extern struct {
    type: u8,
    flags: u8,
    tag: u8,
    queue: u8,
    time: [2]u32,
    source: Addr,
    dest: Addr,
    data: [12]u8,

    fn int(e: *const Event, at: usize) i32 {
        return std.mem.readInt(i32, e.data[at..][0..4], .native);
    }
};

comptime {
    std.debug.assert(@sizeOf(Event) == 28);
}

const system_client = 0;
const system_announce = 1;
const length_variable = 1 << 2;
const length_mask = 3 << 2;

const ev_noteon = 6;
const ev_noteoff = 7;
const ev_keypress = 8;
const ev_controller = 10;
const ev_pgmchange = 11;
const ev_chanpress = 12;
const ev_pitchbend = 13;
const ev_start = 30;
const ev_continue = 31;
const ev_stop = 32;
const ev_clock = 36;
const ev_port_start = 63;

const cap_read = 1 << 0;
const cap_write = 1 << 1;
const cap_subs_read = 1 << 5;
const cap_subs_write = 1 << 6;
const cap_no_export = 1 << 7;
const cap_inactive = 1 << 8;
const cap_ump_endpoint = 1 << 9;
const type_midi_generic = 1 << 1;
const type_software = 1 << 17;
const type_application = 1 << 20;

const ioctl_client_id = linux.IOCTL.IOR('S', 0x01, c_int);
const ioctl_get_client_info = linux.IOCTL.IOWR('S', 0x10, ClientInfo);
const ioctl_set_client_info = linux.IOCTL.IOW('S', 0x11, ClientInfo);
const ioctl_create_port = linux.IOCTL.IOWR('S', 0x20, PortInfo);
const ioctl_get_port_info = linux.IOCTL.IOWR('S', 0x22, PortInfo);
const ioctl_subscribe_port = linux.IOCTL.IOW('S', 0x30, Subscribe);
const ioctl_query_next_client = linux.IOCTL.IOWR('S', 0x51, ClientInfo);
const ioctl_query_next_port = linux.IOCTL.IOWR('S', 0x52, PortInfo);

const testing = std.testing;

fn testEvent(t: u8, data: []const u8) Event {
    var e = std.mem.zeroes(Event);
    e.type = t;
    @memcpy(e.data[0..data.len], data);
    return e;
}

test "sequencer events are messages" {
    try testing.expectEqual(Message{ .note_on = .{ .channel = 2, .note = 60, .velocity = 100 } }, messageOf(&testEvent(ev_noteon, &.{ 2, 60, 100 })).?);
    // A note played softly as can be is let go.
    try testing.expectEqual(Message{ .note_off = .{ .channel = 0, .note = 64, .velocity = 0 } }, messageOf(&testEvent(ev_noteon, &.{ 0, 64, 0 })).?);
    var c = testEvent(ev_controller, &.{1});
    std.mem.writeInt(i32, c.data[4..8], 64, .native);
    std.mem.writeInt(i32, c.data[8..12], 127, .native);
    try testing.expectEqual(Message{ .control = .{ .channel = 1, .controller = 64, .value = 127 } }, messageOf(&c).?);
    var bend = testEvent(ev_pitchbend, &.{0});
    std.mem.writeInt(i32, bend.data[8..12], -8192, .native);
    try testing.expectEqual(Message{ .pitch_bend = .{ .channel = 0, .value = -8192 } }, messageOf(&bend).?);
    try testing.expectEqual(Message.clock, messageOf(&testEvent(ev_clock, &.{})).?);
    try testing.expect(messageOf(&testEvent(ev_port_start, &.{ 128, 0 })) == null);
}

test "only ports that send MIDI are subscribed to" {
    var p = std.mem.zeroes(PortInfo);
    p.addr = .{ .client = 128, .port = 0 };
    p.capability = cap_read | cap_subs_read | cap_write;
    p.type = type_midi_generic;
    try testing.expect(sendsMidi(p, 129));
    // Not its own, nor the system's.
    try testing.expect(!sendsMidi(p, 128));
    var sys_port = p;
    sys_port.addr.client = system_client;
    try testing.expect(!sendsMidi(sys_port, 129));
    // A MIDI 2.0 endpoint (its groups' ports are subscribed to instead).
    var ump = p;
    ump.capability |= cap_ump_endpoint;
    try testing.expect(!sendsMidi(ump, 129));
    // One that only receives.
    var out = p;
    out.capability = cap_write | cap_subs_write;
    try testing.expect(!sendsMidi(out, 129));
}

/// A display that only keeps the source watched (the sequencer's).
const TestDisplay = struct {
    source: ?window.Source = null,

    pub fn watch(d: *TestDisplay, s: window.Source, on: bool) void {
        d.source = if (on) s else null;
    }

    /// Reads what the source has, as a display's wait would.
    fn take(d: *TestDisplay) void {
        const s = d.source.?;
        var pfd = [_]linux.pollfd{.{ .fd = s.fd, .events = linux.POLL.IN, .revents = 0 }};
        while (linux.poll(&pfd, 1, 200) > 0) {
            const op = s.read(s.ctx).?.file_read_streaming;
            const rc = linux.read(s.fd, op.data[0].ptr, op.data[0].len);
            if (linux.errno(rc) != .SUCCESS) return;
            s.done(s.ctx, .{ .file_read_streaming = rc });
        }
    }
};

/// A sequencer client with a port that sends, as an instrument's is.
const TestInstrument = struct {
    fd: linux.fd_t,
    addr: Addr,

    fn open() !TestInstrument {
        const rc = linux.open("/dev/snd/seq", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
        if (linux.errno(rc) != .SUCCESS) return error.SkipZigTest;
        const fd: linux.fd_t = @intCast(rc);
        var id: c_int = 0;
        try check(linux.ioctl(fd, ioctl_client_id, @intFromPtr(&id)));
        return .{ .fd = fd, .addr = .{ .client = @intCast(id), .port = 0 } };
    }

    fn addPort(t: *TestInstrument) !void {
        var p = std.mem.zeroes(PortInfo);
        p.addr.client = t.addr.client;
        setName(&p.name, "test instrument");
        p.capability = cap_read | cap_subs_read;
        p.type = type_midi_generic;
        try check(linux.ioctl(t.fd, ioctl_create_port, @intFromPtr(&p)));
        t.addr.port = p.addr.port;
    }

    fn noteOn(t: *const TestInstrument, note: u8) void {
        var e = std.mem.zeroes(Event);
        e.type = ev_noteon;
        e.queue = 253; // direct
        e.source = t.addr;
        e.dest = .{ .client = 254, .port = 253 }; // its subscribers
        e.data[1] = note;
        e.data[2] = 100;
        _ = linux.write(t.fd, std.mem.asBytes(&e), @sizeOf(Event));
    }
};

test "instruments are read from the sequencer, and those that come later" {
    if (!is_linux) return error.SkipZigTest;
    var instrument = try TestInstrument.open();
    defer _ = linux.close(instrument.fd);
    try instrument.addPort();

    var d: TestDisplay = .{};
    var midi: Midi = undefined;
    midi.init(window.Display.of(&d), "kete test");
    defer midi.deinit();
    if (midi.fd == null) return error.SkipZigTest;

    instrument.noteOn(60);
    d.take();
    var got = midi.takeMessages();
    try testing.expectEqual(1, got.len);
    try testing.expectEqual(60, got[0].note_on.note);

    // Another, plugged in afterwards.
    var later = try TestInstrument.open();
    defer _ = linux.close(later.fd);
    try later.addPort();
    d.take();
    later.noteOn(62);
    d.take();
    got = midi.takeMessages();
    try testing.expectEqual(1, got.len);
    try testing.expectEqual(62, got[0].note_on.note);
}
