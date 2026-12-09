//! Presenting frames (`gfx.Frame`s) in a window with a renderer: on the GPU
//! straight into the window's buffer (a dmabuf on Wayland, or the Metal
//! layer on macOS) if they can, or else into its buffer on the CPU; only
//! what the buffer's age says has to be drawn, and then shown (only what
//! changed). It is done here and now, on the caller's thread.

const std = @import("std");
const gfx = @import("gfx");
const window_mod = @import("window.zig");

const Window = window_mod.Window;
const Viewport = gfx.Viewport;

pub const Presenter = struct {
    /// What draws the frames (none: they cannot be presented).
    renderer: ?gfx.Renderer = null,
    /// The renderer could not draw straight into the window's buffers, so
    /// frames are drawn into them on the CPU.
    no_direct: bool = false,

    /// Draws `frame` into the window's next buffer, and shows it.
    pub fn present(p: *Presenter, win: Window, frame: *const gfx.Frame) !void {
        const r = p.renderer orelse return error.NoRenderer;
        var uncovered_buf: [2][gfx.renderer.max_uncovered]Viewport = undefined;
        // On the GPU straight into the window's buffer (or Metal layer) if
        // they can, or else into the buffer on the CPU.
        if (p.directRenderer()) |dr| direct: {
            if (dr.hasDmabuf()) if (win.beginDmabufFrame()) |f| {
                var vps = frame.repaint(f.age);
                // What scrolled is copied from the last frame, moved, and
                // only what came into view (and what changed) drawn.
                var scrolled: [gfx.frame.Damage.max_rects]Viewport = undefined;
                if (f.target.previous != null and dr.hasDmabufCopy()) if (frame.copy(1)) |c| {
                    if (dr.copyDmabuf(&f.target, c.area, c.dx, c.dy)) {
                        vps = afterCopy(&scrolled, vps, c, f.corners, f.target.content[0], f.target.content[1]);
                    } else |_| vps = frame.repaint(0);
                };
                dr.renderDmabuf(frame.canvases, frame.segments, &f.target, frame.clear, gfx.renderer.uncovered(&uncovered_buf, vps, frame.segments), vps) catch {
                    p.no_direct = true;
                    break :direct;
                };
                f.finish(vps);
                return f.show(frame.damage.slice());
            };
            if (dr.hasD3D11()) if (win.beginD3D11Frame(dr.d3d11Device())) |f| {
                const vps = frame.repaint(f.age);
                dr.renderD3D11(frame.canvases, frame.segments, &f.target, frame.clear, gfx.renderer.uncovered(&uncovered_buf, vps, frame.segments), vps) catch {
                    p.no_direct = true;
                    break :direct;
                };
                f.finish(vps);
                return f.show(frame.damage.slice());
            };
            if (dr.hasMetal()) if (win.beginMetalFrame()) |f| {
                const vps = frame.repaint(f.age);
                dr.renderMetal(frame.canvases, frame.segments, &f.target, frame.clear, gfx.renderer.uncovered(&uncovered_buf, vps, frame.segments), vps) catch {
                    p.no_direct = true;
                    break :direct;
                };
                f.finish(vps);
                return f.show(frame.damage.slice());
            };
        }
        var f = try win.beginSoftwareFrame();
        var vps = frame.repaint(f.age);
        // What scrolled is moved in the buffer, and only what came into
        // view (and what changed) drawn.
        var copied: [gfx.frame.Damage.max_rects + 8]Viewport = undefined;
        if (frame.copy(f.age)) |c| {
            f.target.copyWithin(c.area, c.dx, c.dy);
            vps = withCorners(&copied, c, f.corners, f.target.width, f.target.height);
        }
        f.target.clearViewports(frame.clear, gfx.renderer.uncovered(&uncovered_buf, vps, frame.segments));
        try r.renderSegments(frame.canvases, frame.segments, &f.target, vps);
        f.finish(vps);
        try f.show(frame.damage.slice());
    }

    /// `c.repaint`, and, for a window that rounds its frames' corners
    /// (`corners` into each), what moved out of a corner (drawn over by the
    /// window) and what moved into it (to be drawn over again), in `out`.
    fn withCorners(out: []Viewport, c: *const gfx.Frame.Copy, corners: u32, width: u32, height: u32) []const Viewport {
        var len: usize = 0;
        for (c.repaint.slice()) |v| {
            out[len] = v;
            len += 1;
        }
        if (corners == 0) return out[0..len];
        const k: i32 = @intCast(@min(corners, width, height));
        const w: i32 = @intCast(width);
        const h: i32 = @intCast(height);
        for ([4][2]i32{ .{ 0, 0 }, .{ w - k, 0 }, .{ 0, h - k }, .{ w - k, h - k } }) |at| {
            const corner: Viewport = .{ .x = at[0], .y = at[1], .width = @intCast(k), .height = @intCast(k) };
            const in = intersection(corner, c.area) orelse continue;
            out[len] = in;
            out[len + 1] = intersection(.{ .x = in.x + c.dx, .y = in.y + c.dy, .width = in.width, .height = in.height }, c.area) orelse in;
            len += 2;
        }
        return out[0..len];
    }

    /// What to draw into a buffer drawn `repaint` ago (what it needs) once
    /// `c.area` is copied into it from the frame before, moved (as
    /// `c.repaint` says, from there; with the window's corners as
    /// `withCorners`), in `out`: no more rectangles than a frame's damage
    /// (some joined, if need be).
    fn afterCopy(out: *[gfx.frame.Damage.max_rects]Viewport, repaint: []const Viewport, c: *const gfx.Frame.Copy, corners: u32, width: u32, height: u32) []const Viewport {
        var all: [gfx.frame.Damage.max_rects * 5 + 8]Viewport = undefined;
        // Inside the area, what changed since the frame before.
        var len = withCorners(&all, c, corners, width, height).len;
        // Outside it, what changed since the buffer was drawn.
        for (repaint) |v| {
            for (minus(v, c.area)) |piece| if (piece) |r| {
                all[len] = r;
                len += 1;
            };
        }
        // Joined, the pair that adds the least, until few enough.
        while (len > out.len) {
            var best: [2]usize = .{ 0, 1 };
            var best_cost: i64 = std.math.maxInt(i64);
            for (all[0..len], 0..) |a, i| for (all[i + 1 .. len], i + 1..) |b, j| {
                const u = unite(a, b);
                const cost = areaOf(u) - areaOf(a) - areaOf(b);
                if (cost < best_cost) {
                    best_cost = cost;
                    best = .{ i, j };
                }
            };
            all[best[0]] = unite(all[best[0]], all[best[1]]);
            all[best[1]] = all[len - 1];
            len -= 1;
        }
        @memcpy(out[0..len], all[0..len]);
        return out[0..len];
    }

    /// `a` less `b`: up to four rectangles (above, below, left and right).
    fn minus(a: Viewport, b: Viewport) [4]?Viewport {
        const in = intersection(a, b) orelse return .{ a, null, null, null };
        const ax1 = a.x + @as(i32, @intCast(a.width));
        const ay1 = a.y + @as(i32, @intCast(a.height));
        const ix1 = in.x + @as(i32, @intCast(in.width));
        const iy1 = in.y + @as(i32, @intCast(in.height));
        return .{
            if (in.y > a.y) .{ .x = a.x, .y = a.y, .width = a.width, .height = @intCast(in.y - a.y) } else null,
            if (ay1 > iy1) .{ .x = a.x, .y = iy1, .width = a.width, .height = @intCast(ay1 - iy1) } else null,
            if (in.x > a.x) .{ .x = a.x, .y = in.y, .width = @intCast(in.x - a.x), .height = in.height } else null,
            if (ax1 > ix1) .{ .x = ix1, .y = in.y, .width = @intCast(ax1 - ix1), .height = in.height } else null,
        };
    }

    fn unite(a: Viewport, b: Viewport) Viewport {
        const x0 = @min(a.x, b.x);
        const y0 = @min(a.y, b.y);
        const x1 = @max(a.x + @as(i32, @intCast(a.width)), b.x + @as(i32, @intCast(b.width)));
        const y1 = @max(a.y + @as(i32, @intCast(a.height)), b.y + @as(i32, @intCast(b.height)));
        return .{ .x = x0, .y = y0, .width = @intCast(x1 - x0), .height = @intCast(y1 - y0) };
    }

    fn areaOf(v: Viewport) i64 {
        return @as(i64, v.width) * @as(i64, v.height);
    }

    fn intersection(a: Viewport, b: Viewport) ?Viewport {
        const x0 = @max(a.x, b.x);
        const y0 = @max(a.y, b.y);
        const x1 = @min(a.x + @as(i32, @intCast(a.width)), b.x + @as(i32, @intCast(b.width)));
        const y1 = @min(a.y + @as(i32, @intCast(a.height)), b.y + @as(i32, @intCast(b.height)));
        if (x0 >= x1 or y0 >= y1) return null;
        return .{ .x = x0, .y = y0, .width = @intCast(x1 - x0), .height = @intCast(y1 - y0) };
    }

    /// Draws `frame` whole into `popup`'s next buffer, and shows it; false if
    /// the popup has no buffer to draw into yet.
    pub fn presentPopup(p: *Presenter, popup: window_mod.Popup, frame: *const gfx.Frame) !bool {
        const r = p.renderer orelse return error.NoRenderer;
        var img = (try popup.beginSoftwareFrame()) orelse return false;
        img.clear(frame.clear);
        try r.prepare(frame.canvases);
        try r.render(frame.segments, &img, null);
        try popup.show();
        return true;
    }

    /// The renderer, if it may draw frames straight into the window's
    /// dmabufs, Metal layer or swap chain (it has not failed to).
    fn directRenderer(p: *const Presenter) ?gfx.Renderer {
        if (p.no_direct) return null;
        const r = p.renderer orelse return null;
        return if (r.hasDmabuf() or r.hasMetal() or r.hasD3D11()) r else null;
    }
};

test "a frame is drawn where its buffer's age says, and what changed is shown" {
    const testing = std.testing;
    const w = 16;
    const h = 8;
    // A window of one buffer, last drawn the frame before.
    const Win = struct {
        width: u32 = w,
        height: u32 = h,
        pixels: [w * h]u32 = @splat(0xff000000),
        shown: [4]Viewport = undefined,
        shown_len: usize = 0,

        pub fn size(win: *const @This()) [2]u32 {
            return .{ win.width, win.height };
        }
        pub fn beginSoftwareFrame(win: *@This()) !gfx.software.Image {
            return .{ .pixels = &win.pixels, .width = w, .height = h };
        }
        pub fn bufferAge(_: *const @This()) u32 {
            return 1;
        }
        pub fn showDamaged(win: *@This(), damage: ?[]const Viewport) !void {
            const d = damage.?;
            @memcpy(win.shown[0..d.len], d);
            win.shown_len = d.len;
        }
    };
    var win: Win = .{};
    var canvas = gfx.Canvas.init(testing.allocator);
    defer canvas.deinit();
    canvas.begin(w, h);
    canvas.fillRect(.{ .x = 0, .y = 0, .w = w, .h = h }, .rgb(0xff0000));
    var software: gfx.SoftwareRenderer = .{};
    var p: Presenter = .{ .renderer = software.renderer() };

    // All of it is red, but the buffer needs only its left half drawn.
    var f: gfx.Frame = .{ .canvases = &.{&canvas}, .segments = &.{.{ .canvas = &canvas }}, .clear = 0xff0000ff, .ages = 1 };
    f.repaints[0].add(.{ .width = w, .height = h });
    f.repaints[1].add(.{ .width = w / 2, .height = h });
    f.damage.add(.{ .width = w / 2, .height = h });
    try p.present(.from(&win), &f);
    try testing.expectEqual(@as(u32, 0xffff0000), win.pixels[0]);
    try testing.expectEqual(@as(u32, 0xffff0000), win.pixels[w / 2 - 1]);
    try testing.expectEqual(@as(u32, 0xff000000), win.pixels[w / 2]);
    try testing.expectEqual(@as(usize, 1), win.shown_len);
    try testing.expectEqual(@as(u32, w / 2), win.shown[0].width);
}

test "pixels moved in a window with rounded corners: its corners are drawn again, and what moved out of them" {
    var c: gfx.Frame.Copy = .{ .area = .{ .x = 0, .y = 5, .width = 20, .height = 15 }, .dx = 0, .dy = -3 };
    c.repaint.add(.{ .x = 0, .y = 17, .width = 20, .height = 3 });
    var out: [gfx.frame.Damage.max_rects + 8]Viewport = undefined;
    // Square corners: only what the frame says.
    try std.testing.expectEqual(@as(usize, 1), Presenter.withCorners(&out, &c, 0, 20, 20).len);
    // Corners 4 pixels deep: the bottom two are in the area, so they, and
    // where what was in them went, 3 pixels up.
    const vps = Presenter.withCorners(&out, &c, 4, 20, 20);
    try std.testing.expectEqual(@as(usize, 5), vps.len);
    try std.testing.expectEqual(Viewport{ .x = 0, .y = 16, .width = 4, .height = 4 }, vps[1]);
    try std.testing.expectEqual(Viewport{ .x = 0, .y = 13, .width = 4, .height = 4 }, vps[2]);
    try std.testing.expectEqual(Viewport{ .x = 16, .y = 16, .width = 4, .height = 4 }, vps[3]);
}
