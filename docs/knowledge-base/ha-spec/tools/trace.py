import json, sys, os
def r(v):
    if isinstance(v, dict):
        if '#bigint' in v: return v['#bigint']
        if '#set' in v: return '{' + ','.join(sorted(r(x) for x in v['#set'])) + '}'
        if '#tup' in v: return '(' + ','.join(r(x) for x in v['#tup']) + ')'
        if '#map' in v: return '{' + ','.join(sorted(r(k) + ':' + r(x) for k, x in v['#map'])) + '}'
        if 'tag' in v and 'value' in v:
            if v['tag'] == 'Some': return r(v['value'])
            if v['tag'] == 'None': return '-'
            return v['tag']
        if set(v) == {'net', 'height', 'build', 'prev'}:
            n = r(v['net']); return 'C%sb%s' % (r(v['height']), r(v['build'])) + ('' if n == '0' else '@' + n)
        return '<' + ' '.join('%s=%s' % (k, r(x)) for k, x in sorted(v.items())) + '>'
    if isinstance(v, list): return '[' + ','.join(r(x) for x in v) + ']'
    return str(v)
def flat(v, path, out):
    if isinstance(v, dict) and '#map' in v:
        for k, x in v['#map']: flat(x, path + '.' + r(k), out)
    elif isinstance(v, dict) and not any(k.startswith('#') for k in v) and 'tag' not in v and set(v) != {'net', 'height', 'build', 'prev'}:
        for k, x in v.items(): flat(x, path + '.' + k, out)
    else: out[path] = r(v)
d = json.load(open(sys.argv[1]))
prev = None
if os.environ.get('LAST'):
    cur = {}
    for var in d['vars']: flat(d['states'][-1][var], var, cur)
    print('-- last state (non-default):')
    for k in sorted(cur):
        if 'ghost' in k and not any(x in k for x in ('lost','answers')): continue
        if cur[k] in ('-', '{}', '[]', 'False', 'Pending') and ('slots' in k or 'hung' in k or 'cut' in k or 'pushes' in k or 'hidden' in k): continue
        print('   ', k.replace('w.nodes.', '').replace('w.', '').split('::')[-1], '=', cur[k])
    sys.exit(0)
for i, st in enumerate(d['states']):
    cur = {}
    for var in d['vars']: flat(st[var], var, cur)
    if prev is None: print('[0] init')
    else:
        ch = ['%s: %s -> %s' % (k.replace('w.nodes.', '').replace('w.', ''), prev.get(k), cur[k]) for k in sorted(cur) if prev.get(k) != cur[k]]
        print('[%d] ' % i + '\n    '.join(ch))
    prev = cur
