//! delta_probe.zig — v26.2 diagnostic: does the tracked delta path engage,
//! how many pages does a delta window actually mark, and what does the
//! tracked vs full-scan emitter cost on the same state?
//!
//! Usage (from runtime/):
//!   zig run src/delta_probe.zig -- <game.libyte> [frames]

const std = @import("std");
const c = @import("core.zig");
const tt = @import("timetravel.zig");
const engine = @import("engine.zig");
const audio = @import("audio.zig");
const hostopt = @import("hostopt.zig");

var sink: [735]i16 = undefined;

fn nowNs() u64 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

fn markedPages() u32 {
    var n: u32 = 0;
    for (c.snap_page_dirty) |m| {
        if (m != 0) n += 1;
    }
    return n;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const alloc = init.arena.allocator();
    const args = try init.minimal.args.toSlice(alloc);
    if (args.len < 2) {
        std.debug.print("usage: delta_probe <game.libyte> [frames]\n", .{});
        return error.Usage;
    }
    const nframes: u32 = if (args.len > 2) (std.fmt.parseInt(u32, args[2], 10) catch 60) else 60;
    var dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
    const buf = try alloc.alloc(u8, 64 * 1024 * 1024);
    const blob = try dir.readFile(io, args[1], buf);
    if (engine.init(blob) != 0) return error.Init;

    // warm
    var f: u32 = 0;
    while (f < 30) : (f += 1) {
        engine.frame();
        _ = audio.pull(&sink);
        _ = tt.stateHash(f);
    }

    // ---- pattern A: untracked base + churn + full-scan delta ----
    const base_img = try tt.serialize(alloc, try tt.Snapshot.capture(alloc, c.rd32(c.ADDR_FRAME)));
    f = 0;
    while (f < nframes) : (f += 1) {
        engine.frame();
        _ = audio.pull(&sink);
    }
    const db = try alloc.alloc(u8, hostopt.deltaMax());
    var hits: u64 = hostopt.delta_tracked_hits;
    var n_full = hostopt.deltaSave(base_img.ptr, base_img.len, db.ptr, db.len);
    if (n_full == 0) return error.DeltaFailed;
    std.debug.print("A (untracked): {d} B delta, tracked_hits unchanged = {}\n", .{ n_full, hostopt.delta_tracked_hits == hits });
    // NOTE: A and B run on DIFFERENT (base, state) pairs — the byte-identity
    // proof lives in test_g03 against the same pair; here it is timing only.

    var t0 = nowNs();
    var i: u32 = 0;
    while (i < 100) : (i += 1) n_full = hostopt.deltaSave(base_img.ptr, base_img.len, db.ptr, db.len);
    var t_full = nowNs() - t0;

    // ---- pattern B: tracked base + same churn + tracked delta ----
    c.delta_tracking = true;
    const base_b = try tt.serialize(alloc, try tt.Snapshot.capture(alloc, c.rd32(c.ADDR_FRAME))); // arms epoch
    f = 0;
    while (f < nframes) : (f += 1) {
        engine.frame();
        _ = audio.pull(&sink);
    }
    const marked = markedPages();
    hits = hostopt.delta_tracked_hits;
    const n_tr = hostopt.deltaSave(base_b.ptr, base_b.len, db.ptr, db.len);
    if (n_tr == 0) return error.DeltaFailed;
    std.debug.print("B (tracked):   {d} B delta | marked pages {d}/{d} ({d:.1}%) | gate engaged = {}\n", .{ n_tr, marked, c.HASH_PAGES, @as(f64, @floatFromInt(marked)) * 100.0 / @as(f64, @floatFromInt(c.HASH_PAGES)), hostopt.delta_tracked_hits == hits + 1 });
    std.debug.print("byte-identical deltas: {}\n", .{n_tr == n_full});

    t0 = nowNs();
    i = 0;
    while (i < 100) : (i += 1) _ = hostopt.deltaSave(base_b.ptr, base_b.len, db.ptr, db.len);
    const t_tr = nowNs() - t0;

    std.debug.print("full-scan: {d:.1} us/iter | tracked: {d:.1} us/iter | ratio {d:.2}x\n", .{
        @as(f64, @floatFromInt(t_full)) / 100.0 / 1000.0,
        @as(f64, @floatFromInt(t_tr)) / 100.0 / 1000.0,
        @as(f64, @floatFromInt(t_full)) / @as(f64, @floatFromInt(t_tr)),
    });
    t_full = 0; // silence unused-var if build flavor differs
}
