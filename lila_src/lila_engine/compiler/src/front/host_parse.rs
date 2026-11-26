//! front/host_parse.rs — the deterministic-subset host adapters.
//!
//! THE ADAPTER SHAPE (one thin pass per language, docs/FRONTENDS.md):
//! each adapter validates the deterministic subset of its native syntax
//! and emits LilaFrontIr with original source spans attached to every
//! node. In production the native parsers (oxc for TypeScript, Roslyn for
//! C#) replace this hand-written recursive-descent core — the FOUR MAPPING
//! LAWS and the IR emission are IDENTICAL either way, because the laws
//! live in the shared tables (math_map.rs, the dialect flags below), not
//! in the parser.
//!
//! THE 4 UNIVERSAL MAPPING LAWS (how any language fits LILA):
//!
//!  LAW 1  State & Entities   struct/interface of scalar fields -> EntityDecl
//!         + FieldDecl (globally disambiguated). Reference types (class,
//!         string, object, closures) are REJECTED with a guided error.
//!  LAW 2  Numbers            fixed/fp/number/float -> Q24.8; double -> f64;
//!         byte..ushort -> u8..u16; long -> i64. int/uint are REJECTED
//!         (the engine's narrow ints cap at 16 bits — guidance suggests
//!         s16/u16 or i64/u64). Host Math.* maps onto deterministic
//!         intrinsics; wall-clock / RNG / I/O APIs are BLOCKED at compile
//!         time.
//!  LAW 3  Collections        FixedArray<T,N> -> arr, Pool<T,N> -> pool,
//!         RingQueue<T,N> -> queue, LilaStack<T,N> -> stack. new List<T>(),
//!         dynamic push, malloc/new are REJECTED.
//!  LAW 4  Systems & Loops    Update(ref T)/Update() -> UpdateEnt/Update0,
//!         Draw(in T)/Draw() -> DrawEnt/Draw0, Init() -> Init. Draw* purity
//!         (no state writes) is enforced.

use crate::front::host_lex::{HostLexer, LexTok, Tok};
use crate::front::ir::*;
use crate::front::math_map;

// ============================================================================
// config values (TS object literals + C# attribute arguments, one shape)
// ============================================================================

#[derive(Debug, Clone)]
pub enum Val {
    Str(String),
    Int(String),
    Float(String),
    Bool(bool),
    Ident(String),
    Arr(Vec<Val>),
    Obj(Vec<(String, Val)>),
}

impl Val {
    fn as_str(&self) -> Option<&str> {
        match self {
            Val::Str(s) => Some(s),
            _ => None,
        }
    }
    fn as_i64(&self) -> Option<i64> {
        match self {
            Val::Int(t) => parse_int_text(t),
            _ => None,
        }
    }
    fn as_f64(&self) -> Option<f64> {
        match self {
            Val::Float(t) => t.parse().ok(),
            Val::Int(t) => parse_int_text(t).map(|i| i as f64),
            _ => None,
        }
    }
    fn as_arr(&self) -> Option<&[Val]> {
        match self {
            Val::Arr(v) => Some(v),
            _ => None,
        }
    }
}

fn parse_int_text(t: &str) -> Option<i64> {
    if let Some(hex) = t.strip_prefix("0x").or_else(|| t.strip_prefix("0X")) {
        i64::from_str_radix(hex, 16).ok()
    } else {
        t.parse().ok()
    }
}

/// Type resolution outcome (the LAW 2 vocabulary + collections + rejects).
enum TypeSpec {
    Ty(FieldTy),
    /// an identifier that names an entity/pool (params only)
    EntityRef(String),
    FixedArray(FieldTy, u32),
    /// a channel-typed global field (C# `RingQueue<u8, 64> q;`)
    Chan { cap: u32, is_queue: bool },
}

// ============================================================================
// the parser
// ============================================================================

struct P {
    lang: HostLang,
    toks: Vec<LexTok>,
    pos: usize,
    /// pending C# attributes (`[LilaPool(...)]`), applied to the next struct
    pending_pool: Option<(u32, Span)>,
    /// TS `Lila.pool(Trail, N)` refs, resolved at finalize
    pool_refs: Vec<(String, u32, Span)>,

    game: Option<GameSpec>,
    globals: Vec<FieldIr>,
    entities: Vec<EntityIr>,
    chans: Vec<ChanIr>,
    fns: Vec<FnIr>,
    rs: RenderWorldSpec,
    viol: Vec<FrontDiag>,
}

pub fn parse_host(lang: HostLang, path: &str, text: &str) -> Result<LilaFrontIr, String> {
    let toks = HostLexer::tokenize(text);
    let mut p = P {
        lang,
        toks,
        pos: 0,
        pending_pool: None,
        pool_refs: Vec::new(),
        game: None,
        globals: Vec::new(),
        entities: Vec::new(),
        chans: Vec::new(),
        fns: Vec::new(),
        rs: RenderWorldSpec::default(),
        viol: Vec::new(),
    };
    p.parse_top()?;
    p.finalize_pools();

    let files = vec![HostFile { path: path.to_string(), text: text.to_string() }];
    if !p.viol.is_empty() {
        return Err(render_diags(&files, &p.viol));
    }
    let render_spec = if p.rs.world.is_some()
        || !p.rs.layers.is_empty()
        || p.rs.lighting.is_some()
        || p.rs.style.is_some()
        || p.rs.render.is_some()
        || !p.rs.keys.is_empty()
    {
        Some(p.rs)
    } else {
        None
    };
    Ok(LilaFrontIr {
        lang: Some(lang),
        files,
        game: p.game,
        globals: p.globals,
        entities: p.entities,
        chans: p.chans,
        fns: p.fns,
        render_spec,
    })
}

impl P {
    // ---------------- token plumbing ----------------

    fn sp(&self) -> Span {
        match self.toks.get(self.pos) {
            Some(t) => Span { file: 0, line: t.line, col: t.col },
            None => Span::default(),
        }
    }

    fn peek(&self) -> &Tok {
        &self.toks[self.pos.min(self.toks.len() - 1)].tok
    }

    fn bump(&mut self) -> Tok {
        let t = self.toks[self.pos.min(self.toks.len() - 1)].tok.clone();
        if self.pos < self.toks.len() - 1 {
            self.pos += 1;
        }
        t
    }

    fn at_punct(&self, p: &str) -> bool {
        matches!(self.peek(), Tok::Punct(q) if *q == p)
    }

    fn eat_punct(&mut self, p: &str) -> bool {
        if self.at_punct(p) {
            self.bump();
            true
        } else {
            false
        }
    }

    fn expect_punct(&mut self, p: &str) -> Result<(), String> {
        if self.eat_punct(p) {
            Ok(())
        } else {
            Err(self.hard(&format!("expected '{}', found {:?}", p, self.peek())))
        }
    }

    fn at_kw(&self, k: &str) -> bool {
        matches!(self.peek(), Tok::Ident(s) if s == k)
    }

    fn eat_kw(&mut self, k: &str) -> bool {
        if self.at_kw(k) {
            self.bump();
            true
        } else {
            false
        }
    }

    fn eat_any_kw(&mut self, ks: &[&str]) -> bool {
        ks.iter().any(|k| self.eat_kw(k))
    }

    fn ident(&mut self) -> Option<String> {
        if let Tok::Ident(s) = self.peek().clone() {
            self.bump();
            Some(s)
        } else {
            None
        }
    }

    fn expect_ident(&mut self) -> Result<String, String> {
        self.ident().ok_or_else(|| self.hard(&format!("expected identifier, found {:?}", self.peek())))
    }

    fn hard(&self, msg: &str) -> String {
        let sp = self.sp();
        format!("syntax error at {}:{}: {}", sp.line, sp.col, msg)
    }

    fn vi(&mut self, span: Span, code: DiagCode, msg: &str, hint: &str) {
        self.viol.push(FrontDiag { span, code, msg: msg.to_string(), hint: hint.to_string() });
    }

    /// skip forward until the statement terminator (recovery after a
    /// violation, so one report carries every law breach in the file)
    fn skip_stmt(&mut self) {
        let mut depth = 0usize;
        loop {
            match self.peek() {
                Tok::Eof => return,
                Tok::Punct(";") if depth == 0 => {
                    self.bump();
                    return;
                }
                Tok::Punct("{") => {
                    depth += 1;
                    self.bump();
                }
                Tok::Punct("}") => {
                    if depth == 0 {
                        return;
                    }
                    depth -= 1;
                    self.bump();
                    if depth == 0 {
                        return;
                    }
                }
                _ => {
                    self.bump();
                }
            }
        }
    }

    /// Skip a balanced `{ ... }` block (recovery for rejected decls).
    fn skip_braces(&mut self) {
        if !self.eat_punct("{") {
            self.skip_stmt();
            return;
        }
        let mut depth = 1usize;
        while depth > 0 {
            match self.peek() {
                Tok::Eof => return,
                Tok::Punct("{") => {
                    depth += 1;
                    self.bump();
                }
                Tok::Punct("}") => {
                    depth -= 1;
                    self.bump();
                }
                _ => {
                    self.bump();
                }
            }
        }
    }

    fn skip_generics(&mut self) {
        if self.eat_punct("<") {
            let mut depth = 1;
            while depth > 0 {
                match self.peek() {
                    Tok::Eof => return,
                    Tok::Punct("<") => {
                        depth += 1;
                        self.bump();
                    }
                    Tok::Punct(">") => {
                        depth -= 1;
                        self.bump();
                    }
                    _ => {
                        self.bump();
                    }
                }
            }
        }
    }

    // ---------------- top level ----------------

    fn parse_top(&mut self) -> Result<(), String> {
        loop {
            match self.peek().clone() {
                Tok::Eof => return Ok(()),
                Tok::Punct(";") => {
                    self.bump();
                }
                // C# / TS header noise we skip silently
                Tok::Ident(k) if k == "using" || k == "import" => {
                    self.skip_stmt();
                }
                Tok::Ident(k) if k == "export" => {
                    self.bump(); // `export function ...` — the export is host-only
                }
                Tok::Ident(k) if k == "namespace" && self.lang == HostLang::CSharp => {
                    // a C# namespace wrapper is transparent — parse inside
                    while !self.at_punct("{") && !matches!(self.peek(), Tok::Eof) {
                        self.bump();
                    }
                    self.skip_braces();
                }
                Tok::Ident(k) if k == "namespace" || k == "module" => {
                    let sp = self.sp();
                    self.vi(
                        sp,
                        DiagCode::FrontSyntax,
                        "TS `namespace`/`module` blocks are not in the deterministic subset",
                        "one flat module per file — qualify names in the identifiers themselves",
                    );
                    self.skip_braces();
                }
                Tok::Ident(k) if k == "class" => {
                    let sp = self.sp();
                    self.vi(
                        sp,
                        DiagCode::Law1State,
                        "`class` declares a reference type — reference semantics are outside LILA's deterministic state model",
                        "declare a `struct` of scalar fields (C#) or an `interface` of scalar fields (TS) — value semantics, zero heap",
                    );
                    self.skip_braces();
                }
                Tok::Ident(k) if k == "interface" && self.lang == HostLang::TypeScript => {
                    self.parse_interface()?;
                }
                Tok::Ident(k) if k == "function" && self.lang == HostLang::TypeScript => {
                    self.parse_function()?;
                }
                Tok::Ident(k) if k == "let" || k == "const" => {
                    let sp = self.sp();
                    self.vi(
                        sp,
                        DiagCode::Law1State,
                        "module-level state — LILA state lives in declared globals, not host module variables",
                        "move it into `Lila.global({ name: \"u16\" })` (TS) or a static class field (C#)",
                    );
                    self.skip_stmt();
                }
                Tok::Ident(k) if k == "var" && self.lang == HostLang::TypeScript => {
                    let sp = self.sp();
                    self.vi(
                        sp,
                        DiagCode::Law1State,
                        "module-level state — LILA state lives in declared globals, not host module variables",
                        "move it into `Lila.global({ name: \"u16\" })` (TS) or a static class field (C#)",
                    );
                    self.skip_stmt();
                }
                Tok::Ident(k) if k == "type" || k == "enum" => {
                    let sp = self.sp();
                    self.vi(
                        sp,
                        DiagCode::FrontSyntax,
                        &format!("`{}` declarations are not in the deterministic subset", k),
                        "spell the field set directly — the interface IS the type",
                    );
                    self.skip_stmt();
                }
                Tok::Ident(k) if k == "Lila" => {
                    self.parse_lila_config_stmt()?;
                }
                // C# modifiers ahead of struct/class
                Tok::Ident(k) if k == "public" || k == "internal" || k == "partial" || k == "abstract" || k == "sealed" => {
                    self.bump();
                }
                Tok::Ident(k) if k == "static" => {
                    self.bump();
                    if self.lang == HostLang::CSharp && self.at_kw("class") {
                        self.parse_cs_static_class()?;
                    }
                }
                Tok::Ident(k) if k == "struct" && self.lang == HostLang::CSharp => {
                    self.parse_cs_struct()?;
                }
                Tok::Punct("[") => {
                    self.parse_cs_attribute()?;
                }
                other => {
                    return Err(self.hard(&format!(
                        "not in the deterministic subset: {:?} (see docs/FRONTENDS.md)",
                        other
                    )));
                }
            }
        }
    }

    // ---------------- C# attributes ----------------

    fn parse_cs_attribute(&mut self) -> Result<(), String> {
        let sp = self.sp();
        self.expect_punct("[")?;
        let mut attrs: Vec<(String, Vec<(String, Val)>)> = Vec::new();
        while !self.at_punct("]") {
            let mut name = self.expect_ident()?;
            // `[assembly: ...]` / `[module: ...]` target prefixes
            if self.eat_punct(":") {
                name = self.expect_ident()?;
            }
            let mut args: Vec<(String, Val)> = Vec::new();
            if self.eat_punct("(") {
                while !self.at_punct(")") {
                    let key = self.expect_ident()?;
                    self.expect_punct("=")?;
                    let v = self.parse_val()?;
                    args.push((key, v));
                    if !self.eat_punct(",") {
                        break;
                    }
                }
                self.expect_punct(")")?;
            }
            attrs.push((name, args));
            if !self.eat_punct(",") {
                break;
            }
        }
        self.expect_punct("]")?;
        for (name, args) in attrs {
            self.apply_attr(&name, &args, sp);
        }
        Ok(())
    }

    fn apply_attr(&mut self, name: &str, args: &[(String, Val)], sp: Span) {
        match name {
            "LilaGame" => self.apply_game_cfg(args, sp),
            "LilaWorld" => self.apply_world_cfg(args, sp),
            "LilaLayer" => self.apply_layer_cfg(args, sp),
            "LilaLighting" => self.apply_lighting_cfg(args, sp),
            "LilaStyle" => self.apply_style_cfg(args, sp),
            "LilaRender" => self.apply_render_cfg(args, sp),
            "LilaText" => {
                // [LilaText(Name = "hud", Value = "WORLD")] — a text atom
                let get = |k: &str| args.iter().find(|(key, _)| key.eq_ignore_ascii_case(k)).map(|(_, v)| v);
                if let (Some(n), Some(v)) = (
                    get("name").and_then(|v| v.as_str()),
                    get("value").and_then(|v| v.as_str()),
                ) {
                    self.rs.texts.push((n.to_string(), v.to_string()));
                }
            }
            "LilaPool" => {
                let cap = args
                    .iter()
                    .find(|(k, _)| k.eq_ignore_ascii_case("capacity"))
                    .and_then(|(_, v)| v.as_i64())
                    .unwrap_or(0) as u32;
                self.pending_pool = Some((cap, sp));
            }
            // non-Lila attributes are host metadata — ignored
            _ => {}
        }
    }

    // ---------------- TS interface / C# struct ----------------

    fn parse_interface(&mut self) -> Result<(), String> {
        let sp = self.sp();
        self.bump(); // `interface`
        let name = self.expect_ident()?;
        self.expect_punct("{")?;
        let mut fields = Vec::new();
        while !self.at_punct("}") {
            let fsp = self.sp();
            let fname = self.expect_ident()?;
            self.expect_punct(":")?;
            let (mut f, vi) = self.parse_field_after_name(&fname, fsp, false)?;
            if let Some((code, msg, hint)) = vi {
                self.vi(fsp, code, &msg, &hint);
            }
            if self.eat_punct("=") {
                f.default = self.parse_lit()?;
            }
            self.eat_punct(";");
            fields.push(f);
        }
        self.expect_punct("}")?;
        self.entities.push(EntityIr { name, role: Role::Entity, fields, span: sp });
        Ok(())
    }

    fn parse_cs_struct(&mut self) -> Result<(), String> {
        let sp = self.sp();
        self.bump(); // `struct`
        let name = self.expect_ident()?;
        let mut role = Role::Entity;
        if let Some((cap, asp)) = self.pending_pool.take() {
            if cap == 0 {
                self.vi(asp, DiagCode::Law3Collections, "pool capacity must be >= 1", "pools are fixed-capacity by design");
            }
            role = Role::Pool(cap);
        }
        self.expect_punct("{")?;
        let mut fields = Vec::new();
        while !self.at_punct("}") {
            let fsp = self.sp();
            // modifiers: public/private/internal/static/readonly
            while self.eat_any_kw(&["public", "private", "internal", "static", "readonly", "const"]) {}
            // C# field order: TYPE NAME (the type ident was consumed)
            let tname = self.expect_ident()?;
            let fname = self.expect_ident()?;
            let (mut f, vi) = self.parse_field_after_name_typed(&fname, fsp, &tname, false)?;
            let _ = tname; // the type ident is carried into the typed helper
            if let Some((code, msg, hint)) = vi {
                self.vi(fsp, code, &msg, &hint);
            }
            if self.eat_punct("=") {
                f.default = self.parse_lit()?;
            }
            self.eat_punct(";");
            fields.push(f);
        }
        self.expect_punct("}")?;
        self.entities.push(EntityIr { name, role, fields, span: sp });
        Ok(())
    }

    /// Read a TYPE (LAW 2 vocabulary) after the field name was consumed,
    /// and build the FieldIr. `param_ctx` also accepts entity references.
    /// C# NOTE: the caller reads TYPE before NAME and must pass the type
    /// ident itself — see `parse_cs_field`.
    fn parse_field_after_name(
        &mut self,
        field_name: &str,
        fsp: Span,
        param_ctx: bool,
    ) -> Result<(FieldIr, Option<(DiagCode, String, String)>), String> {
        let tname = self.expect_ident()?;
        self.parse_field_after_name_typed(field_name, fsp, &tname, param_ctx)
    }

    fn parse_field_after_name_typed(
        &mut self,
        field_name: &str,
        fsp: Span,
        tname: &str,
        param_ctx: bool,
    ) -> Result<(FieldIr, Option<(DiagCode, String, String)>), String> {
        let spec = self.resolve_type_name(tname, fsp);
        let vi = self.type_violation(&spec, tname, param_ctx);
        let field = match &spec {
            TypeSpec::Ty(t) => FieldIr::new(field_name, *t, fsp),
            TypeSpec::FixedArray(t, cap) => {
                let mut f = FieldIr::new(field_name, *t, fsp);
                f.arr = Some(*cap);
                f
            }
            TypeSpec::EntityRef(_) | TypeSpec::Chan { .. } => FieldIr::new(field_name, FieldTy::U(32), fsp),
        };
        Ok((field, vi))
    }

    /// Resolve a type identifier (with optional generics) into a TypeSpec.
    fn resolve_type_name(&mut self, tname: &str, sp: Span) -> TypeSpec {
        match tname {
            "fixed" | "fp" | "number" | "float" | "Single" => return TypeSpec::Ty(FieldTy::Fixed),
            "f32" => return TypeSpec::Ty(FieldTy::F32),
            "f64" | "double" | "Double" => return TypeSpec::Ty(FieldTy::F64),
            "bool" | "Boolean" | "boolean" => return TypeSpec::Ty(FieldTy::Bool),
            "ang" => return TypeSpec::Ty(FieldTy::Ang),
            "i64" | "long" | "Int64" => return TypeSpec::Ty(FieldTy::I64),
            "u64" | "ulong" | "UInt64" => return TypeSpec::Ty(FieldTy::U64),
            _ => {}
        }
        if let Some(w) = tname.strip_prefix('u') {
            if let Ok(w) = w.parse::<u8>() {
                if (1..=16).contains(&w) {
                    return TypeSpec::Ty(FieldTy::U(w));
                }
            }
        }
        if let Some(w) = tname.strip_prefix('s') {
            if let Ok(w) = w.parse::<u8>() {
                if (1..=16).contains(&w) {
                    return TypeSpec::Ty(FieldTy::S(w));
                }
            }
        }
        if let Some(w) = tname.strip_prefix('i') {
            if let Ok(w) = w.parse::<u8>() {
                if (1..=16).contains(&w) {
                    return TypeSpec::Ty(FieldTy::S(w));
                }
            }
        }
        match tname {
            "FixedArray" if self.at_punct("<") => {
                let (t, cap) = self.parse_generic_tn();
                return TypeSpec::FixedArray(t, cap);
            }
            "RingQueue" | "LilaQueue" if self.at_punct("<") => {
                let (_, cap) = self.parse_generic_tn();
                return TypeSpec::Chan { cap, is_queue: true };
            }
            "LilaStack" | "RingStack" if self.at_punct("<") => {
                let (_, cap) = self.parse_generic_tn();
                return TypeSpec::Chan { cap, is_queue: false };
            }
            "List" | "Dictionary" | "Map" | "Array" => {
                let hint = match tname {
                    "List" => "use FixedArray<T, N> (fixed capacity) or Lila.pool for dynamic rows",
                    "Dictionary" => "use the engine's deterministic dict: `dict Name (cap)` in .lila",
                    "Map" => "use the engine's deterministic dict",
                    _ => "fixed-capacity arrays are the LILA way: FixedArray<T, N>",
                };
                self.vi(
                    sp,
                    DiagCode::Law3Collections,
                    &format!("`{}<...>` is a heap collection — LILA state is flat and fixed-capacity", tname),
                    hint,
                );
                self.skip_generics();
                return TypeSpec::Ty(FieldTy::U(32));
            }
            "string" | "String" | "object" | "Object" | "dynamic" | "any" | "unknown" => {
                self.vi(
                    sp,
                    DiagCode::Law1State,
                    &format!("`{}` is a reference type — LILA has no runtime strings/boxes", tname),
                    "strings exist only as compile-time atoms: draw_text(#name, ...), key(#name) — data is numbers",
                );
                return TypeSpec::Ty(FieldTy::U(32));
            }
            "int" | "Int32" | "uint" | "UInt32" | "i32" | "u32" => {
                self.vi(
                    sp,
                    DiagCode::Law2Numbers,
                    &format!("`{}` does not fit LILA's narrow-int family (the engine caps narrow ints at 16 bits)", tname),
                    "use u16/s16 for the value, or i64/u64 when the range truly needs 32+ bits",
                );
                return TypeSpec::Ty(FieldTy::U(32));
            }
            _ => {}
        }
        // an identifier: entity reference (param context) or unknown
        TypeSpec::EntityRef(tname.to_string())
    }

    fn type_violation(
        &self,
        spec: &TypeSpec,
        tname: &str,
        param_ctx: bool,
    ) -> Option<(DiagCode, String, String)> {
        match spec {
            TypeSpec::EntityRef(_) if !param_ctx => Some((
                DiagCode::FrontSyntax,
                format!("`{}` is not a LILA scalar field type", tname),
                "fields are fixed/f32/f64/u1..u16/s1..s16/i64/u64/bool/ang (+ FixedArray<T, N>)".into(),
            )),
            TypeSpec::Chan { .. } => Some((
                DiagCode::Law3Collections,
                "channels are game-wide declarations, not per-entity fields".into(),
                "declare the queue/stack at module level: Lila.queue(name, cap) / a static RingQueue field".into(),
            )),
            _ => None,
        }
    }

    /// Parse `<T, N>` generic args (FixedArray<fixed, 16> etc.).
    fn parse_generic_tn(&mut self) -> (FieldTy, u32) {
        let _ = self.expect_punct("<");
        let tname = self.ident().unwrap_or_default();
        let t = match tname.as_str() {
            "fixed" | "fp" | "number" | "float" => FieldTy::Fixed,
            "f32" => FieldTy::F32,
            "f64" | "double" => FieldTy::F64,
            "bool" => FieldTy::Bool,
            "ang" => FieldTy::Ang,
            "i64" | "long" => FieldTy::I64,
            "u64" | "ulong" => FieldTy::U64,
            other => {
                let w = other.trim_start_matches(['u', 's', 'i']).parse::<u8>().unwrap_or(32);
                if other.starts_with('u') {
                    FieldTy::U(w.min(16))
                } else {
                    FieldTy::S(w.min(16))
                }
            }
        };
        self.eat_punct(",");
        let cap = match self.peek().clone() {
            Tok::Int(s) => {
                self.bump();
                parse_int_text(&s).unwrap_or(0) as u32
            }
            _ => {
                self.bump();
                0
            }
        };
        self.eat_punct(">");
        (t, cap)
    }

    // ---------------- functions ----------------

    fn parse_function(&mut self) -> Result<(), String> {
        let sp = self.sp();
        self.bump(); // `function`
        let name = self.expect_ident()?;
        self.expect_punct("(")?;
        let params = self.parse_params_ts()?;
        self.expect_punct(")")?;
        // optional return annotation — accepted, ignored (inferred .lila-side)
        if self.eat_punct(":") {
            let _ = self.ident().ok_or_else(|| self.hard("expected return type"))?;
        }
        let body = self.parse_block()?;
        self.push_fn(name, params, body, sp);
        Ok(())
    }

    fn parse_params_ts(&mut self) -> Result<Vec<ParamIr>, String> {
        let mut params = Vec::new();
        while !self.at_punct(")") {
            let psp = self.sp();
            let pname = self.expect_ident()?;
            self.expect_punct(":")?;
            let tname = self.expect_ident()?;
            let spec = self.resolve_type_name(&tname, psp);
            let ty = match &spec {
                TypeSpec::Ty(t) => ParamTy::Scalar(*t),
                TypeSpec::EntityRef(n) => ParamTy::Entity(n.clone()),
                _ => {
                    self.vi(
                        psp,
                        DiagCode::FrontSyntax,
                        &format!("parameter type `{}` is not scalar nor an entity", tname),
                        "params are entity references or LILA scalar types",
                    );
                    ParamTy::Scalar(FieldTy::Fixed)
                }
            };
            params.push(ParamIr { name: pname, ty, span: psp });
            if !self.eat_punct(",") {
                break;
            }
        }
        Ok(params)
    }

    /// C# `static void Update(ref Enemy e)` / `static u8 helper(fixed a)`.
    fn parse_cs_method(&mut self) -> Result<(), String> {
        let sp = self.sp();
        let ret = self.expect_ident()?;
        if ret != "void" {
            let rspec = self.resolve_type_name(&ret, sp);
            if let Some((code, msg, hint)) = self.type_violation(&rspec, &ret, false) {
                self.vi(sp, code, &msg, &hint);
            }
        }
        let name = self.expect_ident()?;
        self.expect_punct("(")?;
        let mut params = Vec::new();
        while !self.at_punct(")") {
            let psp = self.sp();
            let mut by_ref = false;
            while self.eat_any_kw(&["ref", "in", "out"]) {
                by_ref = true;
            }
            let tname = self.expect_ident()?;
            let pname = self.expect_ident()?;
            let spec = self.resolve_type_name(&tname, psp);
            let ty = match &spec {
                TypeSpec::EntityRef(n) => ParamTy::Entity(n.clone()),
                TypeSpec::Ty(t) => {
                    if by_ref {
                        self.vi(
                            psp,
                            DiagCode::FrontSyntax,
                            "`ref`/`in` is only meaningful on entity parameters",
                            "scalars pass by value; entities are the mutable row handles",
                        );
                    }
                    ParamTy::Scalar(*t)
                }
                _ => {
                    self.vi(psp, DiagCode::FrontSyntax, "bad parameter type", "scalar or entity");
                    ParamTy::Scalar(FieldTy::Fixed)
                }
            };
            params.push(ParamIr { name: pname, ty, span: psp });
            if !self.eat_punct(",") {
                break;
            }
        }
        self.expect_punct(")")?;
        let body = self.parse_block()?;
        self.push_fn(name, params, body, sp);
        Ok(())
    }

    fn push_fn(&mut self, host_name: String, params: Vec<ParamIr>, body: Vec<FStmt>, sp: Span) {
        let lower = host_name.to_ascii_lowercase();
        let entity_param = params.iter().find_map(|p| match &p.ty {
            ParamTy::Entity(n) => Some(n.clone()),
            _ => None,
        });
        let (kind, lila_name): (FnKind, String) = match lower.as_str() {
            "init" => (FnKind::Init, "init".into()),
            "start" => (FnKind::Init, "start".into()),
            "update" => (
                if entity_param.is_some() { FnKind::UpdateEnt } else { FnKind::Update0 },
                "update".into(),
            ),
            "draw" => (
                if entity_param.is_some() { FnKind::DrawEnt } else { FnKind::Draw0 },
                "draw".into(),
            ),
            _ => (FnKind::Helper, host_name.clone()),
        };
        self.fns.push(FnIr { kind, host_name, lila_name, params, body, span: sp });
    }

    /// C# `public static class Sys { ... }` — static fields become globals,
    /// static methods become fns.
    fn parse_cs_static_class(&mut self) -> Result<(), String> {
        self.bump(); // `class`
        let _name = self.expect_ident()?;
        self.expect_punct("{")?;
        while !self.at_punct("}") {
            match self.peek().clone() {
                Tok::Eof => return Err(self.hard("unterminated class")),
                Tok::Punct(";") => {
                    self.bump();
                }
                Tok::Ident(k) if k == "public" || k == "private" || k == "internal" => {
                    self.bump();
                }
                Tok::Ident(k) if k == "static" => {
                    self.bump();
                    if self.at_kw("class") {
                        self.vi(
                            self.sp(),
                            DiagCode::FrontSyntax,
                            "nested classes are not in the deterministic subset",
                            "one flat static class for the module",
                        );
                        self.skip_braces();
                        continue;
                    }
                    continue;
                }
                Tok::Ident(k) if k == "void" => {
                    self.parse_cs_method()?;
                }
                Tok::Ident(_) => {
                    // typed member: `u8 helper(...) -> method (has `name (`)
                    //                `u16 t = 0;`          -> field
                    let save = self.pos;
                    let tsp = self.sp();
                    let tyname = self.ident().unwrap_or_default();
                    if let Some(mname) = self.ident() {
                        if self.at_punct("(") {
                            self.pos = save;
                            self.parse_cs_method()?;
                            continue;
                        }
                        if tyname == "new" {
                            // `static new ...` — not a thing; recover
                            self.pos = save;
                            self.skip_stmt();
                            continue;
                        }
                        // field: <ty> <name> [= lit] ;
                        if tyname == "var" {
                            // `static var x = 1;` — C# doesn't have this; treat as local-ish global
                            let sp2 = tsp;
                            if self.eat_punct("=") {
                                let expr = self.parse_expr()?;
                                self.expect_punct(";")?;
                                let kind = expr.kind;
                                let fty = match kind {
                                    FExprKind::Lit(Lit { kind: LitKind::Fix, .. }) => FieldTy::Fixed,
                                    FExprKind::Lit(Lit { kind: LitKind::Bool, .. }) => FieldTy::Bool,
                                    _ => FieldTy::S(16),
                                };
                                self.globals.push(FieldIr::new(&mname, fty, sp2));
                                continue;
                            }
                            self.pos = save;
                            self.skip_stmt();
                            continue;
                        }
                        let (mut field, vi) = self.parse_field_after_name_typed(&mname, tsp, &tyname, false)?;
                        if let Some((code, msg, hint)) = vi {
                            self.vi(tsp, code, &msg, &hint);
                        }
                        if self.eat_punct("=") {
                            field.default = self.parse_lit()?;
                        }
                        self.eat_punct(";");
                        // channel-typed globals become queue/stack decls
                        let spec = self.resolve_peeked(&tyname, tsp);
                        match spec {
                            TypeSpec::Chan { cap, is_queue } => {
                                self.chans.push(ChanIr { name: mname, cap, is_queue, span: tsp });
                            }
                            _ => self.globals.push(field),
                        }
                        continue;
                    }
                    return Err(self.hard("bad class member"));
                }
                other => return Err(self.hard(&format!("bad class member: {:?}", other))),
            }
        }
        self.expect_punct("}")?;
        Ok(())
    }

    /// Resolve a type WITHOUT consuming (the re-resolution for channels).
    fn resolve_peeked(&self, tname: &str, sp: Span) -> TypeSpec {
        match tname {
            "RingQueue" | "LilaQueue" => TypeSpec::Chan { cap: 0, is_queue: true },
            "LilaStack" | "RingStack" => TypeSpec::Chan { cap: 0, is_queue: false },
            _ => {
                let _ = sp;
                TypeSpec::EntityRef(tname.to_string())
            }
        }
    }

    // ---------------- statements ----------------

    fn parse_block(&mut self) -> Result<Vec<FStmt>, String> {
        self.expect_punct("{")?;
        let mut out = Vec::new();
        while !self.at_punct("}") {
            match self.peek() {
                Tok::Eof => return Err(self.hard("unterminated block")),
                _ => out.push(self.parse_stmt()?),
            }
        }
        self.expect_punct("}")?;
        Ok(out)
    }

    fn parse_stmt(&mut self) -> Result<FStmt, String> {
        let sp = self.sp();
        if let Tok::Ident(k) = self.peek().clone() {
            match k.as_str() {
                "let" | "const" | "var" => return self.parse_let(sp),
                "if" => return self.parse_if(sp),
                "else" => return Err(self.hard("`else` without a preceding `if`")),
                "while" => return self.parse_while(sp),
                "for" if self.lang == HostLang::TypeScript => return self.parse_for_ts(sp),
                "foreach" if self.lang == HostLang::CSharp => return self.parse_foreach_cs(sp),
                "for" if self.lang == HostLang::CSharp => return self.parse_for_cs(sp),
                "return" => {
                    self.bump();
                    let val = if self.at_punct(";") { None } else { Some(self.parse_expr()?) };
                    self.expect_punct(";")?;
                    return Ok(FStmt { span: sp, kind: FStmtKind::Return(val) });
                }
                "break" | "continue" => {
                    self.bump();
                    self.expect_punct(";")?;
                    return Ok(FStmt {
                        span: sp,
                        kind: if k == "break" { FStmtKind::Break } else { FStmtKind::Continue },
                    });
                }
                _ => {}
            }
        }
        self.parse_expr_or_special(sp)
    }

    /// `let i = 0;` (TS) / `var i = 0;` (both)
    fn parse_let(&mut self, sp: Span) -> Result<FStmt, String> {
        self.bump(); // let/const/var
        let name = self.expect_ident()?;
        let mut ty: Option<FieldTy> = None;
        if self.eat_punct(":") {
            let tname = self.expect_ident()?;
            let spec = self.resolve_type_name(&tname, sp);
            if let TypeSpec::Ty(t) = spec {
                ty = Some(t);
            } else {
                self.vi(
                    sp,
                    DiagCode::FrontSyntax,
                    &format!("local type `{}` is not a LILA scalar", tname),
                    "locals are inferred — drop the annotation or use a scalar type",
                );
            }
        }
        if !self.eat_punct("=") {
            self.vi(
                sp,
                DiagCode::FrontSyntax,
                "declarations without an initializer are not in the deterministic subset",
                "initialize at the declaration (`let i = 0;`) — zero-init is the .lila default anyway",
            );
            self.skip_stmt();
            return Ok(FStmt {
                span: sp,
                kind: FStmtKind::Let {
                    name,
                    ty,
                    expr: FExpr { span: sp, kind: FExprKind::Lit(Lit { text: "0".into(), kind: LitKind::Int }) },
                },
            });
        }
        let expr = self.parse_expr()?;
        self.expect_punct(";")?;
        Ok(FStmt { span: sp, kind: FStmtKind::Let { name, ty, expr } })
    }

    /// A C# typed local (`u8 i = 0;`) — detected at statement start.
    fn parse_typed_local(&mut self, sp: Span) -> Result<Option<FStmt>, String> {
        let save = self.pos;
        let tname = self.ident().unwrap_or_default();
        if let Some(name) = self.ident() {
            if self.at_punct("=") {
                if let TypeSpec::Ty(t) = self.resolve_type_name_quiet(&tname) {
                    self.bump(); // =
                    let expr = self.parse_expr()?;
                    self.expect_punct(";")?;
                    return Ok(Some(FStmt { span: sp, kind: FStmtKind::Let { name, ty: Some(t), expr } }));
                }
            }
        }
        self.pos = save;
        Ok(None)
    }

    fn resolve_type_name_quiet(&self, tname: &str) -> TypeSpec {
        match tname {
            "fixed" | "fp" | "number" | "float" => TypeSpec::Ty(FieldTy::Fixed),
            "f32" => TypeSpec::Ty(FieldTy::F32),
            "f64" | "double" => TypeSpec::Ty(FieldTy::F64),
            "bool" | "Boolean" => TypeSpec::Ty(FieldTy::Bool),
            "ang" => TypeSpec::Ty(FieldTy::Ang),
            "i64" | "long" => TypeSpec::Ty(FieldTy::I64),
            "u64" | "ulong" => TypeSpec::Ty(FieldTy::U64),
            other => {
                if let Some(w) = other.strip_prefix('u') {
                    if let Ok(w) = w.parse::<u8>() {
                        if (1..=16).contains(&w) {
                            return TypeSpec::Ty(FieldTy::U(w));
                        }
                    }
                }
                if let Some(w) = other.strip_prefix('s') {
                    if let Ok(w) = w.parse::<u8>() {
                        if (1..=16).contains(&w) {
                            return TypeSpec::Ty(FieldTy::S(w));
                        }
                    }
                }
                TypeSpec::EntityRef(other.to_string())
            }
        }
    }

    fn parse_if(&mut self, sp: Span) -> Result<FStmt, String> {
        self.bump();
        self.expect_punct("(")?;
        let cond = self.parse_expr()?;
        self.expect_punct(")")?;
        let then = self.parse_block()?;
        let els = if self.at_kw("else") {
            self.bump();
            if self.at_kw("if") {
                vec![self.parse_stmt()?] // else-if chain nests one If stmt
            } else {
                self.parse_block()?
            }
        } else {
            Vec::new()
        };
        Ok(FStmt { span: sp, kind: FStmtKind::If { cond, then, els } })
    }

    fn parse_while(&mut self, sp: Span) -> Result<FStmt, String> {
        self.bump();
        self.expect_punct("(")?;
        let cond = self.parse_expr()?;
        self.expect_punct(")")?;
        let body = self.parse_block()?;
        Ok(FStmt { span: sp, kind: FStmtKind::While { cond, body } })
    }

    fn parse_for_ts(&mut self, sp: Span) -> Result<FStmt, String> {
        self.bump(); // for
        self.expect_punct("(")?;
        // form 1: for (const x of Lila.all(T)) { }
        if self.at_kw("const") || self.at_kw("let") {
            let save = self.pos;
            self.bump();
            let var = self.expect_ident()?;
            if self.eat_kw("of") {
                let ty = self.parse_lila_all_arg()?;
                self.expect_punct(")")?;
                let body = self.parse_block()?;
                return Ok(FStmt { span: sp, kind: FStmtKind::ForEnt { var, ty, body } });
            }
            // canonical numeric for: for (let i = A; i < B; i++)
            self.pos = save;
        }
        self.parse_for_numeric(sp, true)
    }

    fn parse_for_cs(&mut self, sp: Span) -> Result<FStmt, String> {
        self.bump(); // for
        self.expect_punct("(")?;
        self.parse_for_numeric(sp, false)
    }

    /// `for (let i = A; i < B; i++)` / C# `for (u8 i = A; i < B; i++)`.
    /// Callers have already consumed `for` and the opening `(`.
    fn parse_for_numeric(&mut self, sp: Span, has_let: bool) -> Result<FStmt, String> {
        if has_let {
            self.bump(); // let/const
        } else if !self.eat_kw("var") {
            // C# typed loop var: `for (u8 i = 0; ...)` — consumed as sugar
            let _ = self.ident().unwrap_or_default();
        }
        let var = self.expect_ident()?;
        self.expect_punct("=")?;
        let from = self.parse_expr()?;
        self.expect_punct(";")?;
        // cond: strictly `var < EXPR` (the safe canonical form — ForNum is
        // ascending step +1, and a `continue` cannot skip the increment)
        let cvar = self.ident().unwrap_or_default();
        if cvar != var {
            return Err(self.hard("canonical for-loops only: `for (let i = A; i < B; i++)` — otherwise use while"));
        }
        if !self.eat_punct("<") {
            self.vi(
                sp,
                DiagCode::FrontSyntax,
                "only the ascending `i < B` loop condition is canonical",
                "for other shapes use a while loop with the increment at the body end",
            );
            self.skip_stmt();
            return Ok(FStmt {
                span: sp,
                kind: FStmtKind::While {
                    cond: self.dummy_expr(sp),
                    body: Vec::new(),
                },
            });
        }
        let to = self.parse_expr()?;
        self.expect_punct(";")?;
        // update: strictly step-1 (i++ / ++i / i += 1 / i = i + 1)
        let usp = self.sp();
        if self.eat_punct("++") {
            let _ = self.ident();
        } else if self.eat_punct("--") {
            let _ = self.ident();
            self.vi(
                usp,
                DiagCode::FrontSyntax,
                "descending loops are not canonical (the numeric for is step +1)",
                "rewrite as a while loop with the decrement at the body end",
            );
        } else if self.ident().is_some() {
            if self.eat_punct("++") {
                // i++ — canonical
            } else if self.eat_punct("--") {
                self.vi(
                    usp,
                    DiagCode::FrontSyntax,
                    "descending loops are not canonical (the numeric for is step +1)",
                    "rewrite as a while loop with the decrement at the body end",
                );
            } else if self.eat_punct("+=") {
                let step = self.parse_expr()?;
                let is_one = matches!(&step.kind, FExprKind::Lit(Lit { kind: LitKind::Int, text }) if text == "1");
                if !is_one {
                    self.vi(
                        usp,
                        DiagCode::FrontSyntax,
                        "only step-1 for-loops are canonical",
                        "use a while loop for other step sizes",
                    );
                }
            } else if self.eat_punct("=") {
                let _ = self.parse_expr()?; // `i = i + 1` tolerated
            }
        }
        self.expect_punct(")")?;
        let body = self.parse_block()?;
        Ok(FStmt { span: sp, kind: FStmtKind::ForNum { var, from, to, body } })
    }

    /// The `Lila.all(T)` / `Lila.All<T>()` argument of a for-of/foreach.
    fn parse_lila_all_arg(&mut self) -> Result<String, String> {
        if !self.eat_kw("Lila") {
            return Err(self.hard("for-of iterates Lila.all(EntityType)"));
        }
        self.expect_punct(".")?;
        let m = self.ident().unwrap_or_default();
        if m != "all" && m != "All" {
            return Err(self.hard("for-of iterates Lila.all(EntityType)"));
        }
        if self.eat_punct("<") {
            let t = self.expect_ident()?;
            self.expect_punct(">")?;
            self.expect_punct("(")?;
            if !self.at_punct(")") {
                let _ = self.expect_ident()?;
            }
            self.expect_punct(")")?;
            Ok(t)
        } else {
            self.expect_punct("(")?;
            let t = self.expect_ident()?;
            self.expect_punct(")")?;
            Ok(t)
        }
    }

    /// C# `foreach (var o in Lila.All<Orb>()) { ... }`
    fn parse_foreach_cs(&mut self, sp: Span) -> Result<FStmt, String> {
        self.bump(); // foreach
        self.expect_punct("(")?;
        while self.eat_any_kw(&["var", "const", "let", "each"]) {}
        let var = self.expect_ident()?;
        if !self.eat_kw("in") {
            return Err(self.hard("foreach (var x in Lila.All<T>())"));
        }
        let ty = self.parse_lila_all_arg()?;
        self.expect_punct(")")?;
        let body = self.parse_block()?;
        Ok(FStmt { span: sp, kind: FStmtKind::ForEnt { var, ty, body } })
    }

    // ---------------- expression statements & Lila.* statement forms ----------------

    fn parse_expr_or_special(&mut self, sp: Span) -> Result<FStmt, String> {
        // C# typed local?
        if self.lang == HostLang::CSharp {
            if let Some(s) = self.parse_typed_local(sp)? {
                return Ok(s);
            }
        }
        let e = self.parse_expr()?;
        let op = self.match_assign_op();
        if let Some(op) = op {
            match &e.kind {
                FExprKind::Ident(_) | FExprKind::Field { .. } | FExprKind::Index { .. } => {}
                _ => self.vi(
                    sp,
                    DiagCode::FrontSyntax,
                    "assignment target must be a variable, field, or array cell",
                    "LILA assignment addresses flat state — no rvalue targets",
                ),
            }
            let val = self.parse_expr()?;
            self.expect_punct(";")?;
            return Ok(FStmt { span: sp, kind: FStmtKind::Assign { target: e, op, expr: val } });
        }
        self.expect_punct(";")?;
        self.stmt_from_expr(e, sp)
    }

    fn match_assign_op(&mut self) -> Option<AssignKind> {
        let op = match self.peek() {
            Tok::Punct("=") => AssignKind::Set,
            Tok::Punct("+=") => AssignKind::Add,
            Tok::Punct("-=") => AssignKind::Sub,
            Tok::Punct("*=") => AssignKind::Mul,
            Tok::Punct("/=") => AssignKind::Div,
            Tok::Punct("%=") => AssignKind::Mod,
            Tok::Punct("&=") => AssignKind::And,
            Tok::Punct("|=") => AssignKind::Or,
            Tok::Punct("^=") => AssignKind::Xor,
            Tok::Punct("<<=") => AssignKind::Shl,
            Tok::Punct(">>=") => AssignKind::Shr,
            _ => return None,
        };
        self.bump();
        Some(op)
    }

    /// Convert a trailing expression-statement into a semantic statement:
    /// Lila.spawn/push/kill/... forms, Math.* calls, user helper calls.
    fn stmt_from_expr(&mut self, e: FExpr, sp: Span) -> Result<FStmt, String> {
        let kind = match e.kind {
            FExprKind::Call { name, args } => {
                let lower = name.to_ascii_lowercase();
                match lower.as_str() {
                    "spawn" => {
                        let (ty, fields) = self.take_spawn_args(args, sp);
                        FStmtKind::Spawn { ty, fields }
                    }
                    "push" => {
                        let (ty, fields) = self.take_spawn_args(args, sp);
                        FStmtKind::PoolPush { pool: ty, fields }
                    }
                    "kill" => {
                        let mut it = args.into_iter();
                        let target = it.next().unwrap_or_else(|| self.dummy_expr(sp));
                        FStmtKind::Kill(target)
                    }
                    "remove" => {
                        let mut it = args.into_iter();
                        let target = it.next().unwrap_or_else(|| self.dummy_expr(sp));
                        FStmtKind::PoolRemove(target)
                    }
                    "drawq" => {
                        let mut it = args.into_iter();
                        let arch = match it.next().map(|a| a.kind) {
                            Some(FExprKind::AtomRef(a)) => a,
                            _ => {
                                self.vi(
                                    sp,
                                    DiagCode::FrontSyntax,
                                    "drawq's first argument is the archetype atom (a string)",
                                    "Lila.drawq(\"orbs\", x, y, z, r, tok, rgba)",
                                );
                                "orbs".to_string()
                            }
                        };
                        FStmtKind::DrawQ { arch, args: it.collect() }
                    }
                    "text" | "drawtext" => {
                        let mut it = args.into_iter();
                        let atom = match it.next().map(|a| a.kind) {
                            Some(FExprKind::AtomRef(a)) => a,
                            _ => {
                                self.vi(sp, DiagCode::FrontSyntax, "draw_text's first argument is a string atom", "Lila.text(\"hud\", x, y, rgba)");
                                "hud".to_string()
                            }
                        };
                        FStmtKind::DrawText { atom, args: it.collect() }
                    }
                    "num" | "drawnum" => {
                        let mut it = args.into_iter();
                        let value = it.next().unwrap_or_else(|| self.dummy_expr(sp));
                        FStmtKind::DrawNum { value, args: it.collect() }
                    }
                    "cam3" => FStmtKind::Cam3(args),
                    "qpush" => {
                        let mut it = args.into_iter();
                        let name = match it.next().map(|a| a.kind) {
                            Some(FExprKind::Ident(n)) => n,
                            Some(FExprKind::AtomRef(n)) => n,
                            _ => {
                                self.vi(sp, DiagCode::FrontSyntax, "qpush(queue, value)", "declare it with Lila.queue(name, cap)");
                                "q".to_string()
                            }
                        };
                        let val = it.next().unwrap_or_else(|| self.dummy_expr(sp));
                        FStmtKind::QPush { name, val }
                    }
                    "spush" => {
                        let mut it = args.into_iter();
                        let name = match it.next().map(|a| a.kind) {
                            Some(FExprKind::Ident(n)) => n,
                            Some(FExprKind::AtomRef(n)) => n,
                            _ => {
                                self.vi(sp, DiagCode::FrontSyntax, "spush(stack, value)", "declare it with Lila.stack(name, cap)");
                                "s".to_string()
                            }
                        };
                        let val = it.next().unwrap_or_else(|| self.dummy_expr(sp));
                        FStmtKind::SPush { name, val }
                    }
                    // a plain call statement — user helper or a Lila
                    // expression form used as a statement (the .lila
                    // checker is the semantic backstop, with host spans)
                    _ => FStmtKind::CallStmt { name, args },
                }
            }
            other => {
                self.vi(
                    sp,
                    DiagCode::FrontSyntax,
                    &format!("expression statement has no effect ({:?})", other),
                    "statements are calls, assignments, or control flow",
                );
                FStmtKind::CallStmt { name: "nop".into(), args: Vec::new() }
            }
        };
        Ok(FStmt { span: sp, kind })
    }

    fn dummy_expr(&self, sp: Span) -> FExpr {
        FExpr { span: sp, kind: FExprKind::Lit(Lit { text: "0".into(), kind: LitKind::Int }) }
    }

    /// Lila.spawn(Orb, { x: 1, y: 2 })  (TS)
    /// Lila.Spawn(new Orb { x = 1, y = 2 })  (C#)
    fn take_spawn_args(&mut self, args: Vec<FExpr>, sp: Span) -> (String, Vec<(String, FExpr)>) {
        let mut it = args.into_iter();
        match it.next().map(|a| a.kind) {
            Some(FExprKind::Ident(ty)) => {
                // TS form: second arg is the object literal
                let fields = match it.next().map(|a| a.kind) {
                    Some(FExprKind::Call { name, args }) if name == "__obj" => {
                        Self::obj_fields(args)
                    }
                    _ => Vec::new(),
                };
                (ty, fields)
            }
            Some(FExprKind::Call { name, args }) if name == "__new" => {
                // C# form: new Orb { ... } — flat (ty, name, val, name, val)
                let mut inner = args.into_iter();
                let ty = match inner.next().map(|a| a.kind) {
                    Some(FExprKind::Ident(t)) => t,
                    _ => String::new(),
                };
                let mut fields = Vec::new();
                while let Some(k) = inner.next() {
                    if let FExprKind::Ident(nm) = k.kind {
                        if let Some(v) = inner.next() {
                            fields.push((nm, v));
                        }
                    }
                }
                (ty, fields)
            }
            _ => {
                self.vi(
                    sp,
                    DiagCode::FrontSyntax,
                    "spawn needs the entity type and a field initializer",
                    "TS: Lila.spawn(Orb, { x: 1.0, y: 2.0 })   C#: Lila.Spawn(new Orb { x = 1.0, y = 2.0 })",
                );
                ("Enemy".to_string(), Vec::new())
            }
        }
    }

    fn obj_fields(args: Vec<FExpr>) -> Vec<(String, FExpr)> {
        let mut out = Vec::new();
        let mut it = args.into_iter();
        while let Some(k) = it.next() {
            if let FExprKind::Ident(name) = k.kind {
                if let Some(v) = it.next() {
                    out.push((name, v));
                }
            }
        }
        out
    }

    // ---------------- expressions ----------------

    fn parse_expr(&mut self) -> Result<FExpr, String> {
        self.parse_ternary()
    }

    fn parse_ternary(&mut self) -> Result<FExpr, String> {
        let cond = self.parse_binary(1)?;
        let sp = cond.span;
        if self.eat_punct("?") {
            let then = self.parse_expr()?;
            self.expect_punct(":")?;
            let els = self.parse_expr()?;
            return Ok(FExpr {
                span: sp,
                kind: FExprKind::Ternary { cond: Box::new(cond), then: Box::new(then), els: Box::new(els) },
            });
        }
        Ok(cond)
    }

    fn parse_binary(&mut self, min_prec: u8) -> Result<FExpr, String> {
        let mut lhs = self.parse_unary()?;
        loop {
            // closure syntax (TS `=>`, C# `->`) in ANY operator position is
            // a LAW-1 rejection — consume the body so recovery realigns
            if self.at_punct("=>") || self.at_punct("->") {
                let asp = self.sp();
                self.bump();
                let _ = self.parse_binary(1)?;
                self.vi(
                    asp,
                    DiagCode::Law1State,
                    "closures/lambdas are reference types — not in the deterministic subset",
                    "name the behavior: a helper fn is a first-class citizen and the checker proves its purity",
                );
                break;
            }
            let (op, prec) = match self.peek() {
                Tok::Punct("||") => (BOp::LOr, 1u8),
                Tok::Punct("&&") => (BOp::LAnd, 2),
                Tok::Punct("|") => (BOp::Or, 3),
                Tok::Punct("^") => (BOp::Xor, 4),
                Tok::Punct("&") => (BOp::And, 5),
                Tok::Punct("==") => (BOp::Eq, 6),
                Tok::Punct("!=") => (BOp::Ne, 6),
                Tok::Punct("<") => (BOp::Lt, 7),
                Tok::Punct(">") => (BOp::Gt, 7),
                Tok::Punct("<=") => (BOp::Le, 7),
                Tok::Punct(">=") => (BOp::Ge, 7),
                Tok::Punct("<<") => (BOp::Shl, 8),
                Tok::Punct(">>") => (BOp::Shr, 8),
                Tok::Punct("+") => (BOp::Add, 9),
                Tok::Punct("-") => (BOp::Sub, 9),
                Tok::Punct("*") => (BOp::Mul, 10),
                Tok::Punct("/") => (BOp::Div, 10),
                Tok::Punct("%") => (BOp::Mod, 10),
                _ => break,
            };
            if prec < min_prec {
                break;
            }
            self.bump();
            let rhs = self.parse_binary(prec + 1)?;
            let sp = lhs.span;
            lhs = FExpr {
                span: sp,
                kind: FExprKind::Binary { op, lhs: Box::new(lhs), rhs: Box::new(rhs) },
            };
        }
        Ok(lhs)
    }

    fn parse_unary(&mut self) -> Result<FExpr, String> {
        let sp = self.sp();
        if self.eat_punct("-") {
            let e = self.parse_unary()?;
            return Ok(FExpr { span: sp, kind: FExprKind::Unary { op: UOp::Neg, expr: Box::new(e) } });
        }
        if self.eat_punct("!") {
            let e = self.parse_unary()?;
            return Ok(FExpr { span: sp, kind: FExprKind::Unary { op: UOp::Not, expr: Box::new(e) } });
        }
        if self.eat_punct("~") {
            self.vi(
                sp,
                DiagCode::FrontSyntax,
                "bitwise-NOT is not in the deterministic subset",
                "use ^ with an explicit mask (x ^ 0xFF...)",
            );
            let e = self.parse_unary()?;
            return Ok(e);
        }
        self.parse_postfix()
    }

    fn parse_postfix(&mut self) -> Result<FExpr, String> {
        let mut e = self.parse_primary()?;
        loop {
            let sp = self.sp();
            if self.eat_punct(".") {
                let name = self.expect_ident()?;
                if self.at_punct("(") {
                    // method call — Lila.* / Math.* / host object
                    let strings_ok = matches!(&e.kind, FExprKind::Ident(n) if n == "Lila" || n == "lila");
                    let args = self.parse_call_args(strings_ok)?;
                    e = self.convert_method_call(e, &name, args, sp)?;
                } else {
                    e = FExpr {
                        span: e.span,
                        kind: FExprKind::Field { base: Box::new(e), name },
                    };
                }
            } else if self.eat_punct("[") {
                let idx = self.parse_expr()?;
                self.expect_punct("]")?;
                e = FExpr {
                    span: e.span,
                    kind: FExprKind::Index { base: Box::new(e), idx: Box::new(idx) },
                };
            } else if self.at_punct("++") || self.at_punct("--") {
                // `i++` as a statement expression — tolerated only in the
                // canonical for-update (consumed there); here it's noise
                self.bump();
            } else {
                break;
            }
        }
        Ok(e)
    }

    fn parse_call_args(&mut self, strings_ok: bool) -> Result<Vec<FExpr>, String> {
        self.expect_punct("(")?;
        let mut args = Vec::new();
        while !self.at_punct(")") {
            if strings_ok && self.at_punct("{") {
                // TS spawn/push object literal second arg
                args.push(self.parse_object_literal()?);
            } else if strings_ok && matches!(self.peek(), Tok::Str(_)) {
                // string args in Lila.* calls are compile-time atoms
                let sp = self.sp();
                if let Tok::Str(s) = self.bump() {
                    args.push(FExpr { span: sp, kind: FExprKind::AtomRef(s) });
                }
            } else {
                args.push(self.parse_expr()?);
            }
            if !self.eat_punct(",") {
                break;
            }
        }
        self.expect_punct(")")?;
        Ok(args)
    }

    /// `{ x: 1.0, y: 2.0 }` (TS `:` / C# `=` inside new-exprs) — lowered
    /// into the marker call `__obj([Ident(x), v, ...])`.
    fn parse_object_literal(&mut self) -> Result<FExpr, String> {
        let sp = self.sp();
        self.expect_punct("{")?;
        let mut flat: Vec<FExpr> = Vec::new();
        while !self.at_punct("}") {
            let key = match self.peek().clone() {
                Tok::Ident(k) => {
                    self.bump();
                    k
                }
                Tok::Str(k) => {
                    self.bump();
                    k
                }
                other => return Err(self.hard(&format!("object literal key expected, found {:?}", other))),
            };
            if !self.eat_punct(":") && !self.eat_punct("=") {
                return Err(self.hard("expected ':' (or '=') in field initializer"));
            }
            let val = self.parse_expr()?;
            flat.push(FExpr { span: sp, kind: FExprKind::Ident(key) });
            flat.push(val);
            if !self.eat_punct(",") {
                break;
            }
        }
        self.expect_punct("}")?;
        Ok(FExpr { span: sp, kind: FExprKind::Call { name: "__obj".into(), args: flat } })
    }

    fn parse_primary(&mut self) -> Result<FExpr, String> {
        let sp = self.sp();
        match self.peek().clone() {
            Tok::Int(t) => {
                self.bump();
                Ok(FExpr { span: sp, kind: FExprKind::Lit(Lit { text: t, kind: LitKind::Int }) })
            }
            Tok::Float(t) => {
                self.bump();
                Ok(FExpr { span: sp, kind: FExprKind::Lit(Lit { text: t, kind: LitKind::Fix }) })
            }
            Tok::Str(s) => {
                self.bump();
                // A bare string in general expression position is a LAW-1
                // violation (the strings_ok path in parse_call_args handles
                // the legitimate Lila.* atom arguments before this fires).
                self.vi(
                    sp,
                    DiagCode::Law1State,
                    "runtime strings do not exist in LILA — strings are compile-time atoms",
                    "Lila.key(\"left\") / Lila.drawq(\"orbs\", ...) take strings; plain expressions take numbers",
                );
                Ok(FExpr { span: sp, kind: FExprKind::AtomRef(s) })
            }
            Tok::Ident(id) if id == "new" => self.parse_new_expr(sp),
            Tok::Ident(id) => self.parse_ident_expr(id, sp),
            Tok::Punct("(") => {
                self.bump();
                let e = self.parse_expr()?;
                self.expect_punct(")")?;
                Ok(e)
            }
            Tok::Punct("{") => self.parse_object_literal(),
            Tok::Punct("[") => {
                // array literal — a LAW-3 heap shape in runtime position
                self.vi(
                    sp,
                    DiagCode::Law3Collections,
                    "array literals are not runtime values — LILA arrays are declared fixed-capacity",
                    "declare FixedArray<T, N> (field) or read cells by index",
                );
                self.skip_brackets();
                Ok(self.dummy_expr(sp))
            }
            other => Err(self.hard(&format!("expected expression, found {:?}", other))),
        }
    }

    /// Skip a balanced `< ... >` generic argument list whose opening `<`
    /// has ALREADY been consumed (depth starts at 1).
    fn skip_generics_rest(&mut self) {
        let mut depth = 1;
        while depth > 0 {
            match self.peek() {
                Tok::Eof => return,
                Tok::Punct("<") => {
                    depth += 1;
                    self.bump();
                }
                Tok::Punct(">") => {
                    depth -= 1;
                    self.bump();
                }
                _ => {
                    self.bump();
                }
            }
        }
    }

    /// C# `new`-expression: only the Spawn/Push initializer shape is legal.
    fn parse_new_expr(&mut self, sp: Span) -> Result<FExpr, String> {
        self.bump(); // new
        let ty = self.expect_ident()?;
        let heap = |p: &mut P, sp: Span, ty: &str| {
            p.vi(
                sp,
                DiagCode::Law3Collections,
                &format!("`new {}(...)` heap-allocates — LILA state is flat, fixed, snapshot-safe", ty),
                "spawn rows with Lila.Spawn(new Type { field = value }) or use plain locals",
            );
        };
        if self.eat_punct("<") {
            self.skip_generics_rest();
            if self.at_punct("(") {
                let _ = self.parse_call_args(false)?;
                heap(self, sp, &ty);
                return Ok(self.dummy_expr(sp));
            }
        }
        if self.at_punct("(") {
            let _ = self.parse_call_args(false)?;
            heap(self, sp, &ty);
            return Ok(self.dummy_expr(sp));
        }
        let fields = if self.at_punct("{") {
            let obj = self.parse_object_literal()?;
            match obj.kind {
                FExprKind::Call { name, args } if name == "__obj" => args,
                _ => Vec::new(),
            }
        } else {
            Vec::new()
        };
        let ty_expr = FExpr { span: sp, kind: FExprKind::Ident(ty) };
        Ok(FExpr {
            span: sp,
            kind: FExprKind::Call { name: "__new".into(), args: std::iter::once(ty_expr).chain(fields).collect() },
        })
    }

    fn skip_brackets(&mut self) {
        if self.eat_punct("[") {
            let mut depth = 1;
            while depth > 0 {
                match self.peek() {
                    Tok::Eof => return,
                    Tok::Punct("[") => {
                        depth += 1;
                        self.bump();
                    }
                    Tok::Punct("]") => {
                        depth -= 1;
                        self.bump();
                    }
                    _ => {
                        self.bump();
                    }
                }
            }
        }
    }

    /// An identifier-led expression: keyword literals, blocked roots,
    /// calls, plain idents.
    fn parse_ident_expr(&mut self, id: String, sp: Span) -> Result<FExpr, String> {
        match id.as_str() {
            "true" | "false" => {
                self.bump();
                return Ok(FExpr {
                    span: sp,
                    kind: FExprKind::Lit(Lit { text: id, kind: LitKind::Bool }),
                });
            }
            "null" | "undefined" => {
                self.bump();
                self.vi(
                    sp,
                    DiagCode::Law1State,
                    &format!("`{}` — LILA state is always concrete (no nullable references)", id),
                    "declare the field with a default; the zero row IS the null state",
                );
                return Ok(self.dummy_expr(sp));
            }
            _ => {}
        }
        // blocked host roots — ANY use is a LAW-2 rejection
        if let Some((why, hint)) = math_map::blocked_root(self.lang, &id) {
            self.bump();
            self.vi(sp, DiagCode::Law2Numbers, &format!("non-deterministic host API: {}", why), hint);
            return Ok(FExpr { span: sp, kind: FExprKind::Ident("__blocked".into()) });
        }
        self.bump();
        if self.at_punct("(") {
            let args = self.parse_call_args(false)?;
            return Ok(FExpr { span: sp, kind: FExprKind::Call { name: id, args } });
        }
        Ok(FExpr { span: sp, kind: FExprKind::Ident(id) })
    }

    /// A method call `recv.name(args)`: map Lila.*/Math.* onto the IR,
    /// reject everything else with LAW-1 guidance.
    fn convert_method_call(
        &mut self,
        recv: FExpr,
        name: &str,
        args: Vec<FExpr>,
        sp: Span,
    ) -> Result<FExpr, String> {
        let recv_name = match &recv.kind {
            FExprKind::Ident(n) => n.clone(),
            _ => {
                self.vi(
                    sp,
                    DiagCode::Law1State,
                    "method calls on values — reference semantics are not in the deterministic subset",
                    "call free functions (helpers) or the Lila.* / Math.* API",
                );
                return Ok(self.dummy_expr(sp));
            }
        };
        match recv_name.as_str() {
            "__blocked" => Ok(self.dummy_expr(sp)), // root already reported
            "Lila" | "lila" => self.convert_lila_expr_call(name, args, sp),
            "Math" | "math" => match math_map::map_math_member(name) {
                Some(math_map::MathOutcome::Map(intr)) => Ok(FExpr {
                    span: sp,
                    kind: FExprKind::Call { name: intr.to_string(), args },
                }),
                Some(math_map::MathOutcome::Block { why, hint }) => {
                    self.vi(sp, DiagCode::Law2Numbers, &format!("Math.{}: {}", name, why), hint);
                    Ok(self.dummy_expr(sp))
                }
                None => {
                    self.vi(
                        sp,
                        DiagCode::Law2Numbers,
                        &format!("Math.{} is not a tracked deterministic intrinsic", name),
                        "the LUT set is sin/cos/abs/min/max/floor/ceil/round — anything richer must be precomputed",
                    );
                    Ok(self.dummy_expr(sp))
                }
            },
            _ => {
                self.vi(
                    sp,
                    DiagCode::Law1State,
                    &format!("`{}.{}` — method calls on host objects are reference semantics", recv_name, name),
                    "the deterministic subset calls free functions, Lila.*, and Math.* only",
                );
                Ok(self.dummy_expr(sp))
            }
        }
    }

    /// Expression-position Lila.* API. Statement forms (spawn/push/...)
    /// pass through as plain calls — stmt_from_expr converts them; if one
    /// lands in a VALUE position, the .lila checker is the loud backstop
    /// (with host-mapped spans).
    fn convert_lila_expr_call(&mut self, name: &str, args: Vec<FExpr>, sp: Span) -> Result<FExpr, String> {
        let lower = name.to_ascii_lowercase();
        match lower.as_str() {
            "key" => {
                let mut it = args.into_iter();
                let atom = match it.next().map(|a| a.kind) {
                    Some(FExprKind::AtomRef(a)) => a,
                    _ => {
                        self.vi(sp, DiagCode::FrontSyntax, "Lila.key(\"name\") takes the key atom string", "declared keys are checked at compile time");
                        "left".into()
                    }
                };
                if !self.rs.keys.contains(&atom) {
                    self.rs.keys.push(atom.clone());
                }
                Ok(FExpr {
                    span: sp,
                    kind: FExprKind::Call {
                        name: "key".into(),
                        args: vec![FExpr { span: sp, kind: FExprKind::AtomRef(atom) }],
                    },
                })
            }
            "count" => Ok(FExpr { span: sp, kind: FExprKind::Call { name: "count".into(), args } }),
            "rand" => Ok(FExpr { span: sp, kind: FExprKind::Call { name: "rand".into(), args } }),
            "ang" => Ok(FExpr { span: sp, kind: FExprKind::Call { name: "ang".into(), args } }),
            "anim" => {
                let mut it = args.into_iter();
                let atom = match it.next().map(|a| a.kind) {
                    Some(FExprKind::AtomRef(a)) => a,
                    _ => {
                        self.vi(sp, DiagCode::FrontSyntax, "Lila.anim(\"name\", t) — first arg is the anim atom", "declare it with Lila.animSource(name, keys)");
                        "bob".into()
                    }
                };
                let rest: Vec<FExpr> = it.collect();
                Ok(FExpr {
                    span: sp,
                    kind: FExprKind::Call {
                        name: "anim".into(),
                        args: std::iter::once(FExpr { span: sp, kind: FExprKind::AtomRef(atom) })
                            .chain(rest)
                            .collect(),
                    },
                })
            }
            // statement forms + unknown names pass through unchanged
            _ => Ok(FExpr { span: sp, kind: FExprKind::Call { name: name.to_string(), args } }),
        }
    }

    // ---------------- config statements (TS Lila.* top-level calls) ----------------

    fn parse_lila_config_stmt(&mut self) -> Result<(), String> {
        let sp = self.sp();
        self.bump(); // Lila
        self.expect_punct(".")?;
        let name = self.expect_ident()?;
        // generic? `Lila.pool<Trail>(256)` — tolerate and ignore the brackets
        if self.eat_punct("<") {
            let _ = self.ident();
            self.eat_punct(">");
        }
        self.expect_punct("(")?;
        let vals = self.parse_call_vals()?;
        self.expect_punct(")")?;
        self.eat_punct(";");
        self.apply_config(&name, &vals, sp);
        Ok(())
    }

    /// Parse call arguments as literal VALUES (config calls are data).
    fn parse_call_vals(&mut self) -> Result<Vec<Val>, String> {
        let mut out = Vec::new();
        while !self.at_punct(")") {
            out.push(self.parse_val()?);
            if !self.eat_punct(",") {
                break;
            }
        }
        Ok(out)
    }

    fn parse_val(&mut self) -> Result<Val, String> {
        match self.peek().clone() {
            Tok::Str(s) => {
                self.bump();
                Ok(Val::Str(s))
            }
            Tok::Int(t) => {
                self.bump();
                Ok(Val::Int(t))
            }
            Tok::Float(t) => {
                self.bump();
                Ok(Val::Float(t))
            }
            Tok::Ident(id) => match id.as_str() {
                "true" => {
                    self.bump();
                    Ok(Val::Bool(true))
                }
                "false" => {
                    self.bump();
                    Ok(Val::Bool(false))
                }
                "new" => {
                    // C# attr array: new int[] { 1, 2, 3 }
                    self.bump();
                    while matches!(self.peek(), Tok::Ident(_)) {
                        self.bump();
                    }
                    while self.eat_punct("[") {
                        self.eat_punct("]");
                    }
                    if self.eat_punct("{") {
                        let mut items = Vec::new();
                        while !self.at_punct("}") {
                            items.push(self.parse_val()?);
                            if !self.eat_punct(",") {
                                break;
                            }
                        }
                        self.expect_punct("}")?;
                        return Ok(Val::Arr(items));
                    }
                    Err(self.hard("expected { ... } after new[]"))
                }
                _ => {
                    self.bump();
                    Ok(Val::Ident(id))
                }
            },
            Tok::Punct("-") => {
                self.bump();
                match self.peek().clone() {
                    Tok::Int(t) => {
                        self.bump();
                        Ok(Val::Int(format!("-{}", t)))
                    }
                    Tok::Float(t) => {
                        self.bump();
                        Ok(Val::Float(format!("-{}", t)))
                    }
                    _ => Err(self.hard("expected number after '-'")),
                }
            }
            Tok::Punct("[") => {
                self.bump();
                let mut items = Vec::new();
                while !self.at_punct("]") {
                    items.push(self.parse_val()?);
                    if !self.eat_punct(",") {
                        break;
                    }
                }
                self.expect_punct("]")?;
                Ok(Val::Arr(items))
            }
            Tok::Punct("{") => {
                self.bump();
                let mut fields = Vec::new();
                while !self.at_punct("}") {
                    let key = match self.peek().clone() {
                        Tok::Ident(k) => {
                            self.bump();
                            k
                        }
                        Tok::Str(k) => {
                            self.bump();
                            k
                        }
                        other => return Err(self.hard(&format!("config key expected, found {:?}", other))),
                    };
                    self.expect_punct(":")?;
                    let v = self.parse_val()?;
                    fields.push((key, v));
                    if !self.eat_punct(",") {
                        break;
                    }
                }
                self.expect_punct("}")?;
                Ok(Val::Obj(fields))
            }
            other => Err(self.hard(&format!("expected config value, found {:?}", other))),
        }
    }

    fn apply_config(&mut self, name: &str, vals: &[Val], sp: Span) {
        match name {
            "game" | "Game" => {
                if let Some(Val::Obj(o)) = vals.first() {
                    self.apply_game_cfg(o, sp);
                }
            }
            "world" | "World" => {
                if let Some(Val::Obj(o)) = vals.first() {
                    self.apply_world_cfg(o, sp);
                }
            }
            "entities" | "Entities" => {
                if let Some(Val::Obj(o)) = vals.first() {
                    self.apply_entities_cfg(o, sp);
                }
            }
            "lighting" | "Lighting" => {
                if let Some(Val::Obj(o)) = vals.first() {
                    self.apply_lighting_cfg(o, sp);
                }
            }
            "style" | "Style" => {
                if let Some(Val::Obj(o)) = vals.first() {
                    self.apply_style_cfg(o, sp);
                }
            }
            "render" | "Render" => {
                if let Some(Val::Obj(o)) = vals.first() {
                    self.apply_render_cfg(o, sp);
                }
            }
            "global" | "Global" => {
                if let Some(Val::Obj(o)) = vals.first() {
                    self.apply_global_cfg(o, sp);
                }
            }
            "pool" | "Pool" => {
                let ty = vals.first().and_then(|v| match v {
                    Val::Ident(i) => Some(i.clone()),
                    Val::Str(s) => Some(s.clone()),
                    _ => None,
                });
                let cap = vals.get(1).and_then(|v| v.as_i64()).unwrap_or(0) as u32;
                match ty {
                    Some(t) if cap >= 1 => self.pool_refs.push((t, cap, sp)),
                    _ => self.vi(sp, DiagCode::Law3Collections, "Lila.pool(Type, capacity)", "capacity is a compile-time constant >= 1"),
                }
            }
            "queue" | "Queue" | "stack" | "Stack" => {
                let is_queue = name.to_ascii_lowercase() == "queue";
                let nm = vals.first().and_then(|v| v.as_str()).map(|s| s.to_string());
                let cap = vals.get(1).and_then(|v| v.as_i64()).unwrap_or(0) as u32;
                match nm {
                    Some(n) if cap >= 1 => self.chans.push(ChanIr { name: n, cap, is_queue, span: sp }),
                    _ => self.vi(sp, DiagCode::Law3Collections, &format!("Lila.{}(name, capacity)", name.to_ascii_lowercase()), "fixed capacity — the ring is flat memory"),
                }
            }
            "arr" | "Arr" => {
                let nm = vals.first().and_then(|v| v.as_str()).map(|s| s.to_string());
                let ty = vals.get(1).and_then(|v| v.as_str()).map(|s| s.to_string());
                let cap = vals.get(2).and_then(|v| v.as_i64()).unwrap_or(0) as u32;
                match (nm, ty) {
                    (Some(n), Some(t)) if cap >= 1 => {
                        let fty = self.scalar_from_str(&t, sp);
                        let mut f = FieldIr::new(&n, fty, sp);
                        f.arr = Some(cap);
                        self.globals.push(f);
                    }
                    _ => self.vi(sp, DiagCode::Law3Collections, "Lila.arr(name, type, capacity)", "fixed capacity — flat memory"),
                }
            }
            "textSource" | "text_source" => {
                let nm = vals.first().and_then(|v| v.as_str()).map(|s| s.to_string());
                let text = vals.get(1).and_then(|v| v.as_str()).map(|s| s.to_string());
                if let (Some(n), Some(t)) = (nm, text) {
                    self.rs.texts.push((n, t));
                }
            }
            "animSource" | "anim_source" => {
                let nm = vals.first().and_then(|v| v.as_str()).map(|s| s.to_string());
                let keys = vals.get(1).and_then(|v| v.as_arr()).map(|rows| {
                    rows.iter()
                        .filter_map(|r| {
                            let a = r.as_arr()?;
                            let t = a.first()?.as_i64()? as u32;
                            let v = a.get(1)?.as_i64()? as i32;
                            Some((t, v))
                        })
                        .collect::<Vec<_>>()
                });
                if let (Some(n), Some(k)) = (nm, keys) {
                    if !k.is_empty() {
                        self.rs.anims.push((n, k));
                    }
                }
            }
            other => {
                self.vi(
                    sp,
                    DiagCode::FrontSyntax,
                    &format!("Lila.{} is not a config call", other),
                    "config calls: game/world/entities/lighting/style/render/global/pool/queue/stack/arr/textSource/animSource",
                );
            }
        }
    }

    // ---------------- config interpreters (shared by TS objects + C# attrs) ----------------

    fn apply_game_cfg(&mut self, obj: &[(String, Val)], sp: Span) {
        let get = |k: &str| obj.iter().find(|(key, _)| key.eq_ignore_ascii_case(k)).map(|(_, v)| v);
        let title = get("title").and_then(|v| v.as_str()).unwrap_or("LILA").to_string();
        let width = get("width").and_then(|v| v.as_i64()).unwrap_or(96) as u32;
        let height = get("height").and_then(|v| v.as_i64()).unwrap_or(64) as u32;
        let wrap = get("wrap").map(|v| matches!(v, Val::Bool(true))).unwrap_or(false);
        self.game = Some(GameSpec { title, width, height, wrap, span: sp });
    }

    fn apply_world_cfg(&mut self, obj: &[(String, Val)], sp: Span) {
        let get = |k: &str| obj.iter().find(|(key, _)| key.eq_ignore_ascii_case(k)).map(|(_, v)| v);
        let space = get("space").and_then(|v| v.as_str()).unwrap_or("plane_2d");
        let camera = get("camera").and_then(|v| v.as_str()).unwrap_or("locked");
        let angle = get("angle").and_then(|v| v.as_f64());
        // camera may carry the angle inline: "fixed_angle(35)"
        let (camera, inline_angle) = match camera
            .strip_suffix(')')
            .and_then(|c| c.strip_prefix("fixed_angle("))
        {
            Some(a) => ("fixed_angle", a.trim().parse::<f64>().ok()),
            None => (camera, None),
        };
        let bounds = get("bounds").and_then(|v| v.as_arr()).map(|a| {
            (
                a.first().and_then(|x| x.as_i64()).unwrap_or(0) as u32,
                a.get(1).and_then(|x| x.as_i64()).unwrap_or(0) as u32,
                a.get(2).and_then(|x| x.as_i64()).unwrap_or(0) as u32,
            )
        });
        // C# Bounds="128 96 24" string form
        let bounds = bounds.or_else(|| {
            get("bounds").and_then(|v| v.as_str()).map(|s| {
                let ns: Vec<u32> = s.split_whitespace().filter_map(|t| t.parse().ok()).collect();
                (
                    ns.first().copied().unwrap_or(0),
                    ns.get(1).copied().unwrap_or(0),
                    ns.get(2).copied().unwrap_or(0),
                )
            })
        });
        let space = self.canon_space(space, sp);
        let camera = self.canon_camera(camera, sp);
        if camera == "fixed_angle" && angle.is_none() && inline_angle.is_none() {
            self.vi(
                sp,
                DiagCode::FrontSyntax,
                "fixed_angle needs the tilt (angle: 35 / Angle = 35)",
                "the angle is part of the structural camera contract",
            );
        }
        self.rs.world = Some(WorldSpec {
            space,
            camera,
            angle: angle.or(inline_angle),
            bounds,
            span: sp,
        });
    }

    fn canon_space(&mut self, s: &str, sp: Span) -> String {
        let out = match s.to_ascii_lowercase().replace('-', "_").as_str() {
            "plane_2d" | "2d_plane" | "2d" | "plane" => "plane_2d",
            "iso_2_5d" | "2.5d_isometric" | "isometric" | "iso" => "iso_2_5d",
            "heightmap" | "height" => "heightmap",
            "voxel_grid" | "voxel" => "voxel_grid",
            "free_3d" | "3d" | "free" => "free_3d",
            other => {
                self.vi(
                    sp,
                    DiagCode::FrontSyntax,
                    &format!("unknown space topology `{}`", other),
                    "plane_2d | iso_2_5d | heightmap | voxel_grid | free_3d",
                );
                return "plane_2d".into();
            }
        };
        out.to_string()
    }

    fn canon_camera(&mut self, s: &str, sp: Span) -> String {
        let out = match s.to_ascii_lowercase().replace('-', "_").as_str() {
            "locked" | "fixed" => "locked",
            "translate_only" | "pan" => "translate_only",
            "fixed_angle" => "fixed_angle",
            "free_6dof" | "free" => "free_6dof",
            other => {
                self.vi(
                    sp,
                    DiagCode::FrontSyntax,
                    &format!("unknown camera DOF `{}`", other),
                    "locked | translate_only | fixed_angle | free_6dof",
                );
                return "locked".into();
            }
        };
        out.to_string()
    }

    fn apply_entities_cfg(&mut self, obj: &[(String, Val)], sp: Span) {
        for (name, v) in obj {
            let (class, max_n) = match v {
                Val::Arr(a) => {
                    let class = a.first().and_then(|x| x.as_str()).unwrap_or("dynamic_sprites");
                    let max_n = a.get(1).and_then(|x| x.as_i64()).unwrap_or(0) as u32;
                    (class, max_n)
                }
                Val::Str(s) => {
                    let mut it = s.split_whitespace();
                    let class = it.next().unwrap_or("dynamic_sprites");
                    let max_n = it.next().and_then(|t| t.parse().ok()).unwrap_or(0);
                    (class, max_n)
                }
                _ => ("dynamic_sprites", 0),
            };
            let class = self.canon_layer_class(class, sp);
            self.rs.layers.push(LayerSpec { name: name.clone(), class, max_n, span: sp });
        }
    }

    fn apply_layer_cfg(&mut self, obj: &[(String, Val)], sp: Span) {
        let get = |k: &str| obj.iter().find(|(key, _)| key.eq_ignore_ascii_case(k)).map(|(_, v)| v);
        let name = get("name").and_then(|v| v.as_str()).unwrap_or("layer").to_string();
        let class = get("kind").and_then(|v| v.as_str()).unwrap_or("dynamic_sprites");
        let max_n = get("max").and_then(|v| v.as_i64()).unwrap_or(0) as u32;
        let class = self.canon_layer_class(class, sp);
        self.rs.layers.push(LayerSpec { name, class, max_n, span: sp });
    }

    fn canon_layer_class(&mut self, s: &str, sp: Span) -> String {
        let out = match s.to_ascii_lowercase().replace('-', "_").as_str() {
            "static_grid" | "static" => "static_grid",
            "dynamic_meshes" | "meshes" => "dynamic_meshes",
            "analytic_fields" | "analytic" => "analytic_fields",
            "dynamic_sprites" | "sprites" => "dynamic_sprites",
            other => {
                self.vi(
                    sp,
                    DiagCode::FrontSyntax,
                    &format!("unknown layer class `{}`", other),
                    "static_grid | dynamic_meshes | analytic_fields | dynamic_sprites",
                );
                return "dynamic_sprites".into();
            }
        };
        out.to_string()
    }

    fn apply_lighting_cfg(&mut self, obj: &[(String, Val)], sp: Span) {
        let get = |k: &str| obj.iter().find(|(key, _)| key.eq_ignore_ascii_case(k)).map(|(_, v)| v);
        // sun: [-4, -8, -3, "soft_penumbra"] | "-4 -8 -3 soft"
        let sun: Option<(String, bool)> = get("sun").and_then(|v| match v {
            Val::Arr(a) => {
                let dir = a
                    .iter()
                    .take(3)
                    .filter_map(|x| x.as_i64())
                    .map(|i| i.to_string())
                    .collect::<Vec<_>>()
                    .join(" ");
                let soft = a
                    .iter()
                    .find(|x| x.as_str().is_some())
                    .and_then(|x| x.as_str())
                    .map(|s| s.starts_with("soft"))
                    .unwrap_or(false);
                Some((dir, soft))
            }
            Val::Str(s) => {
                let mut parts = s.split_whitespace();
                let d: Vec<String> = (0..3).filter_map(|_| parts.next()).map(|p| p.to_string()).collect();
                let tail = parts.next().unwrap_or("hard");
                Some((d.join(" "), tail.starts_with("soft")))
            }
            _ => None,
        });
        let lamps = get("lamps").and_then(|v| v.as_i64()).unwrap_or(0) as u32;
        self.rs.lighting = Some(LightingSpec { sun, lamps, span: sp });
    }

    fn apply_style_cfg(&mut self, obj: &[(String, Val)], sp: Span) {
        let get = |k: &str| obj.iter().find(|(key, _)| key.eq_ignore_ascii_case(k)).map(|(_, v)| v);
        let cel: Option<Vec<f64>> = get("cel").or_else(|| get("light")).and_then(|v| match v {
            Val::Arr(a) => {
                let xs: Vec<f64> = a.iter().filter_map(|x| x.as_f64()).collect();
                if xs.is_empty() {
                    None
                } else {
                    Some(xs)
                }
            }
            Val::Float(_) | Val::Int(_) => Some(vec![v.as_f64().unwrap_or(0.0)]),
            Val::Str(s) => {
                let xs: Vec<f64> = s.split_whitespace().filter_map(|t| t.parse().ok()).collect();
                if xs.is_empty() {
                    None
                } else {
                    Some(xs)
                }
            }
            _ => None,
        });
        let sun = get("sun").and_then(|v| match v {
            Val::Arr(a) => Some(a.iter().filter_map(|x| x.as_i64()).collect::<Vec<_>>()),
            Val::Str(s) => Some(s.split_whitespace().filter_map(|t| t.parse().ok()).collect::<Vec<_>>()),
            _ => None,
        });
        let fog = get("fog").and_then(|v| match v {
            Val::Arr(a) => {
                let rgb = a.first().and_then(|x| x.as_i64()).unwrap_or(0) as u32;
                let start = a.get(1).and_then(|x| x.as_f64())?;
                let end = a.get(2).and_then(|x| x.as_f64())?;
                Some((rgb, start, end))
            }
            Val::Str(s) => {
                let mut it = s.split_whitespace();
                let rgb = it.next().and_then(|t| parse_int_text(t))?;
                let start = it.next().and_then(|t| t.parse::<f64>().ok())?;
                let end = it.next().and_then(|t| t.parse::<f64>().ok())?;
                Some((rgb as u32, start, end))
            }
            _ => None,
        });
        let quantize = get("quantize").and_then(|v| v.as_i64()).map(|q| q as u32);
        let name = get("name").and_then(|v| v.as_str()).map(|s| s.to_string());
        let ramp = get("ramp").and_then(|v| match v {
            Val::Arr(a) => Some(
                a.iter()
                    .filter_map(|x| {
                        let pair = x.as_arr()?;
                        let k = pair.first()?.as_f64()?;
                        let c = pair.get(1)?.as_i64()? as u32;
                        Some((k, c))
                    })
                    .collect::<Vec<_>>(),
            ),
            Val::Str(s) => Some(
                s.split_whitespace()
                    .filter_map(|t| {
                        let (k, c) = t.split_once(':')?;
                        Some((k.parse::<f64>().ok()?, parse_int_text(c)? as u32))
                    })
                    .collect::<Vec<_>>(),
            ),
            _ => None,
        });
        self.rs.style = Some(StyleSpec { name, cel, sun, fog, quantize, ramp, span: sp });
    }

    fn apply_render_cfg(&mut self, obj: &[(String, Val)], sp: Span) {
        let get = |k: &str| obj.iter().find(|(key, _)| key.eq_ignore_ascii_case(k)).map(|(_, v)| v);
        let prims: Vec<(String, String, u32)> = match get("prims") {
            Some(Val::Arr(a)) => a
                .iter()
                .filter_map(|x| {
                    let r = x.as_arr()?;
                    let kind = r.first()?.as_str()?.to_string();
                    let arch = r.get(1)?.as_str()?.to_string();
                    let cap = r.get(2)?.as_i64()? as u32;
                    Some((kind, arch, cap))
                })
                .collect(),
            Some(Val::Str(s)) => s
                .split(';')
                .filter(|p| !p.trim().is_empty())
                .filter_map(|p| {
                    let mut it = p.trim().split_whitespace();
                    let kind = it.next()?.to_string();
                    let arch = it.next()?.to_string();
                    let cap = it.next().and_then(|t| t.parse().ok()).unwrap_or(0);
                    Some((kind, arch, cap))
                })
                .collect(),
            _ => Vec::new(),
        };
        let style = get("style").and_then(|v| v.as_str()).map(|s| s.to_string());
        let max_prims = get("maxprims").and_then(|v| v.as_i64()).map(|m| m as u32);
        let tile = get("tile").and_then(|v| v.as_i64()).map(|t| t as u32);
        self.rs.render = Some(RenderCfg { prims, style, max_prims, tile, span: sp });
    }

    fn apply_global_cfg(&mut self, obj: &[(String, Val)], sp: Span) {
        for (name, v) in obj {
            match v {
                Val::Str(t) => {
                    let fty = self.scalar_from_str(t, sp);
                    self.globals.push(FieldIr::new(name, fty, sp));
                }
                Val::Arr(a) if !a.is_empty() => {
                    // ["u16", 0] — type + default
                    let t = a.first().and_then(|x| x.as_str()).unwrap_or("fixed");
                    let fty = self.scalar_from_str(t, sp);
                    let mut f = FieldIr::new(name, fty, sp);
                    if let Some(d) = a.get(1) {
                        f.default = self.val_lit(d);
                    }
                    self.globals.push(f);
                }
                Val::Int(_) | Val::Float(_) | Val::Bool(_) => {
                    self.vi(
                        sp,
                        DiagCode::FrontSyntax,
                        &format!("global `{}` needs a type", name),
                        "Lila.global({ t: \"u16\" }) or [\"u16\", 0] for a default",
                    );
                    self.globals.push(FieldIr::new(name, FieldTy::U(16), sp));
                }
                _ => {
                    self.vi(sp, DiagCode::FrontSyntax, "bad global entry", "name: \"type\" or [\"type\", default]");
                }
            }
        }
    }

    fn scalar_from_str(&mut self, t: &str, sp: Span) -> FieldTy {
        match t {
            "fixed" | "fp" | "number" | "float" => FieldTy::Fixed,
            "f32" => FieldTy::F32,
            "f64" | "double" => FieldTy::F64,
            "bool" => FieldTy::Bool,
            "ang" => FieldTy::Ang,
            "i64" | "long" => FieldTy::I64,
            "u64" | "ulong" => FieldTy::U64,
            other => {
                if let Some(w) = other.strip_prefix('u') {
                    if let Ok(w) = w.parse::<u8>() {
                        if (1..=16).contains(&w) {
                            return FieldTy::U(w);
                        }
                    }
                }
                if let Some(w) = other.strip_prefix('s') {
                    if let Ok(w) = w.parse::<u8>() {
                        if (1..=16).contains(&w) {
                            return FieldTy::S(w);
                        }
                    }
                }
                if let Some(w) = other.strip_prefix('i') {
                    if let Ok(w) = w.parse::<u8>() {
                        if (1..=16).contains(&w) {
                            return FieldTy::S(w);
                        }
                    }
                }
                if matches!(other, "int" | "i32" | "uint" | "u32") {
                    self.vi(
                        sp,
                        DiagCode::Law2Numbers,
                        &format!("`{}` does not fit the narrow-int family (16-bit cap)", other),
                        "use u16/s16, or i64/u64 for the true 32+ range",
                    );
                } else {
                    self.vi(
                        sp,
                        DiagCode::FrontSyntax,
                        &format!("unknown scalar type `{}`", other),
                        "fixed | f32 | f64 | u1..16 | s1..16 | i64 | u64 | bool | ang",
                    );
                }
                FieldTy::U(16)
            }
        }
    }

    fn val_lit(&self, v: &Val) -> Option<Lit> {
        match v {
            Val::Int(t) => Some(Lit { text: t.clone(), kind: LitKind::Int }),
            Val::Float(t) => Some(Lit { text: t.clone(), kind: LitKind::Fix }),
            Val::Bool(b) => Some(Lit { text: b.to_string(), kind: LitKind::Bool }),
            Val::Str(s) => Some(Lit { text: s.clone(), kind: LitKind::Int }),
            _ => None,
        }
    }

    fn parse_lit(&mut self) -> Result<Option<Lit>, String> {
        match self.peek().clone() {
            Tok::Int(t) => {
                self.bump();
                Ok(Some(Lit { text: t, kind: LitKind::Int }))
            }
            Tok::Float(t) => {
                self.bump();
                Ok(Some(Lit { text: t, kind: LitKind::Fix }))
            }
            Tok::Ident(id) if id == "true" || id == "false" => {
                self.bump();
                Ok(Some(Lit { text: id, kind: LitKind::Bool }))
            }
            Tok::Punct("-") => {
                self.bump();
                match self.peek().clone() {
                    Tok::Int(t) => {
                        self.bump();
                        Ok(Some(Lit { text: format!("-{}", t), kind: LitKind::Int }))
                    }
                    Tok::Float(t) => {
                        self.bump();
                        Ok(Some(Lit { text: format!("-{}", t), kind: LitKind::Fix }))
                    }
                    _ => Err(self.hard("expected numeric default")),
                }
            }
            other => Err(self.hard(&format!("expected literal default, found {:?}", other))),
        }
    }

    fn finalize_pools(&mut self) {
        for (name, cap, sp) in std::mem::take(&mut self.pool_refs) {
            match self.entities.iter_mut().find(|e| e.name == name) {
                Some(e) => e.role = Role::Pool(cap),
                None => {
                    self.vi(
                        sp,
                        DiagCode::FrontSyntax,
                        &format!("Lila.pool({}) — no such interface declared", name),
                        "declare `interface Name { ... }` first",
                    );
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parse_ok(lang: HostLang, src: &str) -> LilaFrontIr {
        parse_host(lang, "game.ts", src).expect("parse should succeed")
    }

    fn parse_err(lang: HostLang, src: &str) -> String {
        parse_host(lang, "game.ts", src).expect_err("parse should fail")
    }

    #[test]
    fn ts_interface_lowers_to_entity_with_spans() {
        let ir = parse_ok(
            HostLang::TypeScript,
            "interface Enemy {\n  x: fixed;\n  hp: u8 = 3;\n  trail: FixedArray<fixed, 16>;\n}\n",
        );
        assert_eq!(ir.entities.len(), 1);
        let e = &ir.entities[0];
        assert_eq!(e.name, "Enemy");
        assert_eq!(e.fields[0].ty, FieldTy::Fixed);
        assert_eq!(e.fields[1].ty, FieldTy::U(8));
        assert_eq!(e.fields[1].default.as_ref().unwrap().text, "3");
        assert_eq!(e.fields[2].arr, Some(16));
        assert_eq!(e.span.line, 1);
        assert_eq!(e.fields[1].span.line, 3);
    }

    #[test]
    fn ts_config_calls_build_the_render_spec() {
        let src = r#"
            Lila.world({ space: "iso_2_5d", camera: "fixed_angle", angle: 35, bounds: [128, 96, 24] });
            Lila.entities({ terrain: ["static_grid", 2048], actors: ["dynamic_sprites", 64] });
            Lila.lighting({ sun: [-4, -8, -3, "soft_penumbra"], lamps: 4 });
            Lila.style({ light: [0.30, 0.62, 0.85], quantize: 24 });
        "#;
        let ir = parse_ok(HostLang::TypeScript, src);
        let rs = ir.render_spec.expect("render spec");
        let w = rs.world.expect("world");
        assert_eq!(w.space, "iso_2_5d");
        assert_eq!(w.camera, "fixed_angle");
        assert_eq!(w.angle, Some(35.0));
        assert_eq!(w.bounds, Some((128, 96, 24)));
        assert_eq!(rs.layers.len(), 2);
        assert_eq!(rs.layers[0].class, "static_grid");
        assert_eq!(rs.layers[0].max_n, 2048);
        let l = rs.lighting.expect("lighting");
        assert_eq!(l.sun.as_ref().unwrap().0, "-4 -8 -3");
        assert!(l.sun.as_ref().unwrap().1);
        assert_eq!(l.lamps, 4);
        assert_eq!(rs.style.unwrap().cel.unwrap().len(), 3);
    }

    #[test]
    fn ts_functions_map_the_fn_kinds() {
        let src = r#"
            interface Orb { x: fixed; }
            function init() {}
            function update() {}
            function update(e: Orb) {}
            function draw(e: Orb) {}
            function draw() {}
            function placeRock(c: u8) { return; }
        "#;
        let ir = parse_ok(HostLang::TypeScript, src);
        let kinds: Vec<FnKind> = ir.fns.iter().map(|f| f.kind).collect();
        assert_eq!(
            kinds,
            vec![
                FnKind::Init,
                FnKind::Update0,
                FnKind::UpdateEnt,
                FnKind::DrawEnt,
                FnKind::Draw0,
                FnKind::Helper
            ]
        );
        assert_eq!(ir.fns[5].lila_name, "placeRock");
    }

    #[test]
    fn law1_rejects_classes_strings_and_module_state_with_spans() {
        let err = parse_err(HostLang::TypeScript, "class Foo {\n  x: number;\n}\n");
        assert!(err.contains("law-1/state"), "{}", err);
        assert!(err.contains("--> game.ts:1:1"), "{}", err);

        let err = parse_err(HostLang::TypeScript, "let score = 0;\n");
        assert!(err.contains("module-level state"), "{}", err);

        let err = parse_err(HostLang::TypeScript, "interface E { name: string; }\n");
        assert!(err.contains("reference type"), "{}", err);
    }

    #[test]
    fn law2_rejects_32bit_ints_and_maps_math() {
        let err = parse_err(HostLang::TypeScript, "interface E { big: i32; }\n");
        assert!(err.contains("law-2/numbers"), "{}", err);
        assert!(err.contains("16"), "{}", err);

        let ir = parse_ok(HostLang::TypeScript, "function update() { let s = Math.sin(0.5); }");
        let f = &ir.fns[0];
        match &f.body[0].kind {
            FStmtKind::Let { expr, .. } => match &expr.kind {
                FExprKind::Call { name, .. } => assert_eq!(name, "sin"),
                other => panic!("expected call, got {:?}", other),
            },
            other => panic!("expected let, got {:?}", other),
        }
    }

    #[test]
    fn law2_blocks_nondeterministic_apis() {
        let err = parse_err(HostLang::TypeScript, "function update() { let t = Date.now(); }");
        assert!(err.contains("law-2/numbers"), "{}", err);
        assert!(err.contains("wall-clock"), "{}", err);

        let err = parse_err(HostLang::TypeScript, "function update() { let r = Math.random(); }");
        assert!(err.contains("Math.random"), "{}", err);

        let err = parse_err(
            HostLang::CSharp,
            "public static class S { public static void Update() { var n = DateTime.Now; } }",
        );
        assert!(err.contains("wall-clock"), "{}", err);
    }

    #[test]
    fn law3_rejects_heap_collections() {
        let err = parse_err(HostLang::TypeScript, "function update() { let a = new List<number>(); }");
        assert!(err.contains("law-3/collections"), "{}", err);

        let err = parse_err(HostLang::TypeScript, "interface E { xs: List<number>; }");
        assert!(err.contains("heap collection"), "{}", err);
    }

    #[test]
    fn ts_statements_lower_to_the_ir_shapes() {
        let src = r#"
            interface Orb { x: fixed; y: fixed; r: fixed; }
            function update() {
              let i = 0;
              while (i < 4) {
                Lila.spawn(Orb, { x: 1.0, y: 2.0, r: 0.5 });
                i = i + 1;
              }
              for (const o of Lila.all(Orb)) {
                Lila.kill(o);
              }
              for (let k = 0; k < 8; k++) {
                let q = k % 2;
              }
            }
        "#;
        let ir = parse_ok(HostLang::TypeScript, src);
        let body = &ir.fns[0].body;
        assert!(matches!(body[0].kind, FStmtKind::Let { .. }));
        assert!(matches!(body[1].kind, FStmtKind::While { .. }));
        match &body[1].kind {
            FStmtKind::While { body, .. } => match &body[0].kind {
                FStmtKind::Spawn { ty, fields } => {
                    assert_eq!(ty, "Orb");
                    assert_eq!(fields.len(), 3);
                    assert_eq!(fields[0].0, "x");
                }
                other => panic!("spawn expected, got {:?}", other),
            },
            other => panic!("while expected, got {:?}", other),
        }
        match &body[2].kind {
            FStmtKind::ForEnt { var, ty, body } => {
                assert_eq!((var.as_str(), ty.as_str()), ("o", "Orb"));
                assert!(matches!(body[0].kind, FStmtKind::Kill(_)));
            }
            other => panic!("for-ent expected, got {:?}", other),
        }
        assert!(matches!(body[3].kind, FStmtKind::ForNum { .. }));
    }

    #[test]
    fn key_usage_collects_the_atom_table() {
        let ir = parse_ok(
            HostLang::TypeScript,
            "function update() { if (Lila.key(\"left\")) { } if (Lila.key(\"fire\")) { } }",
        );
        let rs = ir.render_spec.expect("rs");
        assert!(rs.keys.contains(&"left".to_string()));
        assert!(rs.keys.contains(&"fire".to_string()));
    }

    #[test]
    fn cs_structs_attributes_and_static_classes_parse() {
        let src = r#"
            using System;

            [LilaGame(Title = "CS FRONT", Width = 96, Height = 64, Wrap = false)]
            [LilaWorld(Space = "iso_2_5d", Camera = "fixed_angle", Angle = 35, Bounds = "128 96 24")]
            [LilaLayer(Name = "terrain", Kind = "static_grid", Max = 2048)]
            [LilaLighting(Sun = "-4 -8 -3 soft_penumbra", Lamps = 4)]
            [LilaStyle(Cel = "0.30 0.62 0.85", Sun = "1 2 1", Quantize = 24)]

            public struct Enemy {
                public fixed x;
                public u8 hp = 3;
            }

            [LilaPool(Capacity = 256)]
            public struct Trail {
                public fixed px;
                public u8 life = 30;
            }

            public static class Systems {
                public static u16 t = 0;
                public static fixed aim = 48.0;

                public static void Init() {
                    Lila.Spawn(new Enemy { x = 1.0, hp = 5 });
                }
                public static void Update(ref Enemy e) {
                    e.x = e.x + 1.5;
                    t = t + 1;
                }
                public static void Draw(in Enemy e) {
                    Lila.Drawq("orbs", e.x, 1.0, 2.0, 0.5, 0, 0x8844CCFF);
                }
            }
        "#;
        let ir = parse_ok(HostLang::CSharp, src);
        assert_eq!(ir.game.as_ref().unwrap().title, "CS FRONT");
        let rs = ir.render_spec.expect("rs");
        assert_eq!(rs.world.as_ref().unwrap().space, "iso_2_5d");
        assert_eq!(rs.layers[0].max_n, 2048);
        assert_eq!(ir.entities.len(), 2);
        assert!(matches!(ir.entities[1].role, Role::Pool(256)));
        assert_eq!(ir.globals.len(), 2);
        assert_eq!(ir.globals[0].ty, FieldTy::U(16));
        let kinds: Vec<FnKind> = ir.fns.iter().map(|f| f.kind).collect();
        assert_eq!(kinds, vec![FnKind::Init, FnKind::UpdateEnt, FnKind::DrawEnt]);
        match &ir.fns[0].body[0].kind {
            FStmtKind::Spawn { ty, fields } => {
                assert_eq!(ty, "Enemy");
                assert_eq!(fields.len(), 2);
            }
            other => panic!("spawn expected, got {:?}", other),
        }
        match &ir.fns[2].body[0].kind {
            FStmtKind::DrawQ { arch, args } => {
                assert_eq!(arch, "orbs");
                assert_eq!(args.len(), 6);
            }
            other => panic!("drawq expected, got {:?}", other),
        }
    }

    #[test]
    fn cs_foreach_and_math_map() {
        let src = r#"
            public struct Orb { public fixed x; }
            public static class S {
                public static void Update() {
                    foreach (var o in Lila.All<Orb>()) {
                        var d = Math.Abs(o.x);
                    }
                }
            }
        "#;
        let ir = parse_ok(HostLang::CSharp, src);
        match &ir.fns[0].body[0].kind {
            FStmtKind::ForEnt { var, ty, .. } => {
                assert_eq!((var.as_str(), ty.as_str()), ("o", "Orb"));
            }
            other => panic!("foreach expected, got {:?}", other),
        }
    }

    #[test]
    fn closures_are_law1_rejections() {
        let err = parse_err(HostLang::TypeScript, "function update() { let f = (x) => x; }");
        assert!(err.contains("closure"), "{}", err);
    }
}
