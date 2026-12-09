//! Thai text shaped as HarfBuzz shapes it: its marks in canonical order,
//! sara am split in two (its nikhahit going back over the marks above
//! before it), then the font's substitutions, kerning and marks; a mark
//! starting the text on a dotted circle.

const std = @import("std");
const opentype = @import("opentype.zig");
const otl = @import("otl.zig");
const Font = opentype.Font;
const tag = opentype.tag;

pub const opentype_mod = opentype;
pub const otl_mod = otl;

/// Whether `c` is Thai.
pub fn isThai(c: u21) bool {
    return c >= 0x0e01 and c <= 0x0e5b;
}

/// Whether `c` is a Thai mark (written on the letter before it).
pub fn isMark(c: u21) bool {
    return c == 0x0e31 or (c >= 0x0e34 and c <= 0x0e3a) or (c >= 0x0e47 and c <= 0x0e4e);
}

/// Whether `c` is a mark written above the letter.
fn isAbove(c: u21) bool {
    return c == 0x0e31 or (c >= 0x0e34 and c <= 0x0e37) or c == 0x0e3b or (c >= 0x0e47 and c <= 0x0e4e);
}

/// Unicode's canonical combining class (the marks that have one).
fn combiningClass(c: u21) u8 {
    return switch (c) {
        0x0e38, 0x0e39 => 103,
        0x0e3a => 9,
        0x0e48...0x0e4b => 107,
        else => 0,
    };
}

const sara_am = 0x0e33;
const nikhahit = 0x0e4d;
const sara_aa = 0x0e32;

const substitutions = [_][]const u8{ "locl", "ccmp", "rlig", "calt", "clig", "liga", "rclt" };
const positioning = [_][]const u8{ "kern", "dist", "abvm", "blwm", "mark", "mkmk" };

/// The glyphs of the Thai text `cps` (each from the byte in `clusters`),
/// in `out` (positions in font units).
pub fn shape(font: *const Font, cps: []const u21, clusters: []const u32, out: *otl.Buffer) void {
    out.len = 0;
    const tags = [_]u32{ tag("thai"), tag("DFLT") };
    const gsub = otl.Table.gsub(font, &tags);
    const gpos = otl.Table.gposOf(font, &tags);

    var chars: [otl.max_glyphs]u21 = undefined;
    var from: [otl.max_glyphs]u32 = undefined;
    const n = order(cps, clusters, &chars, &from);
    // A mark starting the text shows on a dotted circle (as HarfBuzz
    // shows one at the start of text).
    if (cps.len > 0 and isMark(cps[0])) {
        const circle = font.glyphIndex(0x25cc);
        if (circle != opentype.missing_glyph) out.append(.{ .id = circle, .cluster = from[0] });
    }
    for (chars[0..n], from[0..n]) |c, cl| out.append(.{ .id = font.glyphIndex(c), .cluster = cl });
    gsub.classify(out);
    applyStage(&gsub, out, &substitutions);

    for (out.slice()) |*g| {
        g.x_advance = font.advance(g.id);
        g.x_offset = 0;
        g.y_offset = 0;
        g.attach = null;
    }
    gpos.classify(out);
    applyStage(&gpos, out, &positioning);
    // Marks take no room.
    for (out.slice()) |*g| if (g.class == 3) {
        g.x_advance = 0;
    };
    otl.resolveAttachments(out);
}

/// The characters to shape, from `cps` and `clusters` into `chars` and
/// `from` (how many): each sara am as nikhahit and sara aa, the nikhahit
/// before the marks above the letter; and marks of different classes in
/// their canonical order.
fn order(cps: []const u21, clusters: []const u32, chars: []u21, from: []u32) usize {
    var n: usize = 0;
    for (cps, clusters) |c, cl| {
        if (n + 2 > chars.len) break;
        if (c != sara_am) {
            chars[n] = c;
            from[n] = cl;
            n += 1;
            continue;
        }
        var start = n;
        while (start > 0 and isAbove(chars[start - 1])) start -= 1;
        std.mem.copyBackwards(u21, chars[start + 1 .. n + 1], chars[start..n]);
        std.mem.copyBackwards(u32, from[start + 1 .. n + 1], from[start..n]);
        chars[start] = nikhahit;
        from[start] = if (start < n) from[start + 1] else cl;
        chars[n + 1] = sara_aa;
        from[n + 1] = cl;
        n += 2;
    }
    var i: usize = 1;
    while (i < n) : (i += 1) {
        var j = i;
        while (j > 0 and combiningClass(chars[j]) != 0 and combiningClass(chars[j - 1]) > combiningClass(chars[j])) : (j -= 1) {
            std.mem.swap(u21, &chars[j], &chars[j - 1]);
            std.mem.swap(u32, &from[j], &from[j - 1]);
        }
    }
    return n;
}

/// Applies `features` together: their lookups in the font's order.
fn applyStage(table: *const otl.Table, buf: *otl.Buffer, features: []const []const u8) void {
    var all: [128]u16 = undefined;
    var n: usize = 0;
    for (features) |f| {
        var lookups: [64]u16 = undefined;
        for (table.featureLookups(tag(f[0..4]), &lookups)) |l| {
            if (std.mem.indexOfScalar(u16, all[0..n], l) != null or n == all.len) continue;
            all[n] = l;
            n += 1;
        }
    }
    std.mem.sort(u16, all[0..n], {}, std.sort.asc(u16));
    for (all[0..n]) |l| table.apply(buf, l, otl.all_features);
}

const testing = std.testing;

fn expectOrder(text: []const u8, want: []const u8) !void {
    var cps: [16]u21 = undefined;
    var clusters: [16]u32 = undefined;
    var n: usize = 0;
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    while (it.nextCodepoint()) |c| : (n += 1) {
        cps[n] = c;
        clusters[n] = @intCast(n);
    }
    var chars: [16]u21 = undefined;
    var from: [16]u32 = undefined;
    const got = order(cps[0..n], clusters[0..n], &chars, &from);
    var want_cps: [16]u21 = undefined;
    var m: usize = 0;
    it = std.unicode.Utf8View.initUnchecked(want).iterator();
    while (it.nextCodepoint()) |c| : (m += 1) want_cps[m] = c;
    try testing.expectEqualSlices(u21, want_cps[0..m], chars[0..got]);
}

test "sara am split, its nikhahit back over the marks above" {
    try expectOrder("น้ำ", "น\u{e4d}\u{e49}\u{e32}");
    try expectOrder("ทำ", "ท\u{e4d}\u{e32}");
}

test "marks in their canonical order" {
    try expectOrder("ก\u{e48}\u{e38}", "ก\u{e38}\u{e48}");
    try expectOrder("ก\u{e38}\u{e48}", "ก\u{e38}\u{e48}");
}
