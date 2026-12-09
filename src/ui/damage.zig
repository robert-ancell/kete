//! What changed on the screen between frames, so only that is redrawn.
//!
//! While painting, each node's own drawing is fingerprinted (the canvas
//! notes every shape, its position, colour and clip, and the node's place
//! in the painting order; see `gfx.Record`). A node whose fingerprint or
//! area differs from the last frame damages both its old and new areas, as
//! does a node that is no longer painted or is removed. GPU draws count as
//! changed every frame unless their widget gives a key.
//!
//! The damage is kept as a few rectangles. A window's buffers are reused
//! in turn, so a buffer last drawn `age` frames ago misses the damage of
//! the frames since: `repaint` gives that, from a short history, and
//! everything outside it still holds the right picture.
//!
//! A scroll view with a background of its own may scroll by moving what a
//! buffer holds of it (`scrollCopy`), so that only what scrolled into view
//! and what changed is drawn (`copyPlan`). Its content is fingerprinted
//! as if it were not scrolled (each node's `shift`), so what only moved
//! with it is not damaged; what is drawn over the scroll view after its
//! content (its bar, what is above it) is drawn again where it is, and
//! where the move took what it drew before.

const std = @import("std");
const gfx = @import("gfx");
const geometry = @import("geometry.zig");
const widget = @import("widget.zig");

const Rect = geometry.Rect;
const Node = widget.WidgetNode;

/// Rectangles in window pixels (whole pixels), overlapping ones merged:
/// no two overlap, so a renderer drawing each in turn draws every pixel
/// once (what is see-through is blended once).
pub const Region = struct {
    pub const max_rects = 4;

    rects: [max_rects]Rect = undefined,
    len: usize = 0,

    pub fn slice(r: *const Region) []const Rect {
        return r.rects[0..r.len];
    }

    pub fn isEmpty(r: *const Region) bool {
        return r.len == 0;
    }

    /// Adds `area` (made whole pixels): merged with the rectangles it
    /// touches, or, when there are already as many as can be kept, with the
    /// one that grows least.
    pub fn add(r: *Region, area: Rect) void {
        if (!(area.w > 0 and area.h > 0)) return;
        const x0 = @floor(area.x);
        const y0 = @floor(area.y);
        var a: Rect = .{ .x = x0, .y = y0, .w = @ceil(area.x + area.w) - x0, .h = @ceil(area.y + area.h) - y0 };
        var i: usize = 0;
        while (i < r.len) {
            if (touches(r.rects[i], a)) {
                a = r.rects[i].unite(a);
                r.rects[i] = r.rects[r.len - 1];
                r.len -= 1;
                i = 0;
            } else i += 1;
        }
        if (r.len < max_rects) {
            r.rects[r.len] = a;
            r.len += 1;
            return;
        }
        var best: usize = 0;
        var best_growth = std.math.inf(f32);
        for (r.rects[0..r.len], 0..) |q, j| {
            const growth = area_(q.unite(a)) - area_(q);
            if (growth < best_growth) {
                best = j;
                best_growth = growth;
            }
        }
        const merged = r.rects[best].unite(a);
        r.rects[best] = r.rects[r.len - 1];
        r.len -= 1;
        r.add(merged);
    }

    pub fn addRegion(r: *Region, other: *const Region) void {
        for (other.slice()) |q| r.add(q);
    }

    /// Within `bounds` (rectangles outside it go).
    pub fn clip(r: *Region, bounds: Rect) void {
        var out: Region = .{};
        for (r.slice()) |q| if (q.intersect(bounds)) |c| out.add(c);
        r.* = out;
    }

    fn touches(a: Rect, b: Rect) bool {
        return a.x <= b.x + b.w and b.x <= a.x + a.w and a.y <= b.y + b.h and b.y <= a.y + a.h;
    }

    fn area_(a: Rect) f32 {
        return a.w * a.h;
    }
};

/// Pixels moved within a frame, for what scrolled: those in `area` (a
/// scroll view's, in window pixels), by `d`.
pub const Copy = struct {
    area: Rect,
    d: [2]f32,
};

/// Where a node is painted, for a frame that moves pixels (see
/// `Tracker.scrollCopy`).
pub const Layer = enum {
    /// Before the content of the scroll view that moved, or not over it.
    before,
    /// In its content: moved with it.
    content,
    /// After its content: drawn over it, so not moved.
    after,
};

/// A frame's damage, kept for buffers that missed it.
pub const Past = struct {
    /// What changed on the screen.
    plain: Region = .{},
    /// What a buffer whose pixels were moved by `copy` must draw (`plain`
    /// if none).
    copied: Region = .{},
    copy: ?Copy = null,
};

/// What a buffer last drawn some frames ago may do instead of drawing
/// `Tracker.repaint`: move what is in `area` by `d`, and draw `region`.
pub const CopyPlan = struct {
    area: Rect,
    d: [2]f32,
    region: Region,
};

pub const Tracker = struct {
    /// Frames of damage kept, for buffers this old.
    pub const history_len = 4;

    /// This frame's damage.
    frame: Region = .{},
    /// This frame's damage for a buffer whose pixels `copy` moved (`frame`
    /// until then).
    copied: Region = .{},
    /// The pixels this frame moves, for a scroll view that scrolled.
    copy: ?Copy = null,
    /// The scroll view `copy` is for, and how far its content's shift
    /// changed (logical pixels).
    copy_node: ?*const Node = null,
    copy_shift: [2]f32 = .{ 0, 0 },
    /// Where what is being painted is, with `copy`.
    layer: Layer = .before,
    /// The damage of the frames before, most recent first.
    history: [history_len]Past = @splat(.{}),
    /// How many entries of `history` are known.
    known: usize = 0,
    size: [2]f32 = .{ 0, 0 },
    frame_no: u64 = 0,

    pub fn window(t: *const Tracker) Rect {
        return .{ .x = 0, .y = 0, .w = t.size[0], .h = t.size[1] };
    }

    /// Starts a frame of this size (a new size damages everything).
    ///
    /// Buffer ages count frames shown, and a frame that changed nothing is
    /// not shown, so only frames with damage are kept in the history: every
    /// frame that has damage must be shown.
    pub fn begin(t: *Tracker, frame_no: u64, width: u32, height: u32) void {
        if (t.frame_no != 0 and !t.frame.isEmpty()) {
            std.mem.copyBackwards(Past, t.history[1..], t.history[0 .. history_len - 1]);
            t.history[0] = .{ .plain = t.frame, .copied = if (t.copy != null) t.copied else t.frame, .copy = t.copy };
            t.known = @min(t.known + 1, history_len);
        }
        t.frame = .{};
        t.copied = .{};
        t.copy = null;
        t.copy_node = null;
        t.layer = .before;
        t.frame_no = frame_no;
        t.resize(width, height);
    }

    /// Updates the current frame's window size (invalidating the frame if
    /// it changed).
    pub fn resize(t: *Tracker, width: u32, height: u32) void {
        const size = [2]f32{ @floatFromInt(width), @floatFromInt(height) };
        if (size[0] != t.size[0] or size[1] != t.size[1]) {
            t.size = size;
            t.invalidate();
        }
    }

    /// Marks the entire window as damaged and invalidates older buffers
    /// (e.g. when the window's size or surface clear colour changes).
    pub fn invalidate(t: *Tracker) void {
        t.frame.add(t.window());
        t.copied.add(t.window());
        t.known = 0;
    }

    /// Damages `area`, for every buffer.
    pub fn add(t: *Tracker, area: ?Rect) void {
        t.addPlain(area);
        t.addCopied(area);
    }

    fn addPlain(t: *Tracker, area: ?Rect) void {
        const a = area orelse return;
        if (a.intersect(t.window())) |c| t.frame.add(c);
    }

    fn addCopied(t: *Tracker, area: ?Rect) void {
        const a = area orelse return;
        if (a.intersect(t.window())) |c| t.copied.add(c);
    }

    /// Damages, for a buffer whose pixels `copy` moved, where what was in
    /// `area` before is now: moved, if it was in the copy's area.
    fn addMoved(t: *Tracker, area: ?Rect) void {
        const a = area orelse return;
        const c = t.copy orelse return t.addCopied(a);
        var outside: [4]Rect = undefined;
        for (minus(a, c.area, &outside)) |o| t.addCopied(o);
        t.addMovedInside(a);
    }

    /// `addMoved`, of only what was in the copy's area.
    fn addMovedInside(t: *Tracker, area: ?Rect) void {
        const a = area orelse return;
        const c = t.copy orelse return;
        const in = a.intersect(c.area) orelse return;
        t.addCopied((Rect{ .x = in.x + c.d[0], .y = in.y + c.d[1], .w = in.w, .h = in.h }).intersect(c.area));
    }

    /// The scroll view `n` (painted with no transform, its content filling
    /// `area`, in window pixels, with an opaque background under it)
    /// scrolled: its content's shift changed by `shift` (logical pixels),
    /// moving it `d` on the screen (whole pixels). The pixels in `area` are
    /// moved with it (only one scroll view's, in a frame), so only what
    /// scrolled into view is damaged, and what changed. False if it is not.
    pub fn scrollCopy(t: *Tracker, n: *const Node, area: Rect, shift: [2]f32, d: [2]f32) bool {
        if (t.copy != null) return false;
        const in = area.intersect(t.window()) orelse return false;
        if (!(in.w > 0 and in.h > 0) or (d[0] == 0 and d[1] == 0)) return false;
        // What was damaged so far is damaged as it is (before the scroll
        // view, it is under it).
        t.copied = t.frame;
        t.copy = .{ .area = in, .d = d };
        t.copy_node = n;
        t.copy_shift = shift;
        // What scrolled into view.
        t.addExposed(in, d);
        return true;
    }

    fn addExposed(t: *Tracker, area: Rect, d: [2]f32) void {
        var out: [4]Rect = undefined;
        for (minus(area, .{ .x = area.x + d[0], .y = area.y + d[1], .w = area.w, .h = area.h }, &out)) |r| t.copied.add(r);
    }

    /// A node has been painted (in `slot`: its `paint`, or `paint_over`),
    /// drawing what `rec` noted, with its content's fingerprint unshifted
    /// by `shift` (see `gfx.Canvas.hash_shift`).
    pub fn painted(t: *Tracker, slot: *Painted, rec: *const gfx.Record, shift: [2]f32) void {
        const hash = rec.final();
        const old = slot.*;
        const same = old.valid and old.hash == hash and std.meta.eql(old.bounds, rec.bounds) and std.meta.eql(old.shift, shift);
        slot.* = .{ .valid = true, .hash = hash, .bounds = rec.bounds, .frame = t.frame_no, .shift = shift };
        if (!same) {
            if (old.valid) t.addPlain(old.bounds);
            t.addPlain(rec.bounds);
        }
        if (t.copy == null or old.frame == t.frame_no) {
            // As it is (and painted again in the same frame: as it was the
            // first time).
            if (!same) {
                if (old.valid) t.addCopied(old.bounds);
                t.addCopied(rec.bounds);
            }
            return;
        }
        switch (t.layer) {
            .before => if (!same) {
                if (old.valid) t.addCopied(old.bounds);
                t.addCopied(rec.bounds);
            },
            .content => {
                const moved_with = old.valid and old.hash == hash and
                    shift[0] - old.shift[0] == t.copy_shift[0] and shift[1] - old.shift[1] == t.copy_shift[1];
                if (!moved_with) {
                    if (old.valid) t.addMoved(old.bounds);
                    t.addCopied(rec.bounds);
                }
            },
            .after => {
                // Drawn again over what moved under it, and where the move
                // took what it drew.
                if (old.valid) {
                    if (same) t.addMovedInside(old.bounds) else {
                        t.addMoved(old.bounds);
                        t.addCopied(old.bounds);
                    }
                }
                if (same) {
                    if (rec.bounds) |b| t.addCopied(b.intersect(t.copy.?.area));
                } else t.addCopied(rec.bounds);
            },
        }
    }

    /// Damages where nodes were painted last frame and not this one.
    pub fn sweep(t: *Tracker, n: *Node) void {
        if (n.paint.valid and n.paint.frame != t.frame_no) {
            t.gone(n.paint.bounds);
            n.paint.valid = false;
        }
        if (n.paint_over.valid and n.paint_over.frame != t.frame_no) {
            t.gone(n.paint_over.bounds);
            n.paint_over.valid = false;
        }
        for (n.children.items) |ch| t.sweep(ch);
    }

    /// A node is being freed: where it was painted is damaged.
    pub fn removed(t: *Tracker, n: *const Node) void {
        if (n.paint.valid) t.gone(n.paint.bounds);
        if (n.paint_over.valid) t.gone(n.paint_over.bounds);
    }

    /// Where something was painted, and is not now: there, and where a
    /// copy took it.
    fn gone(t: *Tracker, bounds: ?Rect) void {
        t.add(bounds);
        t.addMoved(bounds);
    }

    /// What must be drawn in a buffer last drawn `age` frames ago (1: the
    /// frame before this; 0: never, or its contents are unknown) for it to
    /// show this frame.
    pub fn repaint(t: *const Tracker, age: u32) Region {
        var r = t.frame;
        if (age == 0 or age - 1 > t.known) {
            r = .{};
            r.add(t.window());
            return r;
        }
        for (t.history[0 .. age - 1]) |*h| r.addRegion(&h.plain);
        return r;
    }

    /// What a buffer last drawn `age` frames ago may do instead of drawing
    /// `repaint(age)`: move the pixels of the scroll view that scrolled
    /// since (by as far as it did, in all), and draw less. Null if no
    /// scroll view's pixels may be moved (or those of more than one would
    /// be).
    pub fn copyPlan(t: *const Tracker, age: u32) ?CopyPlan {
        if (age == 0 or age - 1 > t.known) return null;
        // The frames it missed, oldest first, ending with this one.
        var frames: [history_len + 1]Past = undefined;
        const count = age;
        for (0..count - 1) |i| frames[i] = t.history[count - 2 - i];
        frames[count - 1] = .{ .plain = t.frame, .copied = if (t.copy != null) t.copied else t.frame, .copy = t.copy };
        var area: ?Rect = null;
        for (frames[0..count]) |f| if (f.copy) |c| {
            if (area) |a| if (!std.meta.eql(a, c.area)) return null;
            area = c.area;
        };
        const in = area orelse return null;
        // What each frame damaged, moved on by the copies after it.
        var region: Region = .{};
        var total: [2]f32 = .{ 0, 0 };
        for (frames[0..count]) |f| {
            if (f.copy) |c| {
                region = moveWithin(&region, in, c.d);
                total = .{ total[0] + c.d[0], total[1] + c.d[1] };
            }
            region.addRegion(&f.copied);
        }
        // And what moved into view in all.
        var exposed: [4]Rect = undefined;
        for (minus(in, .{ .x = in.x + total[0], .y = in.y + total[1], .w = in.w, .h = in.h }, &exposed)) |r| region.add(r);
        return .{ .area = in, .d = total, .region = region };
    }
};

/// `region`, with what is in `area` moved by `d` (within it: what moves
/// out goes).
fn moveWithin(region: *const Region, area: Rect, d: [2]f32) Region {
    var out: Region = .{};
    for (region.slice()) |q| {
        var outside: [4]Rect = undefined;
        for (minus(q, area, &outside)) |o| out.add(o);
        if (q.intersect(area)) |in| if ((Rect{ .x = in.x + d[0], .y = in.y + d[1], .w = in.w, .h = in.h }).intersect(area)) |m| out.add(m);
    }
    return out;
}

/// `a` less `b`: up to four rectangles, in `out`.
fn minus(a: Rect, b: Rect, out: *[4]Rect) []const Rect {
    const i = a.intersect(b) orelse {
        out[0] = a;
        return out[0..1];
    };
    if (!(i.w > 0 and i.h > 0)) {
        out[0] = a;
        return out[0..1];
    }
    var len: usize = 0;
    // Above and below it, across all of `a`; then beside it.
    const pieces = [4]Rect{
        .{ .x = a.x, .y = a.y, .w = a.w, .h = i.y - a.y },
        .{ .x = a.x, .y = i.y + i.h, .w = a.w, .h = a.y + a.h - (i.y + i.h) },
        .{ .x = a.x, .y = i.y, .w = i.x - a.x, .h = i.h },
        .{ .x = i.x + i.w, .y = i.y, .w = a.x + a.w - (i.x + i.w), .h = i.h },
    };
    for (pieces) |r| if (r.w > 0 and r.h > 0) {
        out[len] = r;
        len += 1;
    };
    return out[0..len];
}

/// What a node drew last time it was painted.
pub const Painted = struct {
    valid: bool = false,
    hash: u64 = 0,
    bounds: ?Rect = null,
    frame: u64 = 0,
    /// How far its fingerprint was unshifted (see `gfx.Canvas.hash_shift`).
    shift: [2]f32 = .{ 0, 0 },
};

const testing = std.testing;

test "regions merge what touches, and keep at most a few rectangles" {
    var r: Region = .{};
    r.add(.{ .x = 0.5, .y = 0, .w = 10, .h = 10 });
    try testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 11, .h = 10 }, r.slice()[0]);
    r.add(.{ .x = 5, .y = 5, .w = 10, .h = 10 });
    try testing.expectEqual(@as(usize, 1), r.len);
    try testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 15, .h = 15 }, r.slice()[0]);
    for (0..6) |i| r.add(.{ .x = 100 * @as(f32, @floatFromInt(i + 1)), .y = 0, .w = 10, .h = 10 });
    try testing.expectEqual(@as(usize, Region.max_rects), r.len);
    // Everything added is still covered.
    for (0..7) |i| {
        const x = if (i == 0) 0 else 100 * @as(f32, @floatFromInt(i));
        const covered = for (r.slice()) |q| {
            if (q.x <= x and q.x + q.w >= x + 10) break true;
        } else false;
        try testing.expect(covered);
    }
}

test "no two rectangles of a region overlap" {
    var prng: std.Random.DefaultPrng = .init(7);
    const rand = prng.random();
    for (0..200) |_| {
        var r: Region = .{};
        for (0..12) |_| {
            r.add(.{ .x = rand.float(f32) * 300, .y = rand.float(f32) * 200, .w = 1 + rand.float(f32) * 60, .h = 1 + rand.float(f32) * 40 });
            for (r.slice(), 0..) |a, i| for (r.slice()[i + 1 ..]) |b| {
                try testing.expect(!(a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h));
            };
        }
    }
}

test "buffers get the damage of the frames they missed" {
    var t: Tracker = .{};
    t.begin(1, 100, 100);
    // A new size: everything.
    try testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 100, .h = 100 }, t.frame.slice()[0]);
    t.begin(2, 100, 100);
    t.add(.{ .x = 0, .y = 0, .w = 10, .h = 10 });
    t.begin(3, 100, 100);
    t.add(.{ .x = 50, .y = 50, .w = 10, .h = 10 });
    // The buffer from the frame before needs this frame's damage; the one
    // from two frames ago, frame 2's as well.
    try testing.expectEqual(@as(usize, 1), t.repaint(1).len);
    try testing.expectEqual(@as(usize, 2), t.repaint(2).len);
    // Older than what is known, or unknown: everything.
    try testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 100, .h = 100 }, t.repaint(9).slice()[0]);
    try testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 100, .h = 100 }, t.repaint(0).slice()[0]);
    // Nothing changed: nothing to draw in last frame's buffer.
    t.begin(4, 100, 100);
    try testing.expect(t.repaint(1).isEmpty());
    // Frames without changes are not shown, and do not count: the next
    // change's buffer from two shown frames ago still gets frame 3's.
    t.begin(5, 100, 100);
    t.add(.{ .x = 90, .y = 0, .w = 10, .h = 10 });
    try testing.expectEqual(@as(usize, 2), t.repaint(2).len);
}
