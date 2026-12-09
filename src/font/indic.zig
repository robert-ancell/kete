//! Shaping Indic scripts (Devanagari, Bengali, Gurmukhi, Gujarati, Odia,
//! Tamil, Telugu, Kannada and Malayalam) a syllable at a time, as OpenType's Indic shaping model has it (and as
//! HarfBuzz does): the syllable's characters, two-part vowel signs split;
//! its base consonant found; reph (a ra before the base, written above
//! it) and pre-base vowel signs (ि, written before the consonant they
//! follow) moved; the font's basic features applied, each to its glyphs
//! (half forms before the base, below and post-base forms after it); reph
//! and vowel signs (and Malayalam's pre-base ra) moved to where they
//! show; then its presentation
//! features and its positioning (marks on their bases).

const std = @import("std");
const opentype = @import("opentype.zig");
const otl = @import("otl.zig");
const Font = opentype.Font;
const tag = opentype.tag;

/// (For tools that check the shaping: the modules it is made of.)
pub const opentype_mod = opentype;
pub const otl_mod = otl;

pub const Script = enum {
    devanagari,
    bengali,
    gurmukhi,
    gujarati,
    oriya,
    tamil,
    telugu,
    kannada,
    malayalam,

    /// The first character of its Unicode block.
    fn block(s: Script) u21 {
        return switch (s) {
            .devanagari => 0x900,
            .bengali => 0x980,
            .gurmukhi => 0xa00,
            .gujarati => 0xa80,
            .oriya => 0xb00,
            .tamil => 0xb80,
            .telugu => 0xc00,
            .kannada => 0xc80,
            .malayalam => 0xd00,
        };
    }

    /// Its OpenType script tags, the newer (Indic 2) first.
    fn tags(s: Script) [2]u32 {
        return switch (s) {
            .devanagari => .{ tag("dev2"), tag("deva") },
            .bengali => .{ tag("bng2"), tag("beng") },
            .gurmukhi => .{ tag("gur2"), tag("guru") },
            .gujarati => .{ tag("gjr2"), tag("gujr") },
            .oriya => .{ tag("ory2"), tag("orya") },
            .tamil => .{ tag("tml2"), tag("taml") },
            .telugu => .{ tag("tel2"), tag("telu") },
            .kannada => .{ tag("knd2"), tag("knda") },
            .malayalam => .{ tag("mlm2"), tag("mlym") },
        };
    }

    /// How a ra before the base becomes reph: by itself (implicit), only
    /// with a ZWJ after its virama (explicit), or never (Malayalam writes
    /// its dot reph as a character of its own).
    fn rephMode(s: Script) enum { implicit, explicit, none } {
        return switch (s) {
            .devanagari, .bengali, .gurmukhi, .gujarati, .oriya, .kannada => .implicit,
            .telugu => .explicit,
            .tamil, .malayalam => .none,
        };
    }
};

/// The script of `c`, if it is one shaped here.
pub fn scriptOf(c: u21) ?Script {
    return switch (c) {
        0x900...0x97f => .devanagari,
        0x980...0x9ff => .bengali,
        0xa00...0xa7f => .gurmukhi,
        0xa80...0xaff => .gujarati,
        0xb00...0xb7f => .oriya,
        0xb80...0xbff => .tamil,
        0xc00...0xc7f => .telugu,
        0xc80...0xcff => .kannada,
        0xd00...0xd7f => .malayalam,
        else => null,
    };
}

/// Whether `c` stays with the script's text either side of it (joiners,
/// the dotted circle).
pub fn joinsScript(c: u21) bool {
    return c == 0x200c or c == 0x200d or c == 0x25cc;
}

const Cat = enum(u8) { other, consonant, ra, vowel, matra, nukta, halant, zwj, zwnj, modifier, placeholder };

/// Where a vowel sign shows, round its consonant.
const Side = enum(u8) { none, left, right, above, below };

fn category(s: Script, c: u21) Cat {
    if (c == 0x200d) return .zwj;
    if (c == 0x200c) return .zwnj;
    if (c == 0x25cc or c == 0xa0) return .placeholder;
    if (scriptOf(c) != s) return .other;
    const u = c - s.block();
    if (u == 0x30) return .ra;
    // Odia's candrabindu goes with the vowel signs, after the base (as
    // HarfBuzz has it).
    if (s == .oriya and u == 0x01) return .matra;
    // Tamil's aytham is a letter by itself.
    if (s == .tamil and u == 0x03) return .other;
    if (s == .bengali and u == 0x70) return .ra; // Assamese ra
    if (s == .malayalam) switch (u) {
        // The dot reph, chillus (consonants without their vowel),
        // fractions and signs: each by itself
        0x4e, 0x4f, 0x54...0x56, 0x58...0x5f => return .other,
        else => {},
    };
    return switch (u) {
        0x00...0x04 => if (s == .devanagari and u == 0x00) .modifier else if (u >= 0x01 or s == .telugu) .modifier else .other,
        0x05...0x14 => .vowel,
        0x15...0x39 => .consonant,
        0x3a, 0x3b, 0x3e...0x4c, 0x4e, 0x4f, 0x55...0x57, 0x62, 0x63 => if (s == .bengali and u == 0x4e) .consonant else .matra,
        0x3c => .nukta,
        0x4d => .halant,
        0x51...0x54 => .modifier,
        0x58...0x5f => .consonant,
        0x60, 0x61 => .vowel,
        // Gurmukhi's tippi and addak (a nasal, and the next consonant
        // doubled)
        0x70 => if (s == .gurmukhi) .modifier else .other,
        // Bengali's and Odia's wa
        0x71 => if (s == .bengali or s == .oriya) .consonant else if (s == .gurmukhi) .modifier else .other,
        // Gurmukhi's vowel bearers, iri and ura
        0x72, 0x73 => if (s == .devanagari or s == .gurmukhi) .vowel else .other,
        0x74...0x77 => if (s == .devanagari) .vowel else .other,
        // Gujarati's zha, and its signs after it
        0x79 => if (s == .gujarati) .consonant else if (s == .devanagari) .consonant else .other,
        0x7a...0x7f => if (s == .devanagari) .consonant else if (s == .gujarati) .modifier else .other,
        0x78 => if (s == .devanagari) .consonant else .other,
        else => .other,
    };
}

fn side(s: Script, c: u21) Side {
    if (scriptOf(c) != s) return .none;
    const u = c - s.block();
    return switch (s) {
        .devanagari => switch (u) {
            0x3f, 0x4e => .left,
            0x3a, 0x45...0x48, 0x55 => .above,
            0x41...0x44, 0x56, 0x57, 0x62, 0x63 => .below,
            else => .right,
        },
        .bengali => switch (u) {
            0x3f, 0x47, 0x48 => .left,
            0x41...0x44, 0x62, 0x63 => .below,
            else => .right,
        },
        .gurmukhi => switch (u) {
            0x3f => .left,
            0x41, 0x42 => .below,
            0x47, 0x48, 0x4b, 0x4c => .above,
            else => .right,
        },
        .gujarati => switch (u) {
            0x3f => .left,
            0x41...0x44, 0x62, 0x63 => .below,
            0x45, 0x47, 0x48 => .above,
            else => .right,
        },
        .tamil => switch (u) {
            0x46...0x48 => .left,
            0x40 => .above,
            else => .right,
        },
        .oriya => switch (u) {
            0x47 => .left,
            0x01, 0x3f, 0x55, 0x56 => .above,
            0x41...0x44, 0x62, 0x63 => .below,
            else => .right,
        },
        .telugu => switch (u) {
            0x41...0x44 => .right,
            0x56, 0x62, 0x63 => .below,
            else => .above,
        },
        .kannada => switch (u) {
            0x3f, 0x46, 0x4c => .above,
            0x62, 0x63 => .below,
            else => .right,
        },
        .malayalam => switch (u) {
            0x46...0x48 => .left,
            0x43, 0x44, 0x62, 0x63 => .below,
            else => .right,
        },
    };
}

/// A vowel sign made of parts, its parts (written round the consonant, as
/// Unicode decomposes it).
fn split(c: u21) ?[]const u21 {
    return switch (c) {
        0x9cb => &.{ 0x9c7, 0x9be },
        0x9cc => &.{ 0x9c7, 0x9d7 },
        0xb48 => &.{ 0xb47, 0xb56 },
        0xb4b => &.{ 0xb47, 0xb3e },
        0xb4c => &.{ 0xb47, 0xb57 },
        0xbca => &.{ 0xbc6, 0xbbe },
        0xbcb => &.{ 0xbc7, 0xbbe },
        0xbcc => &.{ 0xbc6, 0xbd7 },
        0xc48 => &.{ 0xc46, 0xc56 },
        0xcc0 => &.{ 0xcbf, 0xcd5 },
        0xcc7 => &.{ 0xcc6, 0xcd5 },
        0xcc8 => &.{ 0xcc6, 0xcd6 },
        0xcca => &.{ 0xcc6, 0xcc2 },
        0xccb => &.{ 0xcc6, 0xcc2, 0xcd5 },
        0xd4a => &.{ 0xd46, 0xd3e },
        0xd4b => &.{ 0xd47, 0xd3e },
        0xd4c => &.{ 0xd46, 0xd57 },
        else => null,
    };
}

/// The end (in `cps`, from `start`) of the syllable starting there.
pub fn syllableEnd(s: Script, cps: []const u21, start: usize) usize {
    const n = cps.len;
    var i = start;
    const cat = struct {
        fn at(sc: Script, cs: []const u21, k: usize) Cat {
            return if (k < cs.len) category(sc, cs[k]) else .other;
        }
    }.at;
    switch (cat(s, cps, i)) {
        .consonant, .ra, .placeholder, .vowel => {
            i += 1;
            if (cat(s, cps, i) == .nukta) i += 1;
            // Consonants joined by viramas (a vowel too takes them).
            while (cat(s, cps, i) == .halant or (cat(s, cps, i) == .zwj and cat(s, cps, i + 1) == .halant)) {
                var j = i;
                if (cat(s, cps, j) == .zwj) j += 1;
                j += 1; // the virama
                // A non-joiner after it ends the syllable (half forms stay).
                if (cat(s, cps, j) == .zwnj) {
                    i = j + 1;
                    break;
                }
                if (cat(s, cps, j) == .zwj) j += 1;
                const next = cat(s, cps, j);
                if (next == .consonant or next == .ra) {
                    i = j + 1;
                    if (cat(s, cps, i) == .nukta) i += 1;
                    continue;
                }
                // A virama ending the syllable.
                i = j;
                break;
            }
            // Vowel signs, each with its nukta or virama.
            while (cat(s, cps, i) == .matra or ((cat(s, cps, i) == .zwj or cat(s, cps, i) == .zwnj) and cat(s, cps, i + 1) == .matra)) {
                i += if (cat(s, cps, i) == .matra) 1 else 2;
                if (cat(s, cps, i) == .nukta) i += 1;
                if (cat(s, cps, i) == .halant) i += 1;
            }
            while (cat(s, cps, i) == .modifier) i += 1;
            return i;
        },
        .matra, .modifier, .halant, .nukta => {
            // A sign without its consonant: alone (on a dotted circle).
            i += 1;
            while (i < n and (cat(s, cps, i) == .matra or cat(s, cps, i) == .modifier or cat(s, cps, i) == .nukta)) i += 1;
            return i;
        },
        else => return i + 1,
    }
}

/// Positions in a syllable, the order glyphs are sorted to before the
/// basic features (as HarfBuzz's).
const Pos = struct {
    const ra_to_become_reph = 1;
    const pre_m = 2;
    const pre_c = 3;
    const base_c = 4;
    const after_main = 5;
    const above_c = 6;
    const before_sub = 7;
    const below_c = 8;
    const after_sub = 9;
    const before_post = 10;
    const post_c = 11;
    const after_post = 12;
    const smvd = 14;
};

/// Where a vowel sign on `sd` of the base goes in `s`'s syllables.
fn matraPos(s: Script, c: u21, sd: Side) u8 {
    if (sd == .none) return 0;
    if (sd == .left) return Pos.pre_m;
    return switch (s) {
        .devanagari => Pos.after_sub,
        .bengali => if (sd == .right) Pos.after_post else Pos.after_sub,
        .gurmukhi => Pos.after_post,
        .gujarati => if (sd == .above) Pos.after_sub else Pos.after_post,
        .oriya => switch (sd) {
            .above => Pos.after_main,
            .below => Pos.after_sub,
            else => Pos.after_post,
        },
        .tamil => if (sd == .above) Pos.after_sub else Pos.after_post,
        .telugu => if (sd == .right and c - s.block() > 0x42) Pos.after_sub else Pos.before_sub,
        .kannada => if (sd == .right and c - s.block() >= 0x43 and c - s.block() <= 0x56) Pos.after_sub else Pos.before_sub,
        .malayalam => Pos.after_post,
    };
}

/// Where reph goes: after what is at this position or before.
fn rephPos(s: Script) u8 {
    return switch (s) {
        .devanagari => Pos.before_post,
        .bengali => Pos.after_sub,
        .gurmukhi => Pos.before_sub,
        .gujarati => Pos.before_post,
        .oriya, .malayalam => Pos.after_main,
        .tamil, .telugu, .kannada => Pos.after_post,
    };
}

/// Features' bits in the glyphs' masks.
const F = struct {
    const rphf: u32 = 1 << 0;
    const half: u32 = 1 << 1;
    const blwf: u32 = 1 << 2;
    const abvf: u32 = 1 << 3;
    const pstf: u32 = 1 << 4;
    const pref: u32 = 1 << 5;
    const global: u32 = 1 << 6;
    const init: u32 = 1 << 7;
};

/// The basic features, in order, and the glyphs each is on.
const basic = [_]struct { []const u8, u32 }{
    .{ "locl", F.global }, .{ "ccmp", F.global }, .{ "nukt", F.global }, .{ "akhn", F.global }, .{ "rphf", F.rphf }, .{ "rkrf", F.global },
    .{ "pref", F.pref },   .{ "blwf", F.blwf },   .{ "abvf", F.abvf },   .{ "half", F.half },   .{ "pstf", F.pstf }, .{ "vatu", F.global },
    .{ "cjct", F.global },
};

/// The presentation features, applied together after the reordering
/// (init: a pre-base vowel sign starting a word).
const presentation = [_]struct { []const u8, u32 }{
    .{ "init", F.init },   .{ "pres", F.global }, .{ "abvs", F.global }, .{ "blws", F.global }, .{ "psts", F.global },
    .{ "haln", F.global }, .{ "calt", F.global }, .{ "clig", F.global }, .{ "rclt", F.global },
};

/// The positioning features.
const positioning = [_]struct { []const u8, u32 }{
    .{ "kern", F.global }, .{ "dist", F.global }, .{ "abvm", F.global }, .{ "blwm", F.global }, .{ "mark", F.global }, .{ "mkmk", F.global },
};

/// A shaped syllable's glyphs, in `out` (positions in font units);
/// `word_start` if it starts a word.
pub fn shape(font: *const Font, s: Script, cps: []const u21, clusters: []const u32, word_start: bool, out: *otl.Buffer) void {
    out.len = 0;
    const tags = s.tags();
    const gsub = otl.Table.gsub(font, &tags);
    const gpos = otl.Table.gposOf(font, &tags);

    // The characters, two-part vowel signs split.
    for (cps, clusters) |c, cl| {
        const parts: []const u21 = split(c) orelse &.{c};
        for (parts) |p| out.append(.{
            .id = font.glyphIndex(p),
            .cluster = cl,
            .cat = @backingInt(category(s, p)),
            .pos = matraPos(s, p, side(s, p)),
            .mask = F.global,
            .ignorable = p == 0x200c or p == 0x200d,
        });
    }
    // A sign alone shows on a dotted circle.
    const first: Cat = if (out.len > 0) @fromBackingInt(@intCast(out.glyphs[0].cat)) else .other;
    if (first == .matra or first == .modifier or first == .halant or first == .nukta) {
        const circle = font.glyphIndex(0x25cc);
        if (circle != opentype.missing_glyph) _ = insertAt(out, 0, .{ .id = circle, .cluster = out.glyphs[0].cluster, .cat = @backingInt(Cat.placeholder), .mask = F.global });
    }
    gsub.classify(out);

    if (out.len > 0 and isConsonantLike(out.glyphs[0])) initialReorder(font, &gsub, s, out);

    for (basic) |feature| applyFeature(&gsub, out, feature[0], feature[1]);
    finalReorder(s, out);
    // A pre-base vowel sign starting a word takes its initial form.
    if (word_start and out.len > 0 and out.glyphs[0].pos == Pos.pre_m) out.glyphs[0].mask |= F.init;
    applyStage(&gsub, out, &presentation);

    // Positioning: advances, then GPOS (marks placed on their bases).
    for (out.slice()) |*g| {
        g.x_advance = font.advance(g.id);
        g.x_offset = 0;
        g.y_offset = 0;
        g.attach = null;
    }
    gpos.classify(out);
    applyStage(&gpos, out, &positioning);
    otl.resolveAttachments(out);

    // Joiners leave nothing to see.
    var i: usize = 0;
    while (i < out.len) {
        if (out.glyphs[i].ignorable) {
            std.mem.copyForwards(otl.Glyph, out.glyphs[i .. out.len - 1], out.glyphs[i + 1 .. out.len]);
            out.len -= 1;
        } else i += 1;
    }
}

fn insertAt(b: *otl.Buffer, at: usize, g: otl.Glyph) bool {
    if (b.len == otl.max_glyphs) return false;
    std.mem.copyBackwards(otl.Glyph, b.glyphs[at + 1 .. b.len + 1], b.glyphs[at..b.len]);
    b.glyphs[at] = g;
    b.len += 1;
    return true;
}

fn catOf(g: otl.Glyph) Cat {
    return @fromBackingInt(@intCast(g.cat));
}

fn isConsonantLike(g: otl.Glyph) bool {
    return switch (catOf(g)) {
        .consonant, .ra, .placeholder, .vowel => true,
        else => false,
    };
}

fn isConsonant(g: otl.Glyph) bool {
    return switch (catOf(g)) {
        .consonant, .ra, .placeholder => true,
        else => false,
    };
}

/// Whether feature `feature` would change the glyphs `ids` (a consonant's
/// below or post-base form, a ra's reph).
fn wouldSubstitute(gsub: *const otl.Table, feature: []const u8, ids: []const u16) bool {
    var b: otl.Buffer = .{};
    for (ids) |id| b.append(.{ .id = id, .cluster = 0 });
    gsub.classify(&b);
    var lookups: [32]u16 = undefined;
    for (gsub.featureLookups(tag(feature[0..4]), &lookups)) |l| gsub.apply(&b, l, otl.all_features);
    if (b.len != ids.len) return true;
    for (b.slice(), ids) |g, id| if (g.id != id) return true;
    return false;
}

/// Finds the base consonant and reph, marks which glyphs each basic
/// feature is on, and puts reph and pre-base vowel signs first.
fn initialReorder(font: *const Font, gsub: *const otl.Table, s: Script, buf: *otl.Buffer) void {
    _ = font;
    const g = buf.slice();
    const n = g.len;
    // Each vowel sign's side, and which consonants have below or post-base
    // forms (their positions are set from these).
    var matras: [otl.max_glyphs]u8 = undefined;
    for (g, 0..) |x, i| matras[i] = x.pos;
    for (g) |*x| x.mask = F.global;
    var forms: [otl.max_glyphs]u8 = @splat(0);
    // The consonant with a pre-base form (Malayalam's ra after a virama).
    var pref: ?usize = null;

    // Reph: a ra and virama starting the syllable, with a consonant after.
    var limit: usize = 0;
    var reph = false;
    if (n >= 3 and catOf(g[0]) == .ra and catOf(g[1]) == .halant) {
        switch (s.rephMode()) {
            .implicit => reph = catOf(g[2]) != .zwj and wouldSubstitute(gsub, "rphf", &.{ g[0].id, g[1].id }),
            .explicit => reph = catOf(g[2]) == .zwj and wouldSubstitute(gsub, "rphf", &.{ g[0].id, g[1].id }),
            .none => {},
        }
        if (reph) {
            // Only if there is a base after it.
            reph = for (g[2..]) |x| {
                if (isConsonant(x)) break true;
            } else false;
        }
        if (reph) limit = 2;
    }

    // The base: the last consonant without a below or post-base form (a
    // consonant after a virama that has one is that form).
    var base: usize = limit;
    if (isConsonantLike(g[0]) and catOf(g[0]) != .vowel) {
        var i = n;
        var found = false;
        while (i > limit) {
            i -= 1;
            if (!isConsonant(g[i])) continue;
            if (i > limit and catOf(g[i - 1]) == .halant) {
                const below = wouldSubstitute(gsub, "blwf", &.{ g[i - 1].id, g[i].id }) or
                    wouldSubstitute(gsub, "blwf", &.{ g[i].id, g[i - 1].id });
                const post = wouldSubstitute(gsub, "pstf", &.{ g[i - 1].id, g[i].id }) or
                    wouldSubstitute(gsub, "pstf", &.{ g[i].id, g[i - 1].id });
                const pre = wouldSubstitute(gsub, "pref", &.{ g[i - 1].id, g[i].id });
                if (below or post or pre) {
                    forms[i] = if (below) Pos.below_c else Pos.post_c;
                    if (pre and !below and !post) pref = i;
                    continue;
                }
            }
            base = i;
            found = true;
            break;
        }
        if (!found) base = limit;
    }

    // Positions and masks.
    for (g, 0..) |*x, i| {
        if (i < base) {
            x.pos = Pos.pre_c;
            x.mask |= F.half;
        } else if (i == base) {
            x.pos = Pos.base_c;
        } else if (catOf(x.*) == .matra) {
            x.pos = matras[i];
        } else if (catOf(x.*) == .modifier) {
            x.pos = Pos.smvd;
        } else {
            x.pos = if (forms[i] != 0) forms[i] else Pos.after_main;
            x.mask |= F.blwf | F.abvf | F.pstf;
        }
    }
    if (pref) |p| {
        g[p - 1].mask |= F.pref;
        g[p].mask |= F.pref;
    }
    if (reph) {
        g[0].pos = Pos.ra_to_become_reph;
        g[1].pos = Pos.ra_to_become_reph;
        g[0].mask |= F.rphf;
        g[1].mask |= F.rphf;
        g[0].mask &= ~F.half;
        g[1].mask &= ~F.half;
    }
    // A virama or nukta stays with what it follows.
    for (g[1..], 1..) |*x, i| {
        if ((catOf(x.*) == .halant or catOf(x.*) == .nukta) and x.pos != Pos.ra_to_become_reph) {
            x.pos = g[i - 1].pos;
            if (g[i - 1].pos == Pos.base_c and catOf(x.*) == .halant) x.mask |= F.blwf | F.abvf | F.pstf;
        }
    }
    // A consonant after the base owns what is before it, back to the
    // last consonant or vowel sign.
    var last = base;
    for (g[base + 1 ..], base + 1..) |x, k| {
        if (isConsonant(x)) {
            for (g[last + 1 .. k]) |*y| if (y.pos < Pos.smvd) {
                y.pos = x.pos;
            };
            last = k;
        } else if (catOf(x) == .matra) last = k;
    }
    // Sorted into their positions (keeping the order of each).
    var i: usize = 1;
    while (i < buf.len) : (i += 1) {
        var k = i;
        while (k > 0 and buf.glyphs[k - 1].pos > buf.glyphs[i].pos) k -= 1;
        if (k < i) buf.move(i, k);
    }
}

/// After the basic features: reph goes to its place after the base, and
/// a pre-base vowel sign after any virama still showing before the base.
fn finalReorder(s: Script, buf: *otl.Buffer) void {
    // The base: the first glyph at the base position or after it (the
    // glyph before, if that is past it: the base ligated with a consonant
    // before it), as HarfBuzz finds it.
    const g = buf.slice();
    var base: usize = 0;
    while (base < g.len and g[base].pos < Pos.base_c) base += 1;
    if (base == g.len or (base > 0 and g[base].pos > Pos.base_c)) base -|= 1;

    // Pre-base vowel signs: after the last virama before the base (in
    // Malayalam and Tamil, whose consonants before the base are chillus or
    // show their viramas, right before it).
    var i: usize = 0;
    while (i < buf.len) : (i += 1) {
        if (buf.glyphs[i].pos != Pos.pre_m) continue;
        var to: ?usize = null;
        var k = i + 1;
        if (s == .malayalam or s == .tamil) {
            if (base > i + 1) to = base - 1;
        } else while (k < base) : (k += 1) if (catOf(buf.glyphs[k]) == .halant and !buf.glyphs[k].substituted) {
            to = k;
        };
        if (to) |t| {
            buf.move(i, t);
            if (base > i and base <= t) base -= 1;
        }
    }

    // Reph: the glyph made of ra and virama, at the start.
    if (buf.len > 0 and buf.glyphs[0].pos == Pos.ra_to_become_reph and buf.glyphs[0].mask & F.rphf != 0) {
        // Its new place: after the base and what is at the script's reph
        // position or before.
        var to: usize = base;
        while (to + 1 < buf.len and buf.glyphs[to + 1].pos <= rephPos(s)) to += 1;
        buf.move(0, to);
        if (to >= base) base -= 1;
    }

    // A pre-base form (made of virama and consonant after the base): before
    // the base (in Malayalam and Tamil) or after the virama or vowel sign
    // before it.
    for (buf.glyphs[base + 1 .. buf.len], base + 1..) |x, k| {
        if (x.mask & F.pref == 0 or !x.substituted) continue;
        var to = base;
        if (s != .malayalam and s != .tamil) {
            while (to > 0 and catOf(buf.glyphs[to - 1]) != .matra and catOf(buf.glyphs[to - 1]) != .halant) to -= 1;
        }
        buf.move(k, to);
        break;
    }
}

/// Applies `feature`'s lookups to the glyphs with `mask`.
fn applyFeature(table: *const otl.Table, buf: *otl.Buffer, feature: []const u8, mask: u32) void {
    var lookups: [64]u16 = undefined;
    for (table.featureLookups(tag(feature[0..4]), &lookups)) |l| table.apply(buf, l, mask);
}

/// Applies `features` together: their lookups in the font's order, each
/// to the glyphs of the features it is in.
fn applyStage(table: *const otl.Table, buf: *otl.Buffer, features: []const struct { []const u8, u32 }) void {
    const Entry = struct { lookup: u16, mask: u32 };
    var all: [128]Entry = undefined;
    var n: usize = 0;
    for (features) |f| {
        var lookups: [64]u16 = undefined;
        next: for (table.featureLookups(tag(f[0][0..4]), &lookups)) |l| {
            for (all[0..n]) |*e| if (e.lookup == l) {
                e.mask |= f[1];
                continue :next;
            };
            if (n == all.len) break;
            all[n] = .{ .lookup = l, .mask = f[1] };
            n += 1;
        }
    }
    std.mem.sort(Entry, all[0..n], {}, struct {
        fn lt(_: void, a: Entry, b: Entry) bool {
            return a.lookup < b.lookup;
        }
    }.lt);
    for (all[0..n]) |e| table.apply(buf, e.lookup, e.mask);
}

// --- Tests ------------------------------------------------------------------

const testing = std.testing;

fn syllables(s: Script, text: []const u8, want: []const []const u8) !void {
    var cps: [64]u21 = undefined;
    var starts: [65]usize = undefined;
    var n: usize = 0;
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    var at: usize = 0;
    while (it.nextCodepointSlice()) |sl| : (n += 1) {
        cps[n] = try std.unicode.utf8Decode(sl);
        starts[n] = at;
        at += sl.len;
    }
    starts[n] = text.len;
    var i: usize = 0;
    for (want) |w| {
        const end = syllableEnd(s, cps[0..n], i);
        try testing.expectEqualStrings(w, text[starts[i]..starts[end]]);
        i = end;
    }
    try testing.expectEqual(n, i);
}

test "syllables" {
    // Consonants joined by viramas, with their vowel signs and marks.
    try syllables(.devanagari, "हिन्दी", &.{ "हि", "न्दी" });
    try syllables(.devanagari, "क्षत्रिय", &.{ "क्ष", "त्रि", "य" });
    try syllables(.devanagari, "अंग्रेज़ी", &.{ "अं", "ग्रे", "ज़ी" });
    try syllables(.bengali, "বাংলা", &.{ "বাং", "লা" });
    try syllables(.gurmukhi, "ਪੰਜਾਬੀ", &.{ "ਪੰ", "ਜਾ", "ਬੀ" });
    try syllables(.gurmukhi, "ਅੰਮ੍ਰਿਤਸਰ", &.{ "ਅੰ", "ਮ੍ਰਿ", "ਤ", "ਸ", "ਰ" });
    try syllables(.gujarati, "ગુજરાતી", &.{ "ગુ", "જ", "રા", "તી" });
    try syllables(.gujarati, "કૃષ્ણ", &.{ "કૃ", "ષ્ણ" });
    try syllables(.tamil, "தமிழ்", &.{ "த", "மி", "ழ்" });
    try syllables(.telugu, "తెలుగు", &.{ "తె", "లు", "గు" });
    try syllables(.kannada, "ಕನ್ನಡ", &.{ "ಕ", "ನ್ನ", "ಡ" });
    try syllables(.malayalam, "മലയാളം", &.{ "മ", "ല", "യാ", "ളം" });
    try syllables(.oriya, "ଓଡ଼ିଆ", &.{ "ଓ", "ଡ଼ି", "ଆ" });
    // A virama with a non-joiner ends the syllable.
    try syllables(.telugu, "ద్‌లో", &.{ "ద్‌", "లో" });
}

test "vowel signs split into their parts" {
    try testing.expectEqualSlices(u21, &.{ 0x9c7, 0x9be }, split(0x9cb).?);
    try testing.expectEqualSlices(u21, &.{ 0xcc6, 0xcc2, 0xcd5 }, split(0xccb).?);
    try testing.expectEqual(null, split(0x915));
}
