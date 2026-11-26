//! front/host_lex.rs — the shared C-family lexer for the deterministic
//! host subsets (TypeScript + C#).
//!
//! Both frontends lex IDENTICALLY at the token level (idents, numbers,
//! strings, C comments, C punctuation) — only the parser's dialect table
//! differs. Every token carries its (line, col) so every frontend
//! diagnostic points at the exact host position. In production the same
//! span discipline is provided by the native parser (oxc for TS, Roslyn
//! for C#); this hand lexer is the offline, dependency-free stand-in that
//! keeps the mapping LAWS identical.

#[derive(Debug, Clone, PartialEq)]
pub enum Tok {
    Ident(String),
    Str(String),
    /// integer literal, text kept verbatim (hex stays `0x...`)
    Int(String),
    /// float literal (`1.25`, `4.0`), text kept verbatim
    Float(String),
    Punct(&'static str),
    Eof,
}

#[derive(Debug, Clone)]
pub struct LexTok {
    pub tok: Tok,
    pub line: u32,
    pub col: u32,
}

/// Multi-char punctuation, longest first (the matcher tries in order).
const PUNCTS: &[&str] = &[
    "<<=", ">>=", "==", "!=", "<=", ">=", "&&", "||", "+=", "-=", "*=", "/=", "%=", "&=", "|=",
    "^=", "<<", ">>", "=>", "->", "++", "--", "(", ")", "{", "}", "[", "]", ";", ",", ":", ".", "?", "!",
    "~", "+", "-", "*", "/", "%", "<", ">", "=", "&", "|", "^",
];

pub struct HostLexer<'a> {
    src: &'a [u8],
    pos: usize,
    line: u32,
    col: u32,
}

impl<'a> HostLexer<'a> {
    pub fn new(text: &'a str) -> Self {
        HostLexer { src: text.as_bytes(), pos: 0, line: 1, col: 1 }
    }

    fn peek(&self) -> u8 {
        *self.src.get(self.pos).unwrap_or(&0)
    }

    fn peek2(&self) -> u8 {
        *self.src.get(self.pos + 1).unwrap_or(&0)
    }

    fn bump(&mut self) -> u8 {
        let c = self.peek();
        self.pos += 1;
        if c == b'\n' {
            self.line += 1;
            self.col = 1;
        } else if c != 0 {
            self.col += 1;
        }
        c
    }

    fn skip_trivia(&mut self) {
        loop {
            let c = self.peek();
            if c == b' ' || c == b'\t' || c == b'\r' || c == b'\n' {
                self.bump();
            } else if c == b'/' && self.peek2() == b'/' {
                while self.pos < self.src.len() && self.peek() != b'\n' {
                    self.bump();
                }
            } else if c == b'/' && self.peek2() == b'*' {
                let (l, c0) = (self.line, self.col);
                self.bump();
                self.bump();
                let mut closed = false;
                while self.pos < self.src.len() {
                    if self.peek() == b'*' && self.peek2() == b'/' {
                        self.bump();
                        self.bump();
                        closed = true;
                        break;
                    }
                    self.bump();
                }
                if !closed {
                    self.err(l, c0, "unterminated block comment");
                }
            } else {
                break;
            }
        }
    }

    fn err(&self, line: u32, col: u32, msg: &str) -> ! {
        panic!("lex error at line {}:{}: {} (host lexer)", line, col, msg);
    }

    fn is_ident_start(c: u8) -> bool {
        c.is_ascii_alphabetic() || c == b'_'
    }

    fn is_ident_cont(c: u8) -> bool {
        c.is_ascii_alphanumeric() || c == b'_'
    }

    /// Tokenize the whole file. Panics on malformed input (the deterministic
    /// subset fixtures are controlled; a panic is a loud lexer bug).
    pub fn tokenize(text: &'a str) -> Vec<LexTok> {
        let mut lx = HostLexer::new(text);
        let mut out = Vec::new();
        loop {
            lx.skip_trivia();
            let (line, col) = (lx.line, lx.col);
            if lx.pos >= lx.src.len() {
                out.push(LexTok { tok: Tok::Eof, line, col });
                return out;
            }
            let c = lx.peek();
            if Self::is_ident_start(c) {
                let start = lx.pos;
                while lx.pos < lx.src.len() && Self::is_ident_cont(lx.peek()) {
                    lx.bump();
                }
                let s = std::str::from_utf8(&lx.src[start..lx.pos]).unwrap_or("");
                out.push(LexTok { tok: Tok::Ident(s.to_string()), line, col });
            } else if c == b'"' {
                out.push(LexTok { tok: Tok::Str(lx.lex_string()), line, col });
            } else if c.is_ascii_digit() {
                out.push(LexTok { tok: lx.lex_number(), line, col });
            } else {
                // punctuation (longest match first)
                let rest = &lx.src[lx.pos..];
                let mut matched = None;
                for p in PUNCTS {
                    if rest.starts_with(p.as_bytes()) {
                        matched = Some(*p);
                        break;
                    }
                }
                match matched {
                    Some(p) => {
                        for _ in 0..p.chars().count() {
                            lx.bump();
                        }
                        out.push(LexTok { tok: Tok::Punct(p), line, col });
                    }
                    None => lx.err(line, col, "unexpected character"),
                }
            }
        }
    }

    fn lex_string(&mut self) -> String {
        self.bump(); // opening quote
        let mut out = String::new();
        while self.pos < self.src.len() {
            let c = self.peek();
            if c == b'"' {
                self.bump();
                return out;
            }
            if c == b'\n' {
                self.err(self.line, self.col, "unterminated string");
            }
            if c == b'\\' {
                self.bump();
                let e = self.bump();
                out.push(match e {
                    b'n' => '\n',
                    b't' => '\t',
                    b'r' => '\r',
                    b'"' => '"',
                    b'\\' => '\\',
                    b'0' => '\0',
                    other => other as char,
                });
            } else {
                // copy one UTF-8 char wholesale
                let start = self.pos;
                self.bump();
                while self.pos < self.src.len() && (self.peek() & 0xC0) == 0x80 {
                    self.bump();
                }
                out.push_str(std::str::from_utf8(&self.src[start..self.pos]).unwrap_or(""));
            }
        }
        self.err(self.line, self.col, "unterminated string");
    }

    fn lex_number(&mut self) -> Tok {
        let start = self.pos;
        let mut is_float = false;
        let mut is_hex = false;
        if self.peek() == b'0' && (self.peek2() == b'x' || self.peek2() == b'X') {
            is_hex = true;
            self.bump();
            self.bump();
            while self.pos < self.src.len() && self.peek().is_ascii_hexdigit() {
                self.bump();
            }
        } else {
            while self.pos < self.src.len() && self.peek().is_ascii_digit() {
                self.bump();
            }
            if self.peek() == b'.' && self.peek2().is_ascii_digit() {
                is_float = true;
                self.bump();
                while self.pos < self.src.len() && self.peek().is_ascii_digit() {
                    self.bump();
                }
            } else if self.peek() == b'.' && !Self::is_ident_start(self.peek2()) && self.peek2() != b'.' {
                // trailing dot float: `4.` (C# style) — consume the dot
                is_float = true;
                self.bump();
            }
            if self.peek() == b'e' || self.peek() == b'E' {
                let save = self.pos;
                self.bump();
                if self.peek() == b'+' || self.peek() == b'-' {
                    self.bump();
                }
                if self.peek().is_ascii_digit() {
                    is_float = true;
                    while self.pos < self.src.len() && self.peek().is_ascii_digit() {
                        self.bump();
                    }
                } else {
                    self.pos = save; // not an exponent — an ident follows
                }
            }
        }
        // consume numeric suffixes (C# `u`, `l`, `f`, `d`, `m`): the LILA
        // value model decides the width, the suffix is host spelling only.
        // NEVER for hex — every hex digit is a valid suffix char.
        let num_end = self.pos;
        if !is_hex {
            while self.pos < self.src.len()
                && matches!(self.peek(), b'u' | b'U' | b'l' | b'L' | b'f' | b'F' | b'd' | b'D' | b'm' | b'M')
            {
                self.bump();
            }
        }
        // reject TS BigInt `1n` — BigInts are not a LILA number family
        if self.pos < self.src.len() && self.peek() == b'n' && self.src[start].is_ascii_digit() {
            self.err(self.line, self.col, "BigInt literals are not in the deterministic subset");
        }
        let text = std::str::from_utf8(&self.src[start..num_end]).unwrap_or("0").to_string();
        if is_float {
            Tok::Float(text)
        } else {
            Tok::Int(text)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn lex(text: &str) -> Vec<Tok> {
        HostLexer::tokenize(text).into_iter().map(|t| t.tok).collect()
    }

    #[test]
    fn idents_numbers_and_puncts() {
        let toks = lex("let x1 = 0x88FF + 1.25;");
        assert_eq!(
            toks,
            vec![
                Tok::Ident("let".into()),
                Tok::Ident("x1".into()),
                Tok::Punct("="),
                Tok::Int("0x88FF".into()),
                Tok::Punct("+"),
                Tok::Float("1.25".into()),
                Tok::Punct(";"),
                Tok::Eof
            ]
        );
    }

    #[test]
    fn line_and_col_are_tracked() {
        let toks = HostLexer::tokenize("let a = 1;\nlet b = 2;");
        let b = &toks[6]; // the `b` ident on line 2
        assert_eq!((b.line, b.col), (2, 5));
    }

    #[test]
    fn comments_and_strings() {
        let toks = lex("// line comment\nlet s = \"hi\\nthere\"; /* block */");
        assert_eq!(toks[3], Tok::Str("hi\nthere".into()));
        assert_eq!(toks[4], Tok::Punct(";"));
    }

    #[test]
    fn compound_operators_match_longest_first() {
        let toks = lex("a <<= 2; b == c; d => e; f <= g;");
        assert_eq!(toks[1], Tok::Punct("<<="));
        assert_eq!(toks[5], Tok::Punct("=="));
        assert_eq!(toks[9], Tok::Punct("=>"));
        assert_eq!(toks[13], Tok::Punct("<="));
    }

    #[test]
    fn csharp_suffixes_are_stripped() {
        let toks = lex("var t = 12u; var f = 1.5f; var big = 100L;");
        assert_eq!(toks[3], Tok::Int("12".into()));
        assert_eq!(toks[8], Tok::Float("1.5".into()));
        assert_eq!(toks[13], Tok::Int("100".into()));
    }

    #[test]
    fn trailing_dot_float() {
        assert_eq!(lex("x = 4.;")[2], Tok::Float("4.".into()));
        // member access is NOT a float: `a.b` stays ident-punct-ident
        assert_eq!(lex("a.b")[0], Tok::Ident("a".into()));
        assert_eq!(lex("a.b")[1], Tok::Punct("."));
    }
}
