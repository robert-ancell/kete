//! What is played on MIDI instruments and controllers (`zig build run-midi`):
//! the notes held, and the last control moved.

const std = @import("std");
const kete = @import("kete");

pub const Played = struct {
    pub const State = struct {
        /// The notes held, by number.
        held: [128]bool = @splat(false),
        /// The last control moved, and where to.
        control: ?struct { controller: u7, value: u7 } = null,
        bend: i14 = 0,

        pub fn midi(s: *State, m: kete.MidiMessage) bool {
            switch (m) {
                .note_on => |n| s.held[n.note] = true,
                .note_off => |n| s.held[n.note] = false,
                .control => |c| s.control = .{ .controller = c.controller, .value = c.value },
                .pitch_bend => |b| s.bend = b.value,
                else => return false,
            }
            return true;
        }
    };

    pub fn build(_: *const Played, cx: *kete.BuildContext, state: *State) kete.Widget {
        var notes: std.ArrayList(u8) = .empty;
        for (state.held, 0..) |on, n| if (on) {
            const names = [_][]const u8{ "C", "C♯", "D", "D♯", "E", "F", "F♯", "G", "G♯", "A", "A♯", "B" };
            notes.print(cx.arena, "{s}{d} ", .{ names[n % 12], @as(i8, @intCast(n / 12)) - 1 }) catch {};
        };
        return cx.make(kete.MidiHandler{
            .on_midi = .of(state, State.midi),
            .child = cx.make(kete.Align.center(cx.make(kete.Column{
                .fill = false,
                .cross_axis_alignment = .center,
                .spacing = 16,
                .children = cx.makeAll(.{
                    kete.Text{ .text = if (notes.items.len > 0) notes.items else "Play an instrument", .style = .{ .size = 32 } },
                    kete.Text{ .text = if (state.control) |c| cx.fmt("Control {d}: {d}", .{ c.controller, c.value }) else "" },
                    kete.Text{ .text = cx.fmt("Pitch bend: {d}", .{state.bend}) },
                }),
            }))),
        });
    }
};

pub fn main(init: std.process.Init) !void {
    const app = try kete.App.init(init.gpa, init.io, init.minimal.environ, .{
        .app_id = "Kete MIDI",
        .on_quit_request = .quit,
        .on_last_window_closed = .quit,
        .midi = true,
    });
    defer app.deinit();

    const root: Played = .{};
    _ = try app.openWindow(.{
        .title = "MIDI",
        .root = .of(&root),
        .size = .{ 480, 320 },
        .on_close_request = .close,
    });
    try app.run();
}
