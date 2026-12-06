#!/usr/bin/env python3
"""Builds /tmp/yap-lab/manifest.json: 40 TTS clips of real dictation texts (from local history) + bench clips."""
import json, os, random, re, subprocess, sys
random.seed(7)
os.makedirs('/tmp/yap-lab/corpus', exist_ok=True)
hist = [json.loads(l) for l in open(os.path.expanduser('~/Library/Application Support/yap/history.jsonl'))]
texts, seen = [], set()
for h in hist:
    t = h.get('text', '').strip()
    if 4 <= len(t.split()) <= 60 and t not in seen and '\n' not in t and not re.search(r'[`/\\{}<>]', t):
        seen.add(t); texts.append(t)
random.shuffle(texts)
voices = ['Samantha', 'Eddy (English (US))', 'Flo (English (US))', 'Reed (English (US))', 'Sandy (English (US))', 'Shelley (English (US))']
man = []
for i, t in enumerate(texts[:40]):
    aiff, wav = f'/tmp/yap-lab/corpus/c{i:02d}.aiff', f'/tmp/yap-lab/corpus/c{i:02d}.wav'
    subprocess.run(['say', '-v', voices[i % len(voices)], '-o', aiff, t], check=True)
    subprocess.run(['afconvert', '-f', 'WAVE', '-d', 'LEI16@16000', '-c', '1', aiff, wav], check=True)
    os.remove(aiff)
    man.append({'id': f'c{i:02d}', 'wav': wav, 'ref': t, 'voice': voices[i % len(voices)]})
if len(sys.argv) > 1:  # optional extra manifest with {id, wav, ref}
    man += [{'id': m['id'], 'wav': m['wav'], 'ref': m['ref'], 'voice': 'bench'} for m in json.load(open(sys.argv[1]))]
json.dump(man, open('/tmp/yap-lab/manifest.json', 'w'), indent=1)
print(len(man), 'clips')
