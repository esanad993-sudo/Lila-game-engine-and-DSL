//! lir_to_liz.zig — re-encode a raw LIR movie into its entropy-coded LIZ1
//! companion (v25 maintenance tool).
//!
//! WHY THIS EXISTS: a .lir1z's masks replay forever (the codec is
//! version-neutral on the mask stream), but its header's final_hash was
//! recorded with the chain definition of the engine generation that wrote
//! it. When an on-disk movie pairs with a cart that has since evolved (the
//! recorded timeline no longer reproduces), the artifact pair goes stale —
//! re-record the .lir with the current runner, then run THIS tool to
//! regenerate the .lir1z companion with the current chain hash. Same
//! remedy the Task-5 seal used for stale cart binaries: refresh the
//! artifact from current sources, document the cause.
//!
//! Usage (from runtime/, next to mini_z.zig — the module root constraint
//! keeps this inside src/):
//!   zig run src/lir_to_liz.zig -- <in.lir> <out.lir1z>
//!
//! Reads any LIR layout (LIR1 legacy | LIR2 versioned v1..v3), extracts the
//! input masks, takes the LAST frame's state hash as final_hash, and writes
//! a current-version LIZ1 (v2 = Merkle chain hash).

const std = @import("std");
const codec = @import("movie_codec.zig");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const alloc = init.arena.allocator();
    const args = try init.minimal.args.toSlice(alloc);
    if (args.len != 3) {
        std.debug.print("usage: lir_to_liz <in.lir> <out.lir1z>\n", .{});
        return error.Usage;
    }
    const in_path = args[1];
    const out_path = args[2];
    var dir = try std.Io.Dir.cwd().openDir(io, ".", .{});

    const mov_buf = try alloc.alloc(u8, 64 * 1024 * 1024);
    const mov = try dir.readFile(io, in_path, mov_buf);
    if (mov.len < 8) return error.NotALirMovie;

    var n: u32 = 0;
    var base: usize = 0;
    if (std.mem.eql(u8, mov[0..4], "LIR1")) {
        n = std.mem.readInt(u32, mov[4..8], .little);
        base = 8;
    } else if (std.mem.eql(u8, mov[0..4], "LIR2")) {
        if (mov.len < 12) return error.Truncated;
        const ver = std.mem.readInt(u32, mov[4..8], .little);
        if (ver == 0 or ver > 3) return error.BadVersion;
        n = std.mem.readInt(u32, mov[8..12], .little);
        base = 12;
    } else return error.NotALirMovie;
    if (mov.len < base + @as(usize, n) * 12) return error.Truncated;

    const masks = try alloc.alloc(u32, n);
    var final_hash: u64 = 0;
    var f: usize = 0;
    while (f < n) : (f += 1) {
        const off = base + f * 12;
        masks[f] = std.mem.readInt(u32, mov[off..][0..4], .little);
        final_hash = std.mem.readInt(u64, mov[off + 4 ..][0..8], .little);
    }

    const enc = try codec.encode(alloc, masks, final_hash);
    try dir.writeFile(io, .{ .sub_path = out_path, .data = enc.data });
    std.debug.print("lir_to_liz: {s} ({d} frames) -> {s} ({d}B, LIZ1 v{d}, chain hash {x:0>16})\n", .{
        in_path, n, out_path, enc.data.len, codec.VERSION, final_hash,
    });
}
