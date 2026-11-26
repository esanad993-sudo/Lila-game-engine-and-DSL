import re

ROOT = '/home/z/my-project/lila_src/lila_engine/'
SPEC = ROOT + 'spec/render_spec.toml'


def strip_c_comments(src):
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
        if '{' in t:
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
        if t.startswith('static inline'):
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

spec = open(SPEC).read()

# 1) normalize the 4 aot blocks: move `module` AFTER `zig` (schema order)
spec = re.sub(
    r'\[\[host_intrinsic\]\]\nname(\s*=\s*"(lila_aot_[a-z0-9_]+)"\n)module(\s*=\s*"lila_aot_bridge"\n)zig(\s*=\s*"[^"]*")',
    lambda m: '[[host_intrinsic]]\nname' + m.group(1) + 'zig' + m.group(4) + '\nmodule' + m.group(3).rstrip('\n'),
    spec)

# 2) rewrite every public flag to the final broad decl set
pat = re.compile(r'(?P<head>\[\[host_intrinsic\]\]\nname\s*=\s*"(?P<name>lila_[a-z0-9_]+)"\nzig[^\n]*\n(?:module[^\n]*\n)?)(?P<old>public = (?:true|false))')
spec, n = pat.subn(lambda m: m.group('head') + 'public = ' + ('true' if m.group('name') in names else 'false'), spec)
open(SPEC, 'w').write(spec)
print('patched', n, 'public flags; final public set =', len(names))

# verify
cur = {name: (flag == 'true') for name, flag in re.findall(
    r'\[\[host_intrinsic\]\]\nname\s*=\s*"(lila_[a-z0-9_]+)"\n(?:zig[^\n]*\n)(?:module[^\n]*\n)?public = (true|false)', spec)}
print('spec blocks:', len(cur), 'spec public:', sum(1 for v in cur.values() if v))
print('spec_public_minus_decls:', sorted(n2 for n2, v in cur.items() if v and n2 not in names))
print('decls_minus_spec_public:', sorted(n2 for n2 in names if n2 in cur and not cur[n2]))
print('decls_not_in_spec:', sorted(n2 for n2 in names if n2 not in cur))
