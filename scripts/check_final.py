import re

ROOT = '/home/z/my-project/lila_src/lila_engine/'
SPEC = ROOT + 'spec/render_spec.toml'


def strip_c_comments(src):
    """Remove /* ... */ (multi-line) and // comments; keep newlines so
    physical lines stay addressable. Strings don't occur in these decls."""
    out = []
    i = 0
    n = len(src)
    in_bc = False
    while i < n:
        c = src[i]
        if in_bc:
            if c == '\n':
                out.append('\n')
            if src.startswith('*/', i):
                in_bc = False
                i += 2
                continue
            i += 1
            continue
        if src.startswith('/*', i):
            in_bc = True
            i += 2
            continue
        if src.startswith('//', i):
            j = src.find('\n', i)
            i = n if j < 0 else j
            continue
        out.append(c)
        i += 1
    return ''.join(out)


def logical_decls(path):
    src = strip_c_comments(open(path).read())
    logical = []
    buf = None
    for raw in src.split('\n'):
        t = raw.strip()
        if not t:
            continue
        if '{' in t:  # function definitions (static inline helpers) — not decls
            continue
        noise = t[0] in '*/#}'
        if buf is not None:
            if not noise:
                buf = buf + ' ' + t
                if t.endswith(';'):
                    logical.append(buf)
                    buf = None
            continue
        if noise:
            continue
        if t.startswith('static inline'):  # header-only helpers: no export, no row
            continue
        if 'lila_' not in t or '(' not in t:
            continue
        if t.endswith(';'):
            logical.append(t)
        else:
            buf = t
    return logical


def decl_name(lg):
    open_ = lg.find('(')
    if open_ < 0:
        return None
    end = open_
    while end > 0 and lg[end - 1] in ' \t*':
        end -= 1
    start = end
    while start > 0 and (lg[start - 1].isalnum() or lg[start - 1] == '_'):
        start -= 1
    name = lg[start:end]
    return name if name.startswith('lila_') else None


names = set()
for lg in logical_decls(ROOT + 'hosting/include/lila.h'):
    n = decl_name(lg)
    if n:
        names.add(n)
print('final broad decl count:', len(names))
print('has q_to_f (should be False):', 'lila_q_to_f' in names)

spec = open(SPEC).read()
pat = re.compile(r'\[\[host_intrinsic\]\]\nname\s*=\s*"(lila_[a-z0-9_]+)"\n(?:zig[^\n]*\n)(?:module[^\n]*\n)?public = (true|false)')
cur = {name: (flag == 'true') for name, flag in pat.findall(spec)}
print('spec blocks:', len(cur), 'spec public:', sum(1 for v in cur.values() if v))
print('spec_public_minus_decls:', sorted(n for n, v in cur.items() if v and n not in names))
print('decls_minus_spec_public:', sorted(n for n in names if n in cur and not cur[n]))
print('decls_not_in_spec:', sorted(n for n in names if n not in cur))
