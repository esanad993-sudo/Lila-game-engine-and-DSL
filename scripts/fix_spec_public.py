import re

ROOT = '/home/z/my-project/lila_src/lila_engine/'
SPEC = ROOT + 'spec/render_spec.toml'
spec = open(SPEC).read()

h = open(ROOT + 'hosting/include/lila.h').read()
strict_h = set()
for ln in h.splitlines():
    if 'LILA_API' in ln:
        m = re.search(r'\b(lila_[a-z0-9_]+)\s*\(', ln)
        if m:
            strict_h.add(m.group(1))

def fix(m):
    name = m.group('name')
    flag = 'true' if name in strict_h else 'false'
    return m.group('head') + 'public = ' + flag

# only touch public flags inside host_intrinsic blocks
pat = re.compile(r'(?P<head>\[\[host_intrinsic\]\]\nname\s*=\s*"(?P<name>lila_[a-z0-9_]+)"\n(?:zig[^\n]*\n))public = (?P<flag>true|false)')
fixed, n = pat.subn(fix, spec)
open(SPEC, 'w').write(fixed)
print('rewrote', n, 'public flags; strict set =', len(strict_h))
