import os, re, glob
best = {}
for f in os.listdir('.'):
    m = re.match(r'^(.*) \((\d+)\)(\.[^.]+)?$', f)
    if m:
        base = m.group(1) + (m.group(3) or '')
        n = int(m.group(2))
        if base not in best or n > best[base][0]:
            best[base] = (n, f)
for base, (n, f) in best.items():
    os.replace(f, base)
    print('renamed', f, '->', base)
for f in os.listdir('.'):
    if re.match(r'^.* \(\d+\)(\.[^.]+)?$', f):
        os.remove(f)
