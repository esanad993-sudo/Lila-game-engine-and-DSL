//! dirty_probe.zig — v25 diagnostic: dirty-page churn per frame for a cart.
//! The number that drives the incremental chain hash's cost (and the first
//! thing to look at when profiling tick/hash split at any profile size).
//!
//! Usage (from runtime/):
//!   zig run src/dirty_probe.zig -- <game.libyte>

const std = @import("std");
const c = @import("core.zig");
const tt = @import("timetravel.zig");
const engine = @import("engine.zig");
const audio = @import("audio.zig");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const alloc = init.arena.allocator();
    const args = try init.minimal.args.toSlice(alloc);
    if (args.len < 2) {
        std.debug.print("usage: dirty_probe <game.libyte>\n", .{});
        return error.Usage;
    }
    var dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
    const buf = try alloc.alloc(u8, 64 * 1024 * 1024);
    const blob = try dir.readFile(io, args[1], buf);
    var sink: [735]i16 = undefined;
    if (engine.init(blob) != 0) return error.Init;
    var f: u32 = 0;
    while (f < 30) : (f += 1) {
        engine.frame();
        _ = audio.pull(&sink);
        _ = tt.stateHash(f); // settle
    }
    // one representative settled frame: count what the next tick dirtied
    engine.frame();
    _ = audio.pull(&sink);
    const d = c.dirtyPageCount();
    std.debug.print("cart={s} dirty_pages_per_frame={d} / {d} ({d:.1}% of pages)\n", .{ args[1], d, c.HASH_PAGES, @as(f64, @floatFromInt(d)) * 100.0 / @as(f64, @floatFromInt(c.HASH_PAGES)) });
}
