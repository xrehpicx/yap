import json,sys,statistics as st
R0=json.load(open('/tmp/yap-lab/ref_words.json')) if False else None
man={m['id']:len(m['ref'].split()) for m in json.load(open('/tmp/yap-lab/manifest.json'))}
for f in sys.argv[1:]:
    R=[json.loads(l) for l in open(f)]
    v=sorted(r['keyUpToFinalMs'] for r in R)
    W=sum(man[r['id']] for r in R)
    wer=sum(r['wer']*man[r['id']] for r in R)/W; vw=sum(r['volatileAtKeyUpWER']*man[r['id']] for r in R)/W
    print(f, f"n={len(R)} keyUp→final med={st.median(v):.1f} p90={v[int(len(v)*.9)]:.1f} max={v[-1]:.1f}  WER {wer*100:.2f}%  volatile-at-keyup WER {vw*100:.2f}%")
