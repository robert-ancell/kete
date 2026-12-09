//! OpenType Layout: a font's GSUB and GPOS lookups applied to a run of
//! glyphs, as a shaper asks (see indic.zig): a feature at a time, to the
//! glyphs each feature is on (their masks). Substitutions: single,
//! multiple, alternate, ligature, contextual and chained contextual (all
//! three formats), through extensions. Positioning: single and pair
//! adjustment, cursive (left to right), mark to base, ligature and mark,
//! and contextual. Glyph
//! classes (marks, ligatures) and mark filtering come from GDEF.

const std = @import("std");
const opentype = @import("opentype.zig");
const Font = opentype.Font;
const read = opentype.read;
const tag = opentype.tag;
const coverageIndex = opentype.coverageIndex;
const classOf = opentype.classOf;

const Error = opentype.Error;

/// The most glyphs a run holds (a syllable, or a few).
pub const max_glyphs = 64;

pub const Glyph = struct {
    id: u16,
    /// Where in the text it came from (a byte offset); kept by
    /// substitutions.
    cluster: u32,
    /// Which features apply to it (bits the shaper gives).
    mask: u32 = all_features,
    /// The shaper's own: its category, and its position in the syllable.
    cat: u8 = 0,
    pos: u8 = 0,
    /// Its GDEF class: 1 base, 2 ligature, 3 mark, 4 component (0: none).
    class: u8 = 0,
    /// Default ignorable (ZWJ, ZWNJ): skipped when matching.
    ignorable: bool = false,
    /// A substitution changed it (or made it).
    substituted: bool = false,
    /// Its position, in font units.
    x_advance: i32 = 0,
    x_offset: i32 = 0,
    y_offset: i32 = 0,
    /// For a mark attached by GPOS: the glyph it is on, and where.
    attach: ?struct { base: u8, dx: i32, dy: i32 } = null,
};

pub const all_features: u32 = 0xffff_ffff;

pub const Buffer = struct {
    glyphs: [max_glyphs]Glyph = undefined,
    len: usize = 0,

    pub fn slice(b: *Buffer) []Glyph {
        return b.glyphs[0..b.len];
    }

    pub fn append(b: *Buffer, g: Glyph) void {
        if (b.len == max_glyphs) return;
        b.glyphs[b.len] = g;
        b.len += 1;
    }

    fn insert(b: *Buffer, at: usize, g: Glyph) bool {
        if (b.len == max_glyphs) return false;
        std.mem.copyBackwards(Glyph, b.glyphs[at + 1 .. b.len + 1], b.glyphs[at..b.len]);
        b.glyphs[at] = g;
        b.len += 1;
        return true;
    }

    fn remove(b: *Buffer, at: usize) void {
        std.mem.copyForwards(Glyph, b.glyphs[at .. b.len - 1], b.glyphs[at + 1 .. b.len]);
        b.len -= 1;
    }

    /// Moves the glyph at `from` to `to` (the others shifting over).
    pub fn move(b: *Buffer, from: usize, to: usize) void {
        if (from == to) return;
        const g = b.glyphs[from];
        if (from < to) {
            std.mem.copyForwards(Glyph, b.glyphs[from..to], b.glyphs[from + 1 .. to + 1]);
        } else {
            std.mem.copyBackwards(Glyph, b.glyphs[to + 1 .. from + 1], b.glyphs[to..from]);
        }
        b.glyphs[to] = g;
    }
};

/// A layout table (GSUB or GPOS) of a font, with its GDEF.
pub const Table = struct {
    data: []const u8,
    gdef: []const u8,
    gpos: bool,
    /// The script's default language system, if the table has the script.
    langsys: ?usize = null,

    pub fn gsub(font: *const Font, scripts: []const u32) Table {
        var t: Table = .{ .data = font.gsub, .gdef = font.gdef, .gpos = false };
        t.langsys = t.findLangSys(scripts) catch null;
        return t;
    }

    pub fn gposOf(font: *const Font, scripts: []const u32) Table {
        var t: Table = .{ .data = font.gpos, .gdef = font.gdef, .gpos = true };
        t.langsys = t.findLangSys(scripts) catch null;
        return t;
    }

    /// The default language system of the first of `scripts` the table has
    /// (or of its default script, DFLT).
    fn findLangSys(t: *const Table, scripts: []const u32) Error!?usize {
        if (t.data.len < 10) return null;
        const list = try read(u16, t.data, 4);
        const count = try read(u16, t.data, list);
        for ([_][]const u32{ scripts, &.{tag("DFLT")} }) |wanted| for (wanted) |want| {
            for (0..count) |i| {
                const rec = list + 2 + i * 6;
                if (try read(u32, t.data, rec) != want) continue;
                const script = list + @as(usize, try read(u16, t.data, rec + 4));
                const default = try read(u16, t.data, script);
                if (default == 0) return null;
                return script + default;
            }
        };
        return null;
    }

    /// The lookups of feature `feature` (in the script), into `out`.
    pub fn featureLookups(t: *const Table, feature: u32, out: []u16) []u16 {
        return t.lookupsOf(feature, out) catch out[0..0];
    }

    fn lookupsOf(t: *const Table, feature: u32, out: []u16) Error![]u16 {
        const ls = t.langsys orelse return out[0..0];
        const features = try read(u16, t.data, 6);
        const n_index = try read(u16, t.data, ls + 4);
        var n: usize = 0;
        for (0..n_index) |k| {
            const fi = try read(u16, t.data, ls + 6 + k * 2);
            const rec = features + 2 + @as(usize, fi) * 6;
            if (try read(u32, t.data, rec) != feature) continue;
            const f = features + @as(usize, try read(u16, t.data, rec + 4));
            const lookups = try read(u16, t.data, f + 2);
            for (0..lookups) |j| {
                if (n == out.len) break;
                out[n] = try read(u16, t.data, f + 4 + j * 2);
                n += 1;
            }
        }
        return out[0..n];
    }

    pub fn hasFeature(t: *const Table, feature: u32) bool {
        var buf: [1]u16 = undefined;
        return t.featureLookups(feature, &buf).len > 0;
    }

    /// The GDEF class of `glyph` (1 base, 2 ligature, 3 mark, 4 component).
    pub fn glyphClass(t: *const Table, glyph: u16) u8 {
        if (t.gdef.len < 12) return 0;
        const offset = read(u16, t.gdef, 4) catch return 0;
        if (offset == 0) return 0;
        return @intCast(@min(classOf(t.gdef, offset, glyph) catch 0, 255));
    }

    fn markAttachClass(t: *const Table, glyph: u16) u16 {
        if (t.gdef.len < 12) return 0;
        const offset = read(u16, t.gdef, 10) catch return 0;
        if (offset == 0) return 0;
        return classOf(t.gdef, offset, glyph) catch 0;
    }

    fn inMarkSet(t: *const Table, set: u16, glyph: u16) bool {
        if (t.gdef.len < 14 or (read(u16, t.gdef, 2) catch 0) < 2) return false;
        const sets = read(u16, t.gdef, 12) catch return false;
        if (sets == 0) return false;
        const count = read(u16, t.gdef, sets + 2) catch return false;
        if (set >= count) return false;
        const cov = sets + @as(usize, read(u32, t.gdef, sets + 4 + @as(usize, set) * 4) catch return false);
        return (coverageIndex(t.gdef, cov, glyph) catch null) != null;
    }

    /// Sets each glyph's GDEF class (after substitutions change them).
    pub fn classify(t: *const Table, buf: *Buffer) void {
        for (buf.slice()) |*g| g.class = t.glyphClass(g.id);
    }

    /// Applies lookup `index` to the glyphs in `buf` whose mask has any of
    /// `mask`'s bits.
    pub fn apply(t: *const Table, buf: *Buffer, index: u16, mask: u32) void {
        const l = t.lookup(index) catch return;
        var i: usize = 0;
        while (i < buf.len) {
            if (buf.glyphs[i].mask & mask != 0 and !l.skips(t, buf.glyphs[i])) {
                if (t.applyAt(buf, l, i, 0) catch null) |next| {
                    i = next;
                    continue;
                }
            }
            i += 1;
        }
    }

    const Lookup = struct {
        type: u16,
        flag: u16,
        offset: usize,
        subtables: u16,
        mark_set: u16,

        fn skips(l: Lookup, t: *const Table, g: Glyph) bool {
            if (g.ignorable) return true;
            switch (g.class) {
                1 => return l.flag & 0x2 != 0,
                2 => return l.flag & 0x4 != 0,
                3 => {
                    if (l.flag & 0x8 != 0) return true;
                    if (l.flag & 0x10 != 0) return !t.inMarkSet(l.mark_set, g.id);
                    const attach = l.flag >> 8;
                    return attach != 0 and t.markAttachClass(g.id) != attach;
                },
                else => return false,
            }
        }

        fn subtable(l: Lookup, t: *const Table, k: usize) Error!struct { type: u16, at: usize } {
            const at = l.offset + @as(usize, try read(u16, t.data, l.offset + 6 + k * 2));
            const ext: u16 = if (t.gpos) 9 else 7;
            if (l.type == ext) {
                return .{ .type = try read(u16, t.data, at + 2), .at = at + @as(usize, try read(u32, t.data, at + 4)) };
            }
            return .{ .type = l.type, .at = at };
        }
    };

    fn lookup(t: *const Table, index: u16) Error!Lookup {
        const list = try read(u16, t.data, 8);
        if (index >= try read(u16, t.data, list)) return error.Malformed;
        const at = list + @as(usize, try read(u16, t.data, list + 2 + @as(usize, index) * 2));
        const flag = try read(u16, t.data, at + 2);
        const n = try read(u16, t.data, at + 4);
        return .{
            .type = try read(u16, t.data, at),
            .flag = flag,
            .offset = at,
            .subtables = n,
            .mark_set = if (flag & 0x10 != 0) try read(u16, t.data, at + 6 + @as(usize, n) * 2) else 0,
        };
    }

    /// Applies the lookup's first subtable that applies at glyph `i`;
    /// where to go on from, or null if none did.
    fn applyAt(t: *const Table, buf: *Buffer, l: Lookup, i: usize, depth: u8) Error!?usize {
        if (depth > 6) return null;
        for (0..l.subtables) |k| {
            const st = try l.subtable(t, k);
            const next = if (t.gpos) try t.position(buf, l, st.type, st.at, i, depth) else try t.substitute(buf, l, st.type, st.at, i, depth);
            if (next) |n| return n;
        }
        return null;
    }

    // --- Matching -------------------------------------------------------------

    /// The next glyph after `i` the lookup does not skip.
    fn nextOf(t: *const Table, buf: *Buffer, l: Lookup, i: usize) ?usize {
        var j = i + 1;
        while (j < buf.len) : (j += 1) if (!l.skips(t, buf.glyphs[j])) return j;
        return null;
    }

    fn prevOf(t: *const Table, buf: *Buffer, l: Lookup, i: usize) ?usize {
        var j = i;
        while (j > 0) {
            j -= 1;
            if (!l.skips(t, buf.glyphs[j])) return j;
        }
        return null;
    }

    /// A sequence to match: of glyphs, classes or coverages.
    const Seq = struct {
        kind: enum { glyphs, classes, coverages },
        at: usize,
        count: usize,
        /// For classes: the class definition; for coverages: the base
        /// their offsets are from.
        base: usize = 0,

        fn matches(s: Seq, t: *const Table, k: usize, glyph: u16) Error!bool {
            return switch (s.kind) {
                .glyphs => try read(u16, t.data, s.at + k * 2) == glyph,
                .classes => try read(u16, t.data, s.at + k * 2) == try classOf(t.data, s.base, glyph),
                .coverages => (try coverageIndex(t.data, s.base + @as(usize, try read(u16, t.data, s.at + k * 2)), glyph)) != null,
            };
        }
    };

    /// Matches `input` (its first glyph already matched, at `i`), the
    /// `backtrack` before it and the `lookahead` after; the input glyphs'
    /// places, into `places`.
    fn matchContext(t: *const Table, buf: *Buffer, l: Lookup, i: usize, backtrack: Seq, input: Seq, lookahead: Seq, places: *[max_glyphs]usize) Error!bool {
        places[0] = i;
        var at = i;
        for (1..input.count + 1) |k| {
            at = t.nextOf(buf, l, at) orelse return false;
            if (!try input.matches(t, k - 1, buf.glyphs[at].id)) return false;
            places[k] = at;
        }
        var b = i;
        for (0..backtrack.count) |k| {
            b = t.prevOf(buf, l, b) orelse return false;
            if (!try backtrack.matches(t, k, buf.glyphs[b].id)) return false;
        }
        for (0..lookahead.count) |k| {
            at = t.nextOf(buf, l, at) orelse return false;
            if (!try lookahead.matches(t, k, buf.glyphs[at].id)) return false;
        }
        return true;
    }

    /// Applies a context's nested lookups to the matched glyphs; where to
    /// go on from.
    fn applyNested(t: *const Table, buf: *Buffer, records: usize, count: usize, places: *[max_glyphs]usize, n_places: usize, depth: u8) Error!usize {
        var last = places[n_places - 1];
        for (0..count) |r| {
            const seq = try read(u16, t.data, records + r * 4);
            const index = try read(u16, t.data, records + r * 4 + 2);
            if (seq >= n_places) continue;
            const nested = try t.lookup(index);
            const before = buf.len;
            const at = places[seq];
            if (at >= buf.len) continue;
            _ = try t.applyAt(buf, nested, at, depth + 1);
            // Glyphs made or taken: the places after it move.
            const grew: isize = @as(isize, @intCast(buf.len)) - @as(isize, @intCast(before));
            if (grew != 0) {
                for (places[0..n_places]) |*p| {
                    if (p.* > at) p.* = @intCast(@max(@as(isize, @intCast(at)), @as(isize, @intCast(p.*)) + grew));
                }
                last = @intCast(@max(@as(isize, @intCast(at)), @as(isize, @intCast(last)) + grew));
            }
        }
        return @min(last + 1, buf.len);
    }

    /// Contextual (5 in GSUB, 7 in GPOS) and chained contextual (6, 8)
    /// lookups, all three formats.
    fn context(t: *const Table, buf: *Buffer, l: Lookup, st: usize, chained: bool, i: usize, depth: u8) Error!?usize {
        const glyph = buf.glyphs[i].id;
        const format = try read(u16, t.data, st);
        var places: [max_glyphs]usize = undefined;
        switch (format) {
            1, 2 => {
                const cov = st + @as(usize, try read(u16, t.data, st + 2));
                const ci = try coverageIndex(t.data, cov, glyph) orelse return null;
                // Format 2's class definitions (backtrack, input, lookahead).
                var defs: [3]usize = .{ 0, 0, 0 };
                var sets_at = st + 4;
                if (format == 2) {
                    if (chained) {
                        for (0..3) |k| defs[k] = st + @as(usize, try read(u16, t.data, st + 4 + k * 2));
                        sets_at = st + 10;
                    } else {
                        defs[1] = st + @as(usize, try read(u16, t.data, st + 4));
                        sets_at = st + 6;
                    }
                }
                const set_index: usize = if (format == 1) ci else try classOf(t.data, defs[1], glyph);
                const n_sets = try read(u16, t.data, sets_at);
                if (set_index >= n_sets) return null;
                const set_off = try read(u16, t.data, sets_at + 2 + set_index * 2);
                if (set_off == 0) return null;
                const set = st + @as(usize, set_off);
                const n_rules = try read(u16, t.data, set);
                const kind: @FieldType(Seq, "kind") = if (format == 1) .glyphs else .classes;
                for (0..n_rules) |r| {
                    var at = set + @as(usize, try read(u16, t.data, set + 2 + r * 2));
                    var backtrack: Seq = .{ .kind = kind, .at = 0, .count = 0, .base = defs[0] };
                    if (chained) {
                        backtrack.count = try read(u16, t.data, at);
                        backtrack.at = at + 2;
                        at += 2 + backtrack.count * 2;
                    }
                    const input_count = try read(u16, t.data, at);
                    if (input_count == 0) continue;
                    var input: Seq = .{ .kind = kind, .at = at + 2, .count = input_count - 1, .base = defs[1] };
                    var records_count: usize = 0;
                    var lookahead: Seq = .{ .kind = kind, .at = 0, .count = 0, .base = defs[2] };
                    if (chained) {
                        at += 2 + input.count * 2;
                        lookahead.count = try read(u16, t.data, at);
                        lookahead.at = at + 2;
                        at += 2 + lookahead.count * 2;
                        records_count = try read(u16, t.data, at);
                        at += 2;
                    } else {
                        records_count = try read(u16, t.data, at + 2);
                        input.at = at + 4;
                        at += 4 + input.count * 2;
                    }
                    if (!try t.matchContext(buf, l, i, backtrack, input, lookahead, &places)) continue;
                    return try t.applyNested(buf, at, records_count, &places, input.count + 1, depth);
                }
                return null;
            },
            3 => {
                var at = st + 2;
                var backtrack: Seq = .{ .kind = .coverages, .at = 0, .count = 0, .base = st };
                if (chained) {
                    backtrack.count = try read(u16, t.data, at);
                    backtrack.at = at + 2;
                    at += 2 + backtrack.count * 2;
                }
                const input_count = try read(u16, t.data, at);
                if (input_count == 0) return null;
                var records_count: usize = 0;
                var first: usize = 0;
                if (chained) {
                    first = at + 2;
                    at += 2 + @as(usize, input_count) * 2;
                } else {
                    records_count = try read(u16, t.data, at + 2);
                    first = at + 4;
                    at += 4 + @as(usize, input_count) * 2;
                }
                if (try coverageIndex(t.data, st + @as(usize, try read(u16, t.data, first)), glyph) == null) return null;
                const input: Seq = .{ .kind = .coverages, .at = first + 2, .count = input_count - 1, .base = st };
                var lookahead: Seq = .{ .kind = .coverages, .at = 0, .count = 0, .base = st };
                if (chained) {
                    lookahead.count = try read(u16, t.data, at);
                    lookahead.at = at + 2;
                    at += 2 + lookahead.count * 2;
                    records_count = try read(u16, t.data, at);
                    at += 2;
                }
                if (!try t.matchContext(buf, l, i, backtrack, input, lookahead, &places)) return null;
                return try t.applyNested(buf, at, records_count, &places, input_count, depth);
            },
            else => return null,
        }
    }

    // --- GSUB ---------------------------------------------------------------

    fn substitute(t: *const Table, buf: *Buffer, l: Lookup, kind: u16, st: usize, i: usize, depth: u8) Error!?usize {
        const g = &buf.glyphs[i];
        switch (kind) {
            1 => {
                const format = try read(u16, t.data, st);
                const cov = st + @as(usize, try read(u16, t.data, st + 2));
                const ci = try coverageIndex(t.data, cov, g.id) orelse return null;
                g.id = if (format == 1)
                    g.id +% try read(u16, t.data, st + 4)
                else
                    try read(u16, t.data, st + 6 + ci * 2);
                t.substituted(g);
                return i + 1;
            },
            2, 3 => {
                const cov = st + @as(usize, try read(u16, t.data, st + 2));
                const ci = try coverageIndex(t.data, cov, g.id) orelse return null;
                const seq = st + @as(usize, try read(u16, t.data, st + 6 + ci * 2));
                const n = try read(u16, t.data, seq);
                if (n == 0) {
                    if (kind == 3) return null;
                    buf.remove(i);
                    return i;
                }
                if (kind == 3) {
                    // An alternate: the first.
                    g.id = try read(u16, t.data, seq + 2);
                    t.substituted(g);
                    return i + 1;
                }
                const template = g.*;
                g.id = try read(u16, t.data, seq + 2);
                t.substituted(g);
                for (1..n) |k| {
                    var more = template;
                    more.id = try read(u16, t.data, seq + 2 + k * 2);
                    t.substituted(&more);
                    if (!buf.insert(i + k, more)) break;
                }
                return i + n;
            },
            4 => {
                const cov = st + @as(usize, try read(u16, t.data, st + 2));
                const ci = try coverageIndex(t.data, cov, g.id) orelse return null;
                const set = st + @as(usize, try read(u16, t.data, st + 6 + ci * 2));
                const n_ligs = try read(u16, t.data, set);
                next_lig: for (0..n_ligs) |k| {
                    const lig = set + @as(usize, try read(u16, t.data, set + 2 + k * 2));
                    const comps = try read(u16, t.data, lig + 2);
                    var places: [max_glyphs]usize = undefined;
                    var at = i;
                    for (1..comps) |c| {
                        at = t.nextOf(buf, l, at) orelse continue :next_lig;
                        if (buf.glyphs[at].id != try read(u16, t.data, lig + 4 + (c - 1) * 2)) continue :next_lig;
                        places[c] = at;
                    }
                    g.id = try read(u16, t.data, lig);
                    t.substituted(g);
                    // The components go (back to front), the ligature
                    // taking the earliest cluster.
                    var c = comps;
                    while (c > 1) {
                        c -= 1;
                        g.cluster = @min(g.cluster, buf.glyphs[places[c]].cluster);
                        buf.remove(places[c]);
                    }
                    return i + 1;
                }
                return null;
            },
            5 => return t.context(buf, l, st, false, i, depth),
            6 => return t.context(buf, l, st, true, i, depth),
            else => return null,
        }
    }

    fn substituted(t: *const Table, g: *Glyph) void {
        g.substituted = true;
        g.class = t.glyphClass(g.id);
    }

    // --- GPOS ---------------------------------------------------------------

    const Value = struct { x: i32 = 0, y: i32 = 0, advance: i32 = 0 };

    fn value(t: *const Table, at: usize, format: u16) Error!Value {
        var v: Value = .{};
        var p = at;
        if (format & 1 != 0) {
            v.x = try read(i16, t.data, p);
            p += 2;
        }
        if (format & 2 != 0) {
            v.y = try read(i16, t.data, p);
            p += 2;
        }
        if (format & 4 != 0) v.advance = try read(i16, t.data, p);
        return v;
    }

    fn adjust(g: *Glyph, v: Value) void {
        g.x_offset += v.x;
        g.y_offset += v.y;
        g.x_advance += v.advance;
    }

    fn anchor(t: *const Table, at: usize) Error![2]i32 {
        return .{ try read(i16, t.data, at + 2), try read(i16, t.data, at + 4) };
    }

    fn position(t: *const Table, buf: *Buffer, l: Lookup, kind: u16, st: usize, i: usize, depth: u8) Error!?usize {
        const g = &buf.glyphs[i];
        switch (kind) {
            1 => {
                const format = try read(u16, t.data, st);
                const cov = st + @as(usize, try read(u16, t.data, st + 2));
                const ci = try coverageIndex(t.data, cov, g.id) orelse return null;
                const vf = try read(u16, t.data, st + 4);
                const at = if (format == 1) st + 6 else st + 8 + ci * @popCount(vf) * 2;
                adjust(g, try t.value(at, vf));
                return i + 1;
            },
            2 => {
                const j = t.nextOf(buf, l, i) orelse return null;
                const second = &buf.glyphs[j];
                const format = try read(u16, t.data, st);
                const cov = st + @as(usize, try read(u16, t.data, st + 2));
                const ci = try coverageIndex(t.data, cov, g.id) orelse return null;
                const vf1 = try read(u16, t.data, st + 4);
                const vf2 = try read(u16, t.data, st + 6);
                const size1: usize = @as(usize, @popCount(vf1)) * 2;
                const size2: usize = @as(usize, @popCount(vf2)) * 2;
                if (format == 1) {
                    const set = st + @as(usize, try read(u16, t.data, st + 10 + ci * 2));
                    const n = try read(u16, t.data, set);
                    for (0..n) |k| {
                        const rec = set + 2 + k * (2 + size1 + size2);
                        if (try read(u16, t.data, rec) != second.id) continue;
                        adjust(g, try t.value(rec + 2, vf1));
                        adjust(second, try t.value(rec + 2 + size1, vf2));
                        return if (vf2 != 0) j + 1 else j;
                    }
                    return null;
                }
                const c1 = try classOf(t.data, st + @as(usize, try read(u16, t.data, st + 8)), g.id);
                const c2 = try classOf(t.data, st + @as(usize, try read(u16, t.data, st + 10)), second.id);
                const n1 = try read(u16, t.data, st + 12);
                const n2 = try read(u16, t.data, st + 14);
                if (c1 >= n1 or c2 >= n2) return null;
                const rec = st + 16 + (@as(usize, c1) * n2 + c2) * (size1 + size2);
                adjust(g, try t.value(rec, vf1));
                adjust(second, try t.value(rec + size1, vf2));
                return if (vf2 != 0) j + 1 else j;
            },
            3 => {
                // Cursive: its entry joined to the exit of the glyph before
                // it (left to right, as HarfBuzz: the one before ends
                // there, and this one moves across to it).
                const cov = st + @as(usize, try read(u16, t.data, st + 2));
                const n = try read(u16, t.data, st + 4);
                const ci = try coverageIndex(t.data, cov, g.id) orelse return null;
                if (ci >= n) return null;
                const entry_off = try read(u16, t.data, st + 6 + ci * 4);
                if (entry_off == 0) return null;
                const p = t.prevOf(buf, l, i) orelse return null;
                const prev = &buf.glyphs[p];
                const pi = try coverageIndex(t.data, cov, prev.id) orelse return null;
                if (pi >= n) return null;
                const exit_off = try read(u16, t.data, st + 6 + pi * 4 + 2);
                if (exit_off == 0) return null;
                const entry = try t.anchor(st + entry_off);
                const exit = try t.anchor(st + exit_off);
                prev.x_advance = exit[0] + prev.x_offset;
                const d = entry[0] + g.x_offset;
                g.x_advance -= d;
                g.x_offset -= d;
                g.y_offset = prev.y_offset + exit[1] - entry[1];
                return i + 1;
            },
            4, 5, 6 => {
                // A mark on the glyph before it: a base (4), a ligature
                // (5, on its last component) or a mark (6).
                const mark_cov = st + @as(usize, try read(u16, t.data, st + 2));
                const base_cov = st + @as(usize, try read(u16, t.data, st + 4));
                const mi = try coverageIndex(t.data, mark_cov, g.id) orelse return null;
                var b = i;
                while (true) {
                    if (b == 0) return null;
                    b -= 1;
                    const c = buf.glyphs[b].class;
                    if (buf.glyphs[b].ignorable) continue;
                    if (kind == 6) {
                        if (c == 3 and !l.skips(t, buf.glyphs[b])) break;
                        return null;
                    }
                    if (c != 3) break;
                }
                const base = &buf.glyphs[b];
                const bi = try coverageIndex(t.data, base_cov, base.id) orelse return null;
                const n_classes = try read(u16, t.data, st + 6);
                const marks = st + @as(usize, try read(u16, t.data, st + 8));
                const bases = st + @as(usize, try read(u16, t.data, st + 10));
                const mark_class = try read(u16, t.data, marks + 2 + mi * 4);
                if (mark_class >= n_classes) return null;
                const mark_anchor = try t.anchor(marks + @as(usize, try read(u16, t.data, marks + 4 + mi * 4)));
                var base_anchor_at: usize = 0;
                if (kind == 5) {
                    const lig = bases + @as(usize, try read(u16, t.data, bases + 2 + bi * 2));
                    const comps = try read(u16, t.data, lig);
                    if (comps == 0) return null;
                    const rec = lig + 2 + (@as(usize, comps) - 1) * n_classes * 2 + @as(usize, mark_class) * 2;
                    const off = try read(u16, t.data, rec);
                    if (off == 0) return null;
                    base_anchor_at = lig + off;
                } else {
                    const rec = bases + 2 + (bi * n_classes + mark_class) * 2;
                    const off = try read(u16, t.data, rec);
                    if (off == 0) return null;
                    base_anchor_at = bases + off;
                }
                const base_anchor = try t.anchor(base_anchor_at);
                // Attached, its offsets start again (adjustments after add).
                g.attach = .{ .base = @intCast(b), .dx = base_anchor[0] - mark_anchor[0], .dy = base_anchor[1] - mark_anchor[1] };
                g.x_offset = 0;
                g.y_offset = 0;
                return i + 1;
            },
            7 => return t.context(buf, l, st, false, i, depth),
            8 => return t.context(buf, l, st, true, i, depth),
            else => return null,
        }
    }
};

/// Places the marks GPOS attached: each on its base (with the base's own
/// offsets, and its own made after it was attached), back from the pen
/// position after the glyphs between.
pub fn resolveAttachments(buf: *Buffer) void {
    for (buf.slice(), 0..) |*g, i| {
        const a = g.attach orelse continue;
        const base = buf.glyphs[a.base];
        var between: i32 = 0;
        for (buf.glyphs[a.base..i]) |b| between += b.x_advance;
        g.x_offset += base.x_offset + a.dx - between;
        g.y_offset += base.y_offset + a.dy;
    }
}
