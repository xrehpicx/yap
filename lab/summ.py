import json,sys,statistics as st
for f in sys.argv[1:]:
    R=[json.loads(l) for l in open(f)]
    def q(k):
        v=sorted(r[k] for r in R if k in r)
        return (f"n={len(v)} med={st.median(v):.1f} p90={v[int(len(v)*.9)]:.1f} max={v[-1]:.1f}") if v else 'n=0'
    W=sum(r['words'] for r in R)
    def wer(k): 
        rs=[r for r in R if k in r]; return sum(r[k]*r['words'] for r in rs)/max(1,sum(r['words'] for r in rs))
    print(f"== {f}  clips={len(R)}")
    print(" BASE  ms", q('baseMs'), " compute", q('baseComputeMs'), f" WER {wer('baseWER')*100:.2f}% (raw {wer('baseRawWER')*100:.2f}%)")
    print(" NOTAIL ms", q('notailMs'), f" WER {wer('notailWER')*100:.2f}%")
    hits=[r for r in R if 'specMs' in r]
    print(" SPEC  ms", q('specMs'), f" hit {len(hits)}/{len(R)}  matchesBase {sum(r['specMatchesBase'] for r in hits)}/{len(hits)}  WER(hits) {wer('specWER')*100:.2f}% vs base-on-same {sum(r['baseWER']*r['words'] for r in hits)/max(1,sum(r['words'] for r in hits))*100:.2f}%")
    print(" specs/take", q('specCount'), " enc", q('encMsMedian'), " dec", q('decMsMedian'))
    for r in hits:
        if not r['specMatchesBase']: print("   MISMATCH", r['id'], '\n     spec:', r.get('specText'), '\n     base:', r['text'])
