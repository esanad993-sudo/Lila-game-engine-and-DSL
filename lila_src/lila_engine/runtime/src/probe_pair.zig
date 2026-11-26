//! probe_pair.zig — the v30 pair@64K WALL ATTRIBUTION probe.
//!
//! Arms spatial.zig's comptime-gated counters (SPAT_STATS) and runs a
//! yardstick cart through the REAL engine at a chosen profile, reporting:
//!   - steady-state per-frame wall (fill window excluded — the banked
//!     bench_host 1000-frame means dilute with cheap ramp frames; the
//!     at-capacity number is the honest one)
//!   - spatial volumes: scans, build steps, A-walks, candidates, live
//!     tests, touches, enter/exit events per frame
//!   - spatial time split: grid build / A-walk(+handlers) / handler-only,
//!     plus the derived movement+overhead residue
//!
//! Build (huge profile, the only one pair4096 loads on):
//!   scripts/probe_pair.sh          # writes build/probe_pair
//!   build/probe_pair demo/stress_v24_pair4096.libyte 170 300
//!
//! Cart A/B variants (ad-hoc, never committed to demo/ — the committed
//! family is byte-identity-gated by gen_stress_cart.py --verify):
//!   empty-handler  — isolates handler machinery+body from scan work
//!   radius-1       — near-zero events, different candidate volume (the
//!                    2-point per-candidate/per-A cost fit)
const std = @import("std");
pub const SPAT_STATS = true; // arms spatial.zig instrumentation (this file IS root)
const c = @import("core.zig");
const engine = @import("engine.zig");
const spatial = @import("spatial.zig");

fn perFrame(v: u64, frames: u32) f64 {
    return @as(f64, @floatFromInt(v)) / @as(f64, @floatFromInt(frames));
}
fn ratio(n: u64, d: u64) f64 {
    return @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(@max(d, 1)));
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) {
        std.debug.print("usage: probe_pair <cart.libyte> [fill=170] [measure=300]\n", .{});
        return;
    }
    const fill: u32 = if (args.len > 2) (std.fmt.parseInt(u32, args[2], 10) catch 170) else 170;
    const measure: u32 = if (args.len > 3) (std.fmt.parseInt(u32, args[3], 10) catch 300) else 300;

    var dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer dir.close(io);
    var buf: [4 * 1024 * 1024]u8 = undefined; // pair4096 blob + slack
    const blob = dir.readFile(io, args[1], &buf) catch {
        std.debug.print("probe_pair: cannot read {s}\n", .{args[1]});
        return;
    };
    if (engine.init(blob) != 0) {
        std.debug.print("probe_pair: engine.init failed (profile capacity vs cart?)\n", .{});
        return;
    }
    engine.rememberSchema();

    // ---- fill phase: population ramps toward cap; NOT measured ----
    var f: u32 = 0;
    while (f < fill) : (f += 1) engine.frame();

    // ---- measured steady-state window ----
    spatial.statsReset();
    const ns = try arena.alloc(u64, measure);
    f = 0;
    while (f < measure) : (f += 1) {
        const t0 = engine.nowNs();
        engine.frame();
        ns[f] = engine.nowNs() -| t0;
    }
    const S = spatial.statsSnapshot();

    // calibrate the clock-read overhead: 2 reads sit inside each measured
    // handler window's WALL (the window itself stays honest); subtract the
    // measured bias from the derived walk-only number.
    var cal: u64 = 0;
    {
        var i: u32 = 0;
        while (i < 1024) : (i += 1) {
            const t0 = engine.nowNs();
            const t1 = engine.nowNs();
            cal += t1 -| t0;
        }
        cal /= 1024;
    }

    // percentiles over a sorted copy
    const srt = try arena.dupe(u64, ns);
    std.mem.sort(u64, srt, {}, std.sort.asc(u64));
    var sum: u64 = 0;
    for (ns) |v| sum += v;
    const mean: f64 = @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(measure));
    const med: f64 = @as(f64, @floatFromInt(srt[measure / 2]));
    const p95: f64 = @as(f64, @floatFromInt(srt[(measure * 95) / 100]));
    const mx: f64 = @as(f64, @floatFromInt(srt[measure - 1]));

    const mf: u32 = measure;

    // walk-only, compensated: the ns_handlers accumulation does 2 clock
    // reads per handler call INSIDE the walk window — subtract that bias.
    const handlers_total = S.enters + S.exits;
    const clock_bias_ns: u64 = cal * 2 * handlers_total;
    const ns_walk_only = S.ns_walk -| S.ns_handlers -| @min(clock_bias_ns, S.ns_walk);

    // v31: solo + merged paths both feed the totals (a cart can mix them;
    // the yardstick is one merged pass, the mutation cart is legacy)
    const walks_total = S.walks + S.m_walks;
    const cand_total = S.candidates + S.m_candidates;

    std.debug.print("\n== probe_pair: {s} (fill {d} + measure {d} frames) ==\n", .{ args[1], fill, measure });
    std.debug.print("frame:   mean {d:>9.2} us | med {d:>9.2} | p95 {d:>9.2} | max {d:>9.2} | {d:>6.1}% of 60Hz\n",
        .{ mean / 1000.0, med / 1000.0, p95 / 1000.0, mx / 1000.0, (mean / 16666.7) * 100.0 });
    std.debug.print("spatial volumes (per frame):\n", .{});
    std.debug.print("  scans {d:>10.1} | build_steps {d:>10.1} | walks {d:>10.1}\n",
        .{ perFrame(S.scans, mf), perFrame(S.build_steps, mf), perFrame(walks_total, mf) });
    std.debug.print("  cand/A {d:>6.2} | live/A {d:>6.2} | touches/A {d:>6.2} | touchingA {d:>8.1}\n",
        .{ ratio(cand_total, walks_total), ratio(S.live_tests, walks_total),
           ratio(S.touches, walks_total), perFrame(S.touching_a, mf) });
    std.debug.print("  enters/frame {d:>9.1} | exits/frame {d:>9.1} | handlers/frame {d:>9.1}\n",
        .{ perFrame(S.enters, mf), perFrame(S.exits, mf), perFrame(S.enters + S.exits, mf) });
    std.debug.print("  v31 merged: passes {d:>6.1}/f | rows {d:>7.1}/f | tight-drops {d:>8.1}/f\n",
        .{ perFrame(S.m_passes, mf), perFrame(S.m_rows, mf), perFrame(S.m_drops, mf) });
    std.debug.print("spatial time split (per frame):\n", .{});
    std.debug.print("  build {d:>9.2} us | walk+handlers {d:>9.2} us | handlers-only {d:>9.2} us | walk-only* {d:>9.2} us\n",
        .{ perFrame(S.ns_build, mf) / 1000.0, perFrame(S.ns_walk, mf) / 1000.0,
           perFrame(S.ns_handlers, mf) / 1000.0, perFrame(ns_walk_only, mf) / 1000.0 });
    std.debug.print("  (*walk-only compensates {d} ns clock-read bias; cal {d} ns/read)\n", .{ clock_bias_ns, cal });
    const residue = sum -| S.ns_build -| S.ns_walk;
    std.debug.print("  residue (movement+draw+engine) {d:>9.2} us | scan share {d:>5.1}%\n",
        .{ perFrame(residue, mf) / 1000.0, ((@as(f64, @floatFromInt(S.ns_build + S.ns_walk)) / @as(f64, @floatFromInt(sum))) * 100.0) });
    std.debug.print("per-unit costs:\n", .{});
    std.debug.print("  {d:>6.1} ns/walk | {d:>6.1} ns/candidate | {d:>6.1} ns/handler-call | {d:>6.1} ns/build-step\n",
        .{ ratio(ns_walk_only, walks_total), ratio(ns_walk_only, cand_total),
           ratio(S.ns_handlers, S.enters + S.exits), ratio(S.ns_build, S.build_steps) });
}
