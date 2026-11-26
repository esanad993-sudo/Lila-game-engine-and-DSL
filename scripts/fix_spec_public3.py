import re

ROOT = '/home/z/my-project/lila_src/lila_engine/'
SPEC = ROOT + 'spec/render_spec.toml'


def strip_trailing_comment(t):
    if t.endswith('*/') and '/*' in t:
        t = t[:t.rfind('/*')].rstrip()
    return t


def broad_decls(path):
    src = open(path).read()
    logical = []
    open_start = None
    for raw in src.split('\n'):
        t = strip_trailing_comment(raw.strip())
        if not t:
            continue
        noise = t[0] in '*/#}'
        if open_start is not None:
            if not noise and t.endswith(';'):
                logical.append(raw)
                open_start = None
            continue
        if noise:
            continue
        if 'lila_' not in t or '(' not in t:
            continue
        if t.endswith(';'):
            logical.append(raw)
        else:
            open_start = raw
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
    n = decl_name(strip_trailing_comment(lg.strip()))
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

# patch public flags to the broad decl set
pat2 = re.compile(r'(?P<head>\[\[host_intrinsic\]\]\nname\s*=\s*"(?P<name>lila_[a-z0-9_]+)"\n(?:zig[^\n]*\n)(?P<mod>module[^\n]*\n)?)(?P<old>public = (?:true|false))')
fixed, n = pat2.subn(lambda m: m.group('head') + ('public = ' + ('true' if m.group('name') in names else 'false')), spec)
open(SPEC, 'w').write(fixed)
print('patched', n, 'public flags')

# append the 4 lila_aot_bridge entries (declared in lila.h, exported by the bridge module)
AOT = [
    ('lila_aot_install',
     'fn ([*]const ?*const fn (*lila_aot_bridge.LilaState) callconv(.c) void, u32) callconv(.c) void',
     'install the AOT fn table (guarded: cart hash must match unless table matches the interpreter)'),
    ('lila_aot_install_for_cart',
     'fn ([*]const ?*const fn (*lila_aot_bridge.LilaState) callconv(.c) void, u32, u64) callconv(.c) i32',
     'guarded install for a specific cart hash (0 = ok, else a named error)'),
    ('lila_aot_installed',
     'fn () callconv(.c) u32',
     'the installed table length (0 = none)'),
    ('lila_aot_uninstall',
     'fn () callconv(.c) void',
     'drop the AOT table (the interpreter owns everything again)'),
]
blocks = []
for name, zig, doc in AOT:
    blocks.append(f'''
[[host_intrinsic]]
name   = "{name}"
module = "lila_aot_bridge"
zig    = "{zig}"
public = true
group  = "aot_install_guarded"
doc    = "{doc}"
'''.rstrip())
open(SPEC, 'a').write('\n' + '\n\n'.join(blocks) + '\n')
print('appended', len(AOT), 'lila_aot_bridge rows')
