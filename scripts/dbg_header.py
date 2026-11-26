ROOT = '/home/z/my-project/lila_src/lila_engine/'
src = open(ROOT + 'hosting/include/lila.h').read()
targets = ['lila_mosaic_build', 'lila_pool_fwidth', 'lila_pool_fields', 'lila_mem_mb',
           'lila_mosaic_frame', 'lila_aot_install', 'lila_state_hash', 'lila_frame', 'lila_abi_version']
for t in targets:
    hits = []
    for i, ln in enumerate(src.split('\n')):
        if t + '(' in ln:
            hits.append((i + 1, ln.strip()[:100]))
    print(f'--- {t}: {len(hits)} hits')
    for ln_no, text in hits[:3]:
        print(f'  {ln_no}: {text}')
