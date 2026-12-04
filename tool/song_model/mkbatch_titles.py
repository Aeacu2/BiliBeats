"""Labelling batches from the unlabelled titles (data/titles.jsonl.gz), for Haiku.
python3 mkbatch_titles.py N [--size 110]   -> N new batches in label_haiku/tNNN.task.txt
python3 mkbatch_titles.py --dev            -> the validation set as batches (to measure the labeller)"""
import argparse, gzip, json, os, random, re
S = os.path.dirname(os.path.abspath(__file__))
D, L = S + '/data', S + '/label_haiku'
os.makedirs(L, exist_ok=True)
MUSIC = re.compile(r'翻唱|cover|音乐|歌|演唱|live|mv|弹唱|合唱|ost|主题曲|单曲|专辑|纯享|现场|钢琴|吉他|vocal|原创|舞台', re.I)


def line(i, r):
    m = r.get('music')
    if m and m.get('t'):
        m = m['t'] + ('|' + '/'.join(m.get('a') or []) if m.get('a') else '')
    o = {'i': i, 't': r['title'], 'u': r['up'], 'd': r['dur'], 'g': (r.get('tags') or [])[:5]}
    if m: o['m'] = m
    return json.dumps(o, ensure_ascii=False, separators=(',', ':'))


def write(name, chunk, state):
    out = f'{L}/{name}.out.jsonl'
    with open(S + '/prompt_lean.txt', encoding='utf-8') as f:
        prompt = f.read()
    body = prompt.replace('{OUT}', out).replace('{N}', str(len(chunk)))
    body += '\n=== 数据 ===\n' + '\n'.join(line(k + 1, r) for k, r in enumerate(chunk)) + '\n'
    with open(f'{L}/{name}.task.txt', 'w', encoding='utf-8') as f:
        f.write(body)
    state[name] = [r['bvid'] for r in chunk]
    print(f'{L}/{name}.task.txt', len(chunk))


def candidates():
    """Videos that look like music, in a fixed random order; one in ten is anything else, for the negatives."""
    def jl(p):
        with open(p, encoding='utf-8') as f:
            return [json.loads(l) for l in f if l.strip()]

    with open(D + '/dev.json', encoding='utf-8') as f:
        dev_rows = json.load(f)
    hold = {r['bvid'] for r in dev_rows} | {r['bvid'] for p in ('/test121.jsonl', '/train.jsonl') for r in jl(D + p)}
    music, other, seen = [], [], set()
    with gzip.open(D + '/titles.jsonl.gz', 'rt', encoding='utf-8') as gf:
        for l in gf:
            r = json.loads(l)
            if r['bvid'] in hold or r['bvid'] in seen or not 45 <= r['dur'] <= 900: continue
            seen.add(r['bvid'])
            (music if '《' in r['title'] or MUSIC.search(r['title'] + ' ' + ' '.join(r.get('tags') or [])) else other).append(r)
    rng = random.Random(0); rng.shuffle(music); rng.shuffle(other)
    out = []
    while music:
        out += music[:9] + other[:1]; music, other = music[9:], other[1:]
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('count', nargs='?', type=int)
    ap.add_argument('--size', type=int, default=110)
    ap.add_argument('--dev', action='store_true')
    args = ap.parse_args()
    if not args.dev and args.count is None:
        ap.error('count is required unless --dev is given')
    if args.size <= 0:
        ap.error('--size must be positive')

    state_p = L + '/batches.json'
    if os.path.exists(state_p):
        with open(state_p, encoding='utf-8') as f:
            state = json.load(f)
    else:
        state = {}
    size = args.size
    if args.dev:
        with open(D + '/dev.json', encoding='utf-8') as f:
            dev = json.load(f)
        half = (len(dev) + 1) // 2
        write('d01', dev[:half], state); write('d02', dev[half:], state)
    else:
        used = {b for v in state.values() for b in v}
        todo = [r for r in candidates() if r['bvid'] not in used]
        n = sum(k.startswith('t') for k in state)
        for k in range(args.count):
            chunk, todo = todo[:size], todo[size:]
            if not chunk: break
            write('t%03d' % (n + k + 1), chunk, state)
    with open(state_p, 'w', encoding='utf-8') as f:
        json.dump(state, f)


if __name__ == '__main__':
    main()
