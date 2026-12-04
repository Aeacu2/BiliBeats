"""Join Sonnet's answers with the crawled videos -> data/train.jsonl, data/unlabelled.jsonl, data/lexicon.json."""
import gzip, json, os
from tagger import norm

S = os.path.dirname(os.path.abspath(__file__))
D = os.path.join(S, 'data')


def _pick(*candidates):
    for p in candidates:
        if os.path.exists(p):
            return p
    return candidates[0]


def main():
    os.makedirs(D, exist_ok=True)
    rows = {}
    crawl_path = _pick(os.path.join(S, 'crawl.jsonl'),
                       os.path.join(D, 'crawl.jsonl'),
                       os.path.join(D, 'crawl.jsonl.gz'))
    opener = gzip.open if crawl_path.endswith('.gz') else open
    with opener(crawl_path, 'rt', encoding='utf-8') as f:
        for l in f:
            r = json.loads(l); rows[r['bvid']] = r
    with open(os.path.join(S, 'label', 'batches.json'), encoding='utf-8') as f:
        state = json.load(f)
    test_path = _pick(os.path.join(D, 'test121.jsonl'), os.path.join(S, 'test121.jsonl'))
    with open(test_path, encoding='utf-8') as f:
        test = {json.loads(l)['bvid'] for l in f if l.strip()}
    out, stats = [], {'songs': 0, 'none': 0, 'up': 0, 'unverbatim': 0, 'missing': 0}
    for name, bvids in sorted(state.items()):
        p = os.path.join(S, 'label', f'{name}.out.jsonl')
        if not os.path.exists(p):
            print(name, 'not labelled yet'); continue
        ans = {}
        with open(p, encoding='utf-8') as f:
            for l in f:
                l = l.strip().rstrip(',')
                if not l or l in '[]': continue
                try:
                    a = json.loads(l); ans[a[0]] = a
                except Exception:
                    print(name, 'bad line', l[:60])
        for k, b in enumerate(bvids, 1):
            r = rows[b]; a = ans.get(k)
            if a is None:
                stats['missing'] += 1; continue
            lab = None
            if len(a) > 2 and a[1]:
                perf = [p for p in a[2] if isinstance(p, str) and p.strip()]
                lab = {'song': a[1], 'performers': perf}
                m = r.get('music') or {}
                music_text = (m.get('t') or '') + ' '.join(m.get('a') or [])
                hay = norm(r['title'] + ' '.join(r.get('tags') or []) + r['up'] + music_text)
                if any(norm(s) not in hay for s in [a[1]] + [p for p in perf if p != 'UP主']):
                    stats['unverbatim'] += 1
                stats['songs'] += 1; stats['up'] += 'UP主' in perf
            else:
                stats['none'] += 1
            out.append({'bvid': b, 'q': r['q'], 'title': r['title'], 'up': r['up'], 'dur': r['dur'], 'tags': r['tags'],
                        'music': r.get('music'), 'label': lab})
    with open(os.path.join(D, 'train.jsonl'), 'w', encoding='utf-8') as f:
        f.write('\n'.join(json.dumps(x, ensure_ascii=False) for x in out) + '\n')
    print(len(out), stats)
    # unlabelled: every searched video that is neither labelled nor in the test set
    lab = {x['bvid'] for x in out}
    unl, seen = [], set()
    search_path = _pick(os.path.join(S, 'crawl_search.json'), os.path.join(D, 'crawl_search.json'))
    if os.path.exists(search_path):
        with open(search_path, encoding='utf-8') as f:
            search_cache = json.load(f)
        for q, rs in search_cache.items():
            for r in rs:
                if r['bvid'] in lab or r['bvid'] in test or r['bvid'] in seen: continue
                seen.add(r['bvid'])
                unl.append({'bvid': r['bvid'], 'title': r['title'], 'up': r['up'], 'dur': r['dur'], 'tags': r['tags'],
                            'music': rows.get(r['bvid'], {}).get('music')})
        with open(os.path.join(D, 'unlabelled.jsonl'), 'w', encoding='utf-8') as f:
            f.write('\n'.join(json.dumps(x, ensure_ascii=False) for x in unl) + '\n')
    names = set()
    singers_path = _pick(os.path.join(S, 'singers_netease.json'), os.path.join(D, 'singers_netease.json'))
    if os.path.exists(singers_path):
        with open(singers_path, encoding='utf-8') as f:
            singers_data = json.load(f)
        for n, v in singers_data.items():
            names.add(n); names.update(v.get('alias') or [])
    for r in rows.values():
        names.update((r.get('music') or {}).get('a') or [])
    with open(os.path.join(D, 'lexicon.json'), 'w', encoding='utf-8') as f:
        json.dump(sorted(names), f, ensure_ascii=False)
    print('unlabelled', len(unl), 'lexicon', len(names))


if __name__ == '__main__':
    main()
