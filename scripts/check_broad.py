import re

ROOT = '/home/z/my-project/lila_src/lila_engine/'
SPEC = ROOT + 'spec/render_spec.toml'


def strip_tc(t):
    if t.endswith('*/') and '/*' in t:
        t = t[:t.rfind('/*')].rstrip()
    return t


def broad_decls(path):
    """Logical decl lines of lila.h: LILA_API and plain extern-C decls,
    multi-line joined, trailing comments stripped, comment/preproc noise
    excluded. Each yielded line ENDS with ';' and contains the name."""
    src = open(path).read()
    logical = []
    buf = None  # (joined_text,) of an unterminated decl
    for raw in src.split('\n'):
        t = strip_tc(raw.strip())
        if not t:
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
for lg in broad_decls(ROOT + 'hosting/include/lila.h'):
    n = decl_name(lg)
    if n:
        names.add(n)
print('broad strict decl count:', len(names))

spec = open(SPEC).read()
pat = re.compile(r'\[\[host_intrinsic\]\]\nname\s*=\s*"(lila_[a-z0-9_]+)"\n(?:zig[^\n]*\n)(?:module[^\n]*\n)?public = (true|false)')
cur = {name: (flag == 'true') for name, flag in pat.findall(spec)}
print('spec blocks:', len(cur), 'spec public:', sum(1 for v in cur.values() if v))
print('spec_public_minus_decls:', sorted(n for n, v in cur.items() if v and n not in names))
print('decls_minus_spec_public:', sorted(n for n in names if n in cur and not cur[n]))
print('decls_not_in_spec:', sorted(n for n in names if n not in cur))
