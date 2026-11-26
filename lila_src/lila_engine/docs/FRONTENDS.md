# FRONTENDS — Many Frontends, One IR, One Compiler (v84)

```text
  .lila ──(lexer/parser)────────────────▶ ast::Program ─┐
                                                        ├─▶ checker::check ─▶ synth/codegen
  .ts  ──(oxc in prod, host_parse here)─▶               │
  .cs  ──(Roslyn in prod, host_parse here)── LilaFrontIr ──(lower.rs)─┘
```

A TypeScript or C# developer never writes `.lila` text. Each host-language
frontend is a small, standalone pass that parses its NATIVE syntax and
lowers it into **one shared Rust data structure, `LilaFrontIr`**
(`compiler/src/front/ir.rs`), which sits right above `checker::check`.
There is no per-language code generator, no ".lila text emitter" step in
the build path, and no drift between languages: the four mapping LAWS are
shared tables, the IR is shared, the rest of the compiler is shared.

## The CLI doors

```
lilac front  game.ts [--emit-lila [out]]   # adapter + laws + pretty-print
lilac build  game.ts                       # -> game.libyte (same pipeline as .lila)
lilac build  Game.cs                       # -> Game.libyte
lilac render game.ts -o dir                # the v2 render synthesis reads the
                                           # frontend's render_spec
lilac watch  game.ts                       # host files re-lower on every tick
lilac aot   game.cs                        # C/LLVM lowering from a host source
```

`demo/front/game.ts` and `demo/front/Game.cs` are the proof carts — the
same game as `demo/render_world.lila`, authored in each language.

## Native error diagnostics

`LilaFrontIr` carries the original host `(file, line, col)` on EVERY
node. The lowering (`front/lower.rs`) emits one statement per line and
attaches a **host line map** to the spliced `Source`, so when the
checker, the draw-safety fixpoint, or the arena spawn-budget proof
rejects something, `diag::render_with_files` points at the exact line of
the developer's `.ts`/`.cs` file:

```
$ lilac build bad2.ts
error: bad2.ts:4:3: unknown variable 'typoed'
   3 | function update() {
   4 |   hits = typoed;
   4 |   ^
```

Law rejections are batched, rustc-style, each with a guided `note`:

```
$ lilac build bad1.ts
error: error[law-2/numbers]: Math.random: Math.random is a host RNG — non-deterministic by construction
  --> bad1.ts:3:15
   note: use Lila.rand() — the engine's seeded, snapshot/rewind-safe LCG register
error[law-2/numbers]: non-deterministic host API: wall-clock time — deterministic replay is impossible
  --> bad1.ts:4:11
   note: schedule from the frame counter `t` (a global you own)
```

## The 4 Universal Mapping Laws

How any mainstream language fits LILA. Each law has a loud rejection rule
— violations never silently degrade.

| Concept | Host construct (C# / TS) | LilaFrontIr target | Loud rejection if violated |
| --- | --- | --- | --- |
| **LAW 1 State & Entities** | `struct Enemy { fixed x; u8 hp; }` / `interface Enemy { x: fixed; hp: u8; }` | `EntityDecl` + `FieldDecl` (mangled + display names) | reference types: `class`, `string`, `object`, closures, `null`, module-level `let` |
| **LAW 2 Numbers** | `fixed`/`fp`/`number`/`float` → Q24.8; `double` → f64; `byte`..`ushort` → u8..u16; `long` → i64 | `Ty::Fixed/F64/U/S/I64` | `int`/`uint` don't fit (narrow ints cap at 16 bits — guidance offers u16/s16 or i64/u64); implicit fixed→int narrowing; wall-clock / RNG / I/O APIs (`DateTime`, `Date`, `Random`, `console`, `fetch`, …) |
| **LAY 3 Collections** | `FixedArray<T, N>`, `Pool<T, N>` (`Lila.pool` / `[LilaPool]`), `RingQueue<T, N>`, `LilaStack<T, N>` | `arr`, `pool`, `queue`, `stack` | `new List<T>()`, `new Dictionary<,>`, array literals, any `new X(...)` heap allocation |
| **LAW 4 Systems & Loops** | `Update(ref Enemy e)` / `Update()` / `Draw(in Enemy e)` / `Draw()` / `Init()`; `function update(e: Enemy)` | `FnKind::{UpdateEnt, Update0, DrawEnt, Draw0, Init}` | state writes inside `Draw*` (spawn/kill/push/field/global writes); non-canonical for-loop shapes |

### Deterministic math & RNG (LAW 2's table, `front/math_map.rs`)

| Host call | LILA intrinsic | note |
| --- | --- | --- |
| `Math.Sin` / `Math.sin` | `sin` | LUT, bit-exact Q24.8 (takes `ang` — wrap with `Lila.ang(x)`) |
| `Math.Cos` | `cos` | LUT |
| `Math.Abs` | `abs` | |
| `Math.Min` / `Max` | `min` / `max` | |
| `Math.Floor` / `Ceiling` / `Round` | `floor` / `ceil` / `round` | |
| `Math.Sqrt` / `Pow` / … | BLOCKED | no Tier-0 intrinsic — guidance suggests rationalizing / LUTs |
| `Math.random` / `Random` / `DateTime` / `Date` / `console` / `fetch` / … | BLOCKED | determinism is a compile-time property |

Unknown `Math` members are rejected as *untracked host math* — never
silently dropped.

### Global field uniqueness (LAW 1's hard edge, `front/mangle.rs`)

C# and TS allow two types to both have a field named `hp`. When fields
collide across entities/pools, the adapter name-mangles to
`TypeName__field` (`Enemy__hp`, `Player__hp`) — exactly like synth.rs
already flattens dotted struct fields — while `FieldDecl` keeps the
**display** name, so diagnostics and `LilaInterop.h/.cs` never leak the
`__` mangling. Unique field names keep their spelling (zero noise).

## The render world spec (one synthesis, any language)

`LilaFrontIr` carries `render_spec: Option<RenderWorldSpec>` (the
opt_render v2 surface). Populate it from either language and
`render_analyze.rs` reads it identically to a `.lila` `world { }` block —
one structural hash, one synthesized renderer:

```ts
// TypeScript — config calls
Lila.world({ space: "iso_2_5d", camera: "fixed_angle", angle: 35, bounds: [128, 96, 24] });
Lila.entities({ terrain: ["static_grid", 2048], actors: ["dynamic_sprites", 64] });
Lila.lighting({ sun: [-4, -8, -3, "soft_penumbra"], lamps: 4 });
Lila.style({ name: "w3", light: [0.30, 0.62, 0.85], sun: [1, 2, 1], fog: [0x8090A8, 4.0, 16.0], quantize: 24 });
Lila.render({ prims: [["sphere", "orbs", 64], ["capsule", "beams", 16]], style: "w3", maxPrims: 224, tile: 32 });
```

```csharp
// C# — attributes
[LilaWorld(Space = "iso_2_5d", Camera = "fixed_angle", Angle = 35, Bounds = "128 96 24")]
[LilaLayer(Name = "terrain", Kind = "static_grid", Max = 2048)]
[LilaLighting(Sun = "-4 -8 -3 soft_penumbra", Lamps = 4)]
[LilaStyle(Name = "w3", Cel = "0.30 0.62 0.85", Sun = "1 2 1", Quantize = 24)]
[LilaRender(Prims = "sphere orbs 64; capsule beams 16;", Style = "w3", MaxPrims = 224, Tile = 32)]
```

## The runtime API surface (host side)

| LILA | TypeScript | C# |
| --- | --- | --- |
| `spawn Orb { x: 1.0 }` | `Lila.spawn(Orb, { x: 1.0 })` | `Lila.Spawn(new Orb { x = 1.0 })` |
| `kill(e)` | `Lila.kill(e)` | `Lila.Kill(e)` |
| `drawq(#orbs, …)` | `Lila.drawq("orbs", …)` | `Lila.Drawq("orbs", …)` |
| `draw_text(#hud, …)` | `Lila.text("hud", …)` | `Lila.Text("hud", …)` |
| `draw_num(v, …)` | `Lila.num(v, …)` | `Lila.Num(v, …)` |
| `key(#left)` | `Lila.key("left")` | `Lila.Key("left")` |
| `count(Orb)` / `rand()` / `anim(#bob, t)` / `ang(x)` | `Lila.count(Orb)` / `Lila.rand()` / `Lila.anim("bob", t)` / `Lila.ang(x)` | `Lila.Count(Orb)` / `Lila.Rand()` / `Lila.Anim("bob", t)` |
| `for (o: Orb) { }` | `for (const o of Lila.all(Orb)) { }` | `foreach (var o in Lila.All<Orb>()) { }` |
| `for (i: 0..4) { }` | `for (let i = 0; i < 4; i++) { }` | `for (u8 i = 0; i < 4; i++) { }` |
| `push Trail { x: 1.0 }` / `remove(t)` | `Lila.push(Trail, { x: 1.0 })` / `Lila.remove(t)` | `Lila.Push(new Trail { x = 1.0 })` / `Lila.Remove(t)` |
| `pool Trail (256) { … }` | `interface Trail { … }` + `Lila.pool(Trail, 256)` | `[LilaPool(Capacity = 256)] public struct Trail { … }` |
| `queue Q (64)` / `stack S (64)` | `Lila.queue("Q", 64)` / `Lila.stack("S", 64)` | `public static RingQueue<u8, 64> Q;` / `LilaStack<u8, 64> S;` |
| globals | `Lila.global({ t: ["u16", 0], aim: ["fixed", 48.0] })` | `public static class G { public static u16 t = 0; … }` |
| text/anim atoms | `Lila.textSource("hud", "WORLD")` / `Lila.animSource("bob", [[0,0],[32,20]])` | `[LilaText(Name="hud", Value="WORLD")]` |

`Math.*` maps through the LAW-2 table above; user helper functions map
1:1 (name kept, casing kept).

## `--emit-lila` (the debugging tool)

```
$ lilac front demo/front/game.ts --emit-lila
```

prints EXACTLY what the compiler consumes — the lowering runs the emitted
text through the production `.lila` parser, so the pretty-printer and the
build can never disagree. The output carries the host line map (one
statement per line), and the `Orb__x`-style spellings show where the
global-uniqueness law mangled colliding fields.

## Architecture notes & honest limits (v84)

* **The adapter parser here is a hand-written deterministic-subset core**
  (`front/host_parse.rs`, ~2.5k lines incl. tests). In production the
  native parsers replace it — oxc for TypeScript, Roslyn for C# — while
  the LAWS, the IR emission, and everything downstream stay identical.
  The span discipline is the contract both must honor.
* **The lowering is a text round-trip through the real parser** (by
  design — see `front/lower.rs`). A direct in-memory `Program`
  constructor is a later optimization; the contract is that `--emit-lila`
  output stays identical to what the compiler consumes.
* **Compound assignments expand** (`e.x += 1` → `e.x = e.x + 1`) — the
  targets in the subset are idents/fields, so the double spelling is
  side-effect-free. Index targets with call-bearing indices are not in
  the subset.
* **Column precision on checker errors is best-effort** (the file:line is
  exact; the caret column is the emitted column).
* Not yet in the subset: `switch` (use if/else chains), structs nested in
  globals, sprites/music/sfx authoring from host languages (declare those
  in a small companion `.lila` or via forge), `dict` from host languages.
