#!/usr/bin/env python3
"""Compare `TokenMonitor --selftest` against the HF `tokenizers` reference.

Requirement: 100% exact match on every corpus line for every local tokenizer.
Run with the venv python (needs `tokenizers`):
    bionic-pulse-venv-test/bin/python tools/check_selftest.py [app_binary] [corpus.jsonl]
"""
import glob
import json
import os
import subprocess
import sys


def main():
    repo = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    app = (sys.argv[1] if len(sys.argv) > 1 else
           os.path.join(repo, "Bionic Token Monitor.app", "Contents", "MacOS", "BionicTokenMonitor"))
    corpus = sys.argv[2] if len(sys.argv) > 2 else os.path.join(repo, "corpus.jsonl")
    models_root = os.environ.get(
        "TOKEN_MONITOR_MODELS_ROOT", os.path.expanduser("~/.lmstudio/models"))

    from tokenizers import Tokenizer

    toks = sorted(glob.glob(os.path.join(models_root, "*", "*", "tokenizer.json")))
    if not toks:
        print("no tokenizer.json found under", models_root)
        return 1
    if not os.path.exists(corpus):
        print("corpus missing — run tools/make_corpus.py first:", corpus)
        return 1

    lines = [l for l in open(corpus, encoding="utf-8").read().splitlines() if l.strip()]
    texts = []
    for l in lines:
        try:
            o = json.loads(l)
            texts.append(o["text"] if isinstance(o, dict) and "text" in o else l)
        except Exception:
            texts.append(l)

    ok_all = True
    for t in toks:
        ref = Tokenizer.from_file(t)
        folder = os.path.basename(os.path.dirname(t))
        try:
            out = subprocess.run([app, "--selftest", corpus, t],
                                 capture_output=True, text=True, timeout=600)
        except Exception as e:
            print("FAIL %s: %r" % (folder, e))
            ok_all = False
            continue
        if out.returncode != 0:
            print("FAIL %s: selftest exited %d: %s" % (folder, out.returncode, out.stderr[:200]))
            ok_all = False
            continue
        counts = {}
        for line in out.stdout.splitlines():
            parts = line.split()
            if len(parts) == 2 and parts[0].isdigit():
                counts[int(parts[0])] = int(parts[1])
        mism = 0
        for i, txt in enumerate(texts):
            r = len(ref.encode(txt, add_special_tokens=False).ids)
            m = counts.get(i)
            if m != r:
                mism += 1
                if mism <= 3:
                    print("  MISMATCH %s [%d] ref=%d mine=%s %r" % (folder, i, r, m, txt[:60]))
        print("%s %s: %d/%d exact" % ("PASS" if mism == 0 else "FAIL", folder,
                                      len(texts) - mism, len(texts)))
        ok_all = ok_all and mism == 0
    print("RESULT:", "PASS (100% exact)" if ok_all else "FAIL")
    return 0 if ok_all else 1


if __name__ == "__main__":
    sys.exit(main())
