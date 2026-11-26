//! runtime/src/test_predecode.zig — v23.9 PRE-DECODED DISPATCH tests
//! (+ the v69 superoperator-fusion invariants).
//!
//! v23.9 replaced the interpreter's per-instruction byte-assembly fetch
//! (iOp + iA + iB + iC = 13 byte loads through the flat image) with a
//! native-word cache decoded once at load time, and inlined the hot
//! handler bodies into the fetch loop (the shared inline fns dispatch()
//! also calls). v69 adds the peephole pass: the top 16 measured opcode
//! PAIRS fuse into single decoded ops (decodeCode(true) — the loader's
//! default), each arm being exactly the two handler bodies back-to-back.
//!
//! These tests pin the invariants that make both safe:
//!
//!   1. DECODE FIDELITY (unfused) — every cached instruction is
//!      field-for-field identical to the bytes in the code section.
//!   2. FUSION SHAPE (fused) — every fused slot corresponds to a real
//!      FUSE_PAIRS match in the raw stream, its landing pad (slot i+1)
//!      keeps the verbatim decode, packing is exact, and pairs never
//!      overlap or run off the end.
//!   3. FAST == LEGACY — a full simulation run with the (fused) cache
//!      armed is BIT-IDENTICAL to the legacy byte fetch, on fixtures
//!      whose opcode mix covers the hot switch and the f32 paths.
//!   4. FUSED == UNFUSED — two cache-armed runs differing ONLY in the
//!      peephole must hash identically (the fusion-is-transparent proof,
//!      isolated from the legacy path).
//!   5. DEBUGGER EXACTNESS — a breakpoint set on the INTERIOR pc of a
//!      fused pair must fire (the debug module re-decodes unfused on
//!      arm), and the debugged run hashes like the free run.
//!   6. GATE DISCIPLINE — the loader arms the cache on success only, and
//!      a hand-disarmed cache runs the legacy path without complaint.
//!
//! If a future opcode change breaks any of these, the fast path is
//! silently wrong for every loaded cartridge — this suite is the tripwire.

const std = @import("std");
const c = @import("core.zig");
const engine = @import("engine.zig");
const audio = @import("audio.zig");
const tt = @import("timetravel.zig");
const loader = @import("loader.zig");
const dbg = @import("lila_debug.zig");

fn runFrames(n: u32) void {
    var sink: [735]i16 = undefined;
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        engine.frame();
        _ = audio.pull(&sink);
    }
}

/// Full fresh-engine boot (engine.init resets the engine-external state a
/// bare loader.load leaves behind — audio phase, frame counter, RNG — so
/// two boots are comparable; the test_v23 hash-chain tests use the same
/// discipline).
fn boot(blob: []const u8) !void {
    if (engine.init(blob) != c.ERR_OK) return error.BootFailed;
}

test "decode fidelity (unfused): every cached instruction mirrors the code bytes" {
    const blob = @embedFile("test_v23_fixture.libyte");
    if (loader.load(blob) != c.ERR_OK) return error.BootFailed;
    c.decodeCode(false);
    try std.testing.expect(c.code_dec_n == c.instr_count);

    var i: u32 = 0;
    while (i < c.instr_count) : (i += 1) {
        const di = c.code_dec[i];
        const base = c.ADDR_CODE + i * c.INSTR_SIZE;
        try std.testing.expectEqual(c.rd8(base), di.op);
        try std.testing.expectEqual(c.iA(i), di.a);
        try std.testing.expectEqual(c.iB(i), di.b);
        try std.testing.expectEqual(c.iC(i), di.c);
        try std.testing.expectEqual(c.iExtra(i), di.extra);
    }
}

test "fusion shape: every fused slot is a real pair match with an exact landing pad" {
    const blob = @embedFile("test_v23_fixture.libyte");
    if (loader.load(blob) != c.ERR_OK) return error.BootFailed;
    c.decodeCode(true);

    var fused_slots: u32 = 0;
    var i: u32 = 0;
    while (i < c.instr_count) : (i += 1) {
        const op = c.code_dec[i].op;
        if (op < c.FUSE0) continue;
        fused_slots += 1;
        const k = op - c.FUSE0;
        // the pair must match the raw stream at (i, i+1)
        try std.testing.expect(i + 1 < c.instr_count); // never off the end
        try std.testing.expectEqual(c.FUSE_PAIRS[k].a, c.iOp(i));
        try std.testing.expectEqual(c.FUSE_PAIRS[k].b, c.iOp(i + 1));
        // packing: a1/b1 verbatim, c = a2, extra = b2
        try std.testing.expectEqual(c.iA(i), c.code_dec[i].a);
        try std.testing.expectEqual(c.iB(i), c.code_dec[i].b);
        try std.testing.expectEqual(c.iA(i + 1), c.code_dec[i].c);
        try std.testing.expectEqual(c.iB(i + 1), @as(i32, @bitCast(c.code_dec[i].extra)));
        // the landing pad keeps the verbatim decode
        try std.testing.expectEqual(c.iOp(i + 1), c.code_dec[i + 1].op);
        try std.testing.expectEqual(c.iA(i + 1), c.code_dec[i + 1].a);
        // pairs never overlap: the interior slot is not itself fused
        try std.testing.expect(c.code_dec[i + 1].op < c.FUSE0);
        i += 1; // consume the pair like the peephole did
    }
    // the fixture must actually exercise fusion, or this test is vacuous
    try std.testing.expect(fused_slots > 0);
}

test "fast path (fused) is bit-identical to the legacy byte fetch (v23 fixture)" {
    // pass 1: pre-decoded + fused (the loader armed both)
    const blob = @embedFile("test_v23_fixture.libyte");
    try boot(blob);
    try std.testing.expect(c.code_dec_n == c.instr_count); // armed
    var fused_seen = false;
    var s: u32 = 0;
    while (s < c.instr_count) : (s += 1) {
        if (c.code_dec[s].op >= c.FUSE0) fused_seen = true;
    }
    try std.testing.expect(fused_seen); // the differential covers fusion
    runFrames(120);
    const fast_hash = tt.stateHash(120);

    // pass 2: same cartridge, fresh boot, cache disarmed -> legacy fetch
    try boot(blob);
    c.code_dec_n = 0; // disarm AFTER boot (the gate reads it per step)
    try std.testing.expect(c.code_dec_n != c.instr_count);
    runFrames(120);
    const legacy_hash = tt.stateHash(120);

    try std.testing.expectEqual(fast_hash, legacy_hash);
}

test "fast path (fused) is bit-identical to the legacy byte fetch (f32 fixture)" {
    // the f32 fixture drives the softfloat/native-float opcodes plus the
    // conversions — the other half of the hot switch's coverage.
    const blob = @embedFile("test_f32_fixture.libyte");
    try boot(blob);
    runFrames(120);
    const fast_hash = tt.stateHash(120);

    try boot(blob);
    c.code_dec_n = 0;
    runFrames(120);
    const legacy_hash = tt.stateHash(120);

    try std.testing.expectEqual(fast_hash, legacy_hash);
}

test "fused == unfused decode: the peephole alone moves nothing (the v69 proof)" {
    // two cache-armed runs, identical except the peephole — this isolates
    // fusion transparency from the legacy-path differential above.
    const blob = @embedFile("test_fixture.libyte"); // the heaviest fuser
    try boot(blob); // loader decoded fused
    var fused_n: u32 = 0;
    var s: u32 = 0;
    while (s < c.instr_count) : (s += 1) {
        if (c.code_dec[s].op >= c.FUSE0) fused_n += 1;
    }
    try std.testing.expect(fused_n > 0);
    runFrames(120);
    const fused_hash = tt.stateHash(120);

    try boot(blob);
    c.decodeCode(false); // re-decode verbatim, cache stays armed
    try std.testing.expect(c.code_dec_n == c.instr_count);
    runFrames(120);
    const unfused_hash = tt.stateHash(120);

    try std.testing.expectEqual(fused_hash, unfused_hash);
}

test "debugger exactness: an interior breakpoint of a fused pair fires" {
    // NOTE the ordering trap this test exists to teach: set_breakpoint
    // re-decodes UNFUSED (recompute_hook), so the interior scan must
    // collect every fused pair FIRST — arming mid-scan would unfuse the
    // cache the scan is reading.
    const blob = @embedFile("test_fixture.libyte"); // the heaviest fuser
    try boot(blob); // fused

    const Pc = struct { pc: u32, fn_idx: u32 };
    var interiors: [256]Pc = undefined;
    var n_interior: u32 = 0;
    var i: u32 = 0;
    while (i + 1 < c.instr_count) : (i += 1) {
        if (c.code_dec[i].op >= c.FUSE0) {
            const pc = i + 1;
            var owner: u32 = 0;
            var fi: u32 = 0;
            while (fi < c.n_fns) : (fi += 1) {
                if (pc >= c.fnStart(fi) and pc < c.fnStart(fi) + c.fnLen(fi)) {
                    owner = fi;
                    break;
                }
            }
            interiors[n_interior] = .{ .pc = pc, .fn_idx = owner };
            n_interior += 1;
            i += 1; // the pair's interior is not itself fused
        }
    }
    try std.testing.expect(n_interior > 0); // fixture exercises fusion
    try std.testing.expect(n_interior <= interiors.len);

    // Break on the INTERIOR pcs in batches of MAX_BREAKPOINTS (the table
    // is 64 wide and this fixture has more pairs than that — a debugger
    // host sweeps the same way). If the decode stayed fused under hooks,
    // none of these could ever fire — that is the trap this test guards.
    var batch_start: u32 = 0;
    var fired = false;
    while (batch_start < n_interior and !fired) : (batch_start += @intCast(dbg.MAX_BREAKPOINTS)) {
        const batch_end = @min(batch_start + @as(u32, @intCast(dbg.MAX_BREAKPOINTS)), n_interior);
        for (interiors[batch_start..batch_end]) |x| {
            try std.testing.expect(dbg.set_breakpoint(x.fn_idx, x.pc) > 0);
        }
        try std.testing.expect(dbg.hook_enabled);
        // arming re-decoded unfused: NO fused op remains anywhere
        var s: u32 = 0;
        while (s < c.instr_count) : (s += 1) {
            try std.testing.expect(c.code_dec[s].op < c.FUSE0);
        }
        runFrames(120);
        fired = dbg.paused;
        dbg.clear_all_breakpoints();
    }
    try std.testing.expect(fired); // an interior pc WAS observed

    // disarming re-fused: the pairs are back, exactly as many
    try std.testing.expect(!dbg.hook_enabled);
    var re_fused: u32 = 0;
    var s2: u32 = 0;
    while (s2 < c.instr_count) : (s2 += 1) {
        if (c.code_dec[s2].op >= c.FUSE0) re_fused += 1;
    }
    try std.testing.expectEqual(n_interior, re_fused);

    // and the debugged timeline hashed like the free run (breakpoints are
    // read-only — the v23.1 contract, now over the fuse/unfuse crossing)
    try boot(blob);
    runFrames(120);
    const free_hash = tt.stateHash(120);
    try boot(blob);
    for (interiors[0..@min(n_interior, @as(u32, @intCast(dbg.MAX_BREAKPOINTS)))]) |x| {
        _ = dbg.set_breakpoint(x.fn_idx, x.pc);
    }
    runFrames(120);
    try std.testing.expectEqual(free_hash, tt.stateHash(120));
    dbg.clear_all_breakpoints();
}

test "gate discipline: loader re-arms on reload, decodeCode is pure" {
    const blob = @embedFile("test_v23_fixture.libyte");
    try boot(blob);
    c.code_dec_n = 0; // disarm by hand
    c.decodeCode(false); // re-decode must restore the armed state exactly
    try std.testing.expect(c.code_dec_n == c.instr_count);

    // and the re-decode matches the bytes again (idempotence)
    var i: u32 = 0;
    while (i < c.instr_count) : (i += 1) {
        try std.testing.expectEqual(c.iOp(i), c.code_dec[i].op);
        try std.testing.expectEqual(c.iA(i), c.code_dec[i].a);
    }
}

test "failed load never arms the cache" {
    // a truncated blob must leave code_dec_n disarmed even after a
    // successful load had armed it before (hot-swap rollback safety)
    const blob = @embedFile("test_v23_fixture.libyte");
    try boot(blob);
    try std.testing.expect(c.code_dec_n == c.instr_count);

    const bad = blob[0 .. blob.len - 3]; // chop the tail: typed error
    try std.testing.expect(loader.load(bad) != c.ERR_OK);
    try std.testing.expect(c.code_dec_n == 0);
    try std.testing.expect(c.instr_count == 0);
}
