import re
spec = open('/home/z/my-project/lila_src/lila_engine/spec/render_spec.toml', 'rb').read().decode()
# byte-level proof
idx = spec.find('host_intrinsic')
print('first idx:', idx, 'bytes:', repr(spec[idx-4:idx+20]) if idx > 0 else 'NOT FOUND')
print('literal count:', spec.count('[[host_intrinsic]]'))
pat = re.compile(r'\[\[host_intrinsic\]\]\nname\s*=\s*"(lila_[a-z0-9_]+)"\n(.*?)(?=\n\[\[|\Z)', re.S)
rows = pat.findall(spec)
print('parsed rows:', len(rows))
