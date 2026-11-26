import re

ROOT = '/home/z/my-project/lila_src/lila_engine/'

def logical_decls(path):
    """Join multi-line decls; yield logical lines that END with ';'."""
    src = open(path).read()
    lines = src.split('\n')
    logical = []
    buf = None
    for ln in lines:
        t = ln.strip()
        if buf is None:
            if not t:
                continue
            # comment / preprocessor / brace-only lines never start a decl
            if t.startswith(('*', '/*', '//', '#', '}')):
                continue
            if t.endswith(';'):
                logical.append(t)
            elif '(' in t and not t.endswith(','):
                # maybe a multi-line decl start (ends with ',' keeps joining too)
                buf = t
            elif t.endswith(','):
                buf = t
            else:
                # continuation-less non-decl (extern "C" { etc.) — skip
                pass
        else:
            buf += ' ' + t
            if t.endswith(';'):
                logical.append(buf)
                buf = None
    if buf:
        logical.append(buf)
    return logical

def decl_name(lg):
    """the lila_ identifier immediately before the FIRST '(' — a function decl."""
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
    if name.startswith('lila_'):
        return name
    return None

h = logical_decls(ROOT + 'hosting/include/lila.h')
names = set()
for lg in h:
    n = decl_name(lg)
    if n:
        names.add(n)
print('broad strict decl count:', len(names))

spec = open(ROOT + 'spec/render_spec.toml').read()
pat = re.compile(r'\[\[host_intrinsic\]\]\nname\s*=\s*"(lila_[a-z0-9_]+)"\n(?:zig[^\n]*\n)public = (true|false)')
cur = {name: (flag == 'true') for name, flag in pat.findall(spec)}
print('spec blocks:', len(cur), 'spec public:', sum(1 for v in cur.values() if v))
print('spec_public_minus_decls:', sorted(n for n, v in cur.items() if v and n not in names))
print('decls_minus_spec_public:', sorted(n for n in names if not cur.get(n, False)))
print('decls_not_in_spec:', sorted(n for n in names if n not in cur))

# patch public flags to the broad decl set
def fix(m):
    name = m.group('name')
    flag = 'true' if name in names else 'false'
    return m.group('head') + 'public = ' + flag

pat2 = re.compile(r'(?P<head>\[\[host_intrinsic\]\]\nname\s*=\s*"(?P<name>lila_[a-z0-9_]+)"\n(?:zig[^\n]*\n))public = (?P<flag>true|false)')
fixed, n = pat2.subn(fix, spec)
open(ROOT + 'spec/render_spec.toml', 'w').write(fixed)
print('patched', n, 'public flags to the broad decl set')
