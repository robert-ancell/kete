//! The MIDI for part of the window: the notes played on an instrument
//! (a keyboard, pads) and the controls moved, from every one there is.
//! The app reads them only with `App.Options.midi`.
//!
//! A message goes to what has the keyboard, then to what that is in, until
//! one takes it; then to the window's `MidiHandler`s, the innermost first.
//! So a piano view hears what is played while a button has the keyboard.
//!
//!     cx.make(kete.MidiHandler{ .on_midi = .of(state, State.played), .child = ... })
//!
//! `on_midi` is given each message that comes to it, and returns whether
//! it took it. Only the active window is played to, as with keys.

const widget = @import("widget.zig");

const Widget = widget.Widget;
const Node = widget.WidgetNode;
const Event = widget.Event;

pub const MidiHandler = struct {
    /// Given each message that comes to it: whether it took it.
    on_midi: widget.Handler(widget.MidiMessage),
    /// The part of the window whose MIDI it handles.
    child: ?Widget = null,

    pub fn event(self: *const MidiHandler, _: *Node, e: Event) bool {
        return switch (e) {
            .midi => |m| self.on_midi.call(m),
            else => false,
        };
    }
};
