//! ============================================================================
//! drawq_plane.zig — v78 OPT_RENDER STAGED-B: the VM-side analytic draw plane
//! ============================================================================
//!
//! THE DOCTRINE (docs/OPT_RENDER.md section 8): the draw fns stream
//! `drawq(#arch, x, y, z, r, tok, rgba);` rows — one packed 24 B row per
//! archetype, appended to a per-archetype RING on this plane. The plane is
//! the texmap/drawlist doctrine applied to geometry: OUTSIDE c.mem — never
//! hashed (the movie's chain cannot see it), never snapshotted (rewind
//! never restores it), wiped on load and per frame. The rows ARE the
//! frame's prim table; the bridge stages them into the generated module
//! (lila_mosaic.buildFromDrawq) with zero host code.
//!
//! THE ONE-LEAF LAW: the interpreter AND both AOT tiers append through the
//! ONE lila_drawq leaf (lila_aot_bridge.zig) — the plane is tier-identical
//! by construction, and `runner --dump-drawq` proves it as a byte
//! differential (the movie chain covers only c.mem).
//!
//! CAPACITIES ARE HARD RING LIMITS: the ::render block's per-slot `cap` is
//! a ceiling the checker AND the loader both validate (max 16 slots, ring
//! sum <= 2048 — ERR_LIMIT_DRAWQ). Overflow is LOUD, never a silent drop:
//! the plane latches the offending slot (overflowSlot(); -1 = clean) and
//! the host fails the run — dropped draws are corruption, not degradation.
//!
//! DETERMINISM: rows append in draw order (the VM's execution order); the
//! counting sort downstream is integer-keyed — the whole-loop determinism
//! proofs extend the v27 drawlist law unchanged. No allocation anywhere;
//! all state is static (module state, per-game, never hashed).
//!
//! THE ROW ABI (SPEC-3, pinned in gen_gates.zig + gen_spec_registry.zig):
//! 24 B packed — cx/cy/cz: f32, r: f32, rgba: u32, token: u16 (+2 pad).
//! token is the row's u16 PAYLOAD, clamped to [0, 65535] on append;
//! per-kind meaning by the manifest's contract (capsule: the Q8.8
//! half-length; sphere/glow/box: ignored).

const std = @import("std");

/// The slot ceiling (the loader + the checker mirror this number).
pub const MAX_SLOTS: u32 = 16;

/// The ring POOL: the sum of all slots' capacities (the plane's total row
/// budget — the loader + the checker mirror this number; it matches
/// mosaic.MOSAIC_MAX_PRIMS, the module's 2K content cap).
pub const MAX_RING_ROWS: u32 = 2048;

/// The packed 24 B row (extern: the layout IS the ABI — SPEC-3 pins every
/// offset; the runner's --dump-drawq serializes rows verbatim).
pub const Row = extern struct {
    cx: f32,
    cy: f32,
    cz: f32,
    r: f32,
    rgba: u32,
    token: u16,
    _pad: u16 = 0,
};

comptime {
    if (@sizeOf(Row) != 24)
        @compileError("drawq.Row must be 24 bytes (the Staged-B packed row ABI — SPEC-3)");
    if (@offsetOf(Row, "token") != 20)
        @compileError("drawq.Row.token must sit at offset 20 (the Staged-B packed row ABI — SPEC-3)");
}

// ---------------- the plane state (all static; never hashed) ----------------

var n_slots: u32 = 0;
var kinds: [MAX_SLOTS]u8 = @splat(0);
var caps: [MAX_SLOTS]u16 = @splat(0);
var counts: [MAX_SLOTS]u32 = @splat(0);
/// bases[s] = the pool offset of slot s's ring; bases[n_slots] = the pool
/// end (the prefix-sum makes every append O(1) with zero searching).
var bases: [MAX_SLOTS + 1]u32 = @splat(0);
var pool: [MAX_RING_ROWS]Row = undefined;
/// -1 = clean frame; >= 0 = the slot whose ring overflowed (a HAND-CRAFTED
/// cart appending to a foreign slot latches here too — contract loudness);
/// the host reads it through engine.zig (c.drawq_overflow_slot) and fails
/// the run.
var overflow_slot: i32 = -1;

/// Configure the rings from the .libyte's DRAWQ slot-table trailer (the
/// loader's call — kinds/caps in DECLARATION order). The loader validates
/// the ceilings (n <= MAX_SLOTS, sum <= MAX_RING_ROWS -> ERR_LIMIT_DRAWQ)
/// BEFORE this runs; a host calling configure directly owns the same law
/// (defensively, caps beyond the pool are clamped into it — never a write
/// out of bounds). Resets the plane to the load-time posture.
pub fn configure(new_kinds: []const u8, new_caps: []const u16) void {
    n_slots = @min(@as(u32, @intCast(new_kinds.len)), @as(u32, @intCast(new_caps.len)));
    if (n_slots > MAX_SLOTS) n_slots = MAX_SLOTS;
    var acc: u32 = 0;
    var s: u32 = 0;
    while (s < n_slots) : (s += 1) {
        const k = new_kinds[s];
        var cp: u32 = new_caps[s];
        kinds[s] = k;
        if (acc + cp > MAX_RING_ROWS) cp = if (acc < MAX_RING_ROWS) MAX_RING_ROWS - acc else 0;
        caps[s] = @intCast(@min(cp, std.math.maxInt(u16)));
        bases[s] = acc;
        acc += caps[s];
        counts[s] = 0;
    }
    bases[n_slots] = acc;
    overflow_slot = -1;
}

/// The per-frame wipe (engine.zig calls it at frame start — the plane is a
/// per-frame sibling of the sprite stream). Counts and the overflow latch
/// clear; the ring configuration survives (it is the cart's, not the
/// frame's).
pub fn beginFrame() void {
    var s: u32 = 0;
    while (s < n_slots) : (s += 1) counts[s] = 0;
    overflow_slot = -1;
}

/// The load-time wipe (a cart reload must never see the previous cart's
/// rings — the same zeroing law the asset plane honors). Clears the whole
/// configuration; the next configure() rebuilds it.
pub fn resetOnLoad() void {
    n_slots = 0;
    overflow_slot = -1;
}

/// Append one row to slot `slot`. LOUD overflow: a full ring or a foreign
/// slot latches (never a silent drop, never an out-of-bounds write). The
/// row literal may omit `token` (defaults 0) — the interpreter leaf and
/// the AOT snippets both fill it.
pub fn append(slot: u32, row: anytype) void {
    if (slot >= n_slots) {
        // contract loudness: the checker resolves #arch against the slot
        // table, so only a hand-crafted cart lands here — latch it
        overflow_slot = @intCast(slot);
        return;
    }
    const cnt = counts[slot];
    if (cnt >= caps[slot]) {
        overflow_slot = @intCast(slot);
        return;
    }
    pool[bases[slot] + cnt] = .{
        .cx = row.cx,
        .cy = row.cy,
        .cz = row.cz,
        .r = row.r,
        .rgba = row.rgba,
        .token = if (@hasField(@TypeOf(row), "token")) row.token else 0,
    };
    counts[slot] = cnt + 1;
}

/// The number of configured slots (the --dump-drawq header field).
pub fn slotCount_all() u32 {
    return n_slots;
}

/// The slot's ring kind byte (the manifest's wire byte — SPEC-4 reads it
/// back after configure to prove the round-trip).
pub fn slotKind(slot: u32) u8 {
    if (slot >= n_slots) return 0;
    return kinds[slot];
}

/// The slot's resident row count (append order — declaration order across
/// slots, draw order within a slot; the bridge walks exactly this).
pub fn slotCount(slot: u32) u32 {
    if (slot >= n_slots) return 0;
    return counts[slot];
}

/// The slot's rows (append order = draw order = the deterministic law).
pub fn slotRows(slot: u32) []const Row {
    if (slot >= n_slots) return &[_]Row{};
    const n = counts[slot];
    return pool[bases[slot] .. bases[slot] + n];
}

/// Total rows across all slots (engine.zig's zero-work fast path).
pub fn totalRows() u32 {
    var total: u32 = 0;
    var s: u32 = 0;
    while (s < n_slots) : (s += 1) total += counts[s];
    return total;
}

/// True when any append latched this frame (the LOUD error — engine.zig
/// surfaces it; the host fails the run).
pub fn overflowed() bool {
    return overflow_slot >= 0;
}

/// The latched slot (-1 = clean). A foreign-slot append latches its slot
/// index; a ring overflow latches the ring's slot.
pub fn overflowSlot() i32 {
    return overflow_slot;
}

// ---------------- the plane's own gate (SPEC-4's law, host-side twin) ----------------

test "the plane's rings hold append order and latch loudly" {
    const kinds_t = [2]u8{ 0, 7 };
    const caps_t = [2]u16{ 2, 1 };
    configure(&kinds_t, &caps_t);
    beginFrame();
    append(0, .{ .cx = 1, .cy = 2, .cz = 3, .r = 4, .rgba = 0xAABBCCDD, .token = 640 });
    append(0, .{ .cx = 5, .cy = 6, .cz = 7, .r = 8, .rgba = 0x11223344 }); // token defaults 0
    append(1, .{ .cx = 9, .cy = 0, .cz = 0, .r = 1, .rgba = 2, .token = 3 });
    try std.testing.expectEqual(@as(u32, 3), totalRows());
    const rows0 = slotRows(0);
    try std.testing.expectEqual(@as(usize, 2), rows0.len);
    try std.testing.expectEqual(@as(f32, 1), rows0[0].cx);
    try std.testing.expectEqual(@as(u16, 640), rows0[0].token);
    try std.testing.expectEqual(@as(u16, 0), rows0[1].token);
    try std.testing.expectEqual(@as(u32, 1), slotCount(1));
    try std.testing.expect(!overflowed());
    // both overflow classes latch: full ring, foreign slot
    append(1, .{ .cx = 0, .cy = 0, .cz = 0, .r = 0, .rgba = 0 }); // ring 1 is full (cap 1)
    try std.testing.expect(overflowed());
    try std.testing.expectEqual(@as(i32, 1), overflowSlot());
    beginFrame();
    try std.testing.expect(!overflowed());
    append(9, .{ .cx = 0, .cy = 0, .cz = 0, .r = 0, .rgba = 0 }); // foreign slot
    try std.testing.expectEqual(@as(i32, 9), overflowSlot());
    // counts never exceed caps; a reset rebuilds cleanly
    try std.testing.expectEqual(@as(u32, 0), slotCount(9));
    resetOnLoad();
    try std.testing.expectEqual(@as(u32, 0), slotCount_all());
    try std.testing.expectEqual(@as(u32, 0), totalRows());
    // restore the gate's posture for any test that runs after this one
    configure(&kinds_t, &caps_t);
    beginFrame();
    resetOnLoad();
}

test "configure clamps a lying table into the pool (never OOB)" {
    var big_kinds: [MAX_SLOTS + 4]u8 = @splat(0);
    var big_caps: [MAX_SLOTS + 4]u16 = @splat(4096);
    configure(&big_kinds, &big_caps);
    try std.testing.expectEqual(MAX_SLOTS, slotCount_all());
    // the pool law: slot 0 swallows the whole 2048-row budget, every later
    // slot clamps to an empty ring — the loader would have refused this
    // table outright (ERR_LIMIT_DRAWQ); a host bypassing it gets the clamp,
    // never an out-of-bounds write
    try std.testing.expectEqual(@as(u16, 2048), caps[0]);
    var s: u32 = 1;
    while (s < MAX_SLOTS) : (s += 1) try std.testing.expectEqual(@as(u16, 0), caps[s]);
    s = 0;
    while (s < MAX_SLOTS) : (s += 1) {
        const rows = slotRows(s);
        try std.testing.expect(rows.len == 0); // empty frame after configure
        append(s, .{ .cx = 0, .cy = 0, .cz = 0, .r = 1, .rgba = 0xFFFFFFFF, .token = 1 });
    }
    // slot 0's row landed; the empty rings latched their overflow (loud)
    try std.testing.expectEqual(@as(u32, 1), totalRows());
    try std.testing.expect(overflowed());
    resetOnLoad();
}
