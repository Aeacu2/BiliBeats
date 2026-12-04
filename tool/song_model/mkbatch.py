"""Compact labelling batches: instructions + one JSON line per video in a single file."""
import json, os, sys
S = os.path.dirname(os.path.abspath(__file__))

def line(i, r):
    m = r.get('music')
    if m and m.get('t'):
        m = m['t'] + ('|' + '/'.join(m.get('a') or []) if m.get('a') else '')
    o = {'i': i, 't': r['title'], 'u': r['up'], 'd': r['dur'], 'g': (r.get('tags') or [])[:8]}
    if m: o['m'] = m
    return json.dumps(o, ensure_ascii=False, separators=(',', ':'))

def main(size=200):
    test_path = os.path.join(S, 'data', 'test121.jsonl')
    if not os.path.exists(test_path):
        test_path = os.path.join(S, 'test121.jsonl')
    with open(test_path, encoding='utf-8') as f:
        test = {json.loads(l)['bvid'] for l in f if l.strip()}
    with open(os.path.join(S, 'crawl.jsonl'), encoding='utf-8') as f:
        rows = [json.loads(l) for l in f if l.strip()]
    rows = [r for r in rows if r['bvid'] not in test]
    label_dir = os.path.join(S, 'label')
    os.makedirs(label_dir, exist_ok=True)
    state_p = os.path.join(label_dir, 'batches.json')
    if os.path.exists(state_p):
        with open(state_p, encoding='utf-8') as f:
            state = json.load(f)
    else:
        state = {}
    used = {b for v in state.values() for b in v}
    todo = [r for r in rows if r['bvid'] not in used]
    final = '--all' in sys.argv
    with open(os.path.join(S, 'prompt_lean.txt'), encoding='utf-8') as f:
        prompt = f.read()
    while len(todo) >= size or (final and todo):
        chunk, todo = todo[:size], todo[size:]
        name = 'b%02d' % (len(state) + 1)
        out = f'{label_dir}/{name}.out.jsonl'
        body = prompt.replace('{OUT}', out).replace('{N}', str(len(chunk)))
        body += '\n=== 数据 ===\n' + '\n'.join(line(k + 1, r) for k, r in enumerate(chunk)) + '\n'
        task_path = f'{label_dir}/{name}.task.txt'
        with open(task_path, 'w', encoding='utf-8') as f:
            f.write(body)
        state[name] = [r['bvid'] for r in chunk]
        print(task_path, len(chunk))
    with open(state_p, 'w', encoding='utf-8') as f:
        json.dump(state, f)

if __name__ == '__main__':
    main()
