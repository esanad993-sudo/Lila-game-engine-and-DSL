import re

ROOT = '/home/z/my-project/lila_src/lila_engine/'
spec = open(ROOT + 'spec/render_spec.toml').read()

pat = re.compile(r'\[\[host_intrinsic\]\]\nname\s*=\s*"(lila_[a-z0-9_]+)"\n(.*?)(?=\n\[\[|\Z)', re.S)
spec_pub, spec_cs, spec_all = set(), set(), {}
for name, body in pat.findall(spec):
    spec_all[name] = body
    if re.search(r'^public\s*=\s*true', body, re.M):
        spec_pub.add(name)
    if re.search(r'^cs\s*=\s*true', body, re.M):
        spec_cs.add(name)

h = open(ROOT + 'hosting/include/lila.h').read()
strict_h = set()
for ln in h.splitlines():
    if 'LILA_API' in ln:
        m = re.search(r'\b(lila_[a-z0-9_]+)\s*\(', ln)
        if m:
            strict_h.add(m.group(1))

cs = open(ROOT + 'hosting/unity/LilaBridge.cs').read()
strict_cs = set()
for ln in cs.splitlines():
    if 'DllImport' in ln:
        m = re.search(r'\b(lila_[a-z0-9_]+)\s*\(', ln)
        if m:
            strict_cs.add(m.group(1))

print('spec blocks:', len(spec_all), 'spec public:', len(spec_pub), 'strict header:', len(strict_h))
print('spec cs:', len(spec_cs), 'strict cs:', len(strict_cs))
fp = spec_pub - strict_h
fn_ = strict_h - spec_pub
fc = spec_cs - strict_cs
fnc = strict_cs - spec_cs
print('spec_public_minus_header:', sorted(fp))
print('header_minus_spec_public:', sorted(fn_))
print('spec_cs_minus_strict:', sorted(fc))
print('strict_cs_minus_spec:', sorted(fnc))
