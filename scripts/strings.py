#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Keep Apps/Strings in step with the code. Build both apps first (Xcode writes what it finds).

  scripts/strings.py <DerivedData>          add new strings, drop unused ones, list what needs translating
  scripts/strings.py --add de.json          add translations: {"English": "Deutsch"} (file name is the language)
  scripts/strings.py --check                every translation has the same placeholders as the English
"""
import glob, json, os, re, subprocess, sys

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'Apps', 'Strings')
MAIN, PHRASES, INFO = (os.path.join(ROOT, n + '.xcstrings') for n in ('Localizable', 'AppShortcuts', 'InfoPlist'))
LANGS = ['de', 'es', 'fr', 'it', 'ja', 'pt-BR']
HOLE = re.compile(r'%(?:(\d+)\$)?(lld|ld|lf|@|d)|(\$\{\w+\})')

def load(p): return json.load(open(p, encoding='utf-8'))
def save(p, d):
    d['strings'] = dict(sorted(d['strings'].items()))
    json.dump(d, open(p, 'w', encoding='utf-8'), indent=2, ensure_ascii=False); open(p, 'a').write('\n')

def holes(s):
    out, n = [], 0
    for m in HOLE.finditer(s):
        if m[3]: out.append(m[3]); continue
        n += 1; out.append(f'{m[1] or n}{m[2]}')
    return sorted(out)

def prose(k): return re.search(r'[A-Za-z]{2,}', HOLE.sub('', k))

def check():
    bad = 0
    for p in (MAIN, PHRASES, INFO):
        for k, e in load(p)['strings'].items():
            en = e.get('localizations', {}).get('en', {}).get('stringUnit', {}).get('value', k)
            for lang, l in e.get('localizations', {}).items():
                v = l['stringUnit']['value']
                if holes(v) != holes(en) or v.count('**') != en.count('**') or not v.strip():
                    bad += 1; print(f'{lang}: {k!r} -> {v!r}')
            if e.get('shouldTranslate', True):
                for lang in LANGS:
                    if lang not in e.get('localizations', {}): bad += 1; print(f'{lang}: no translation of {k!r}')
    print('ok' if not bad else f'{bad} problems')
    return bad

def add(path):
    lang, t = os.path.basename(path)[:-5], load(path)
    for p in (MAIN, PHRASES, INFO):
        d = load(p)
        for k, e in d['strings'].items():
            en = e.get('localizations', {}).get('en', {}).get('stringUnit', {}).get('value', k)
            v = t.get(k) or t.get(en)
            if v: e.setdefault('localizations', {})[lang] = {'stringUnit': {'state': 'needs_review', 'value': v}}
        save(p, d)

def sync(derived):
    base = os.path.join(derived, 'Build/Intermediates.noindex/Porthole.build')
    files = [f for f in glob.glob(base + '/**/*.stringsdata', recursive=True)
             if re.search(r'Porthole(iOS|Mac|Widgets|WatchApp)\.build', f) and 'ExtractedAppShortcuts' not in f]
    if not files: sys.exit('nothing built in ' + derived)
    subprocess.run(['xcrun', 'xcstringstool', 'sync', MAIN] + [a for f in files for a in ('--stringsdata', f)], check=True)
    d = load(MAIN)
    for k in [k for k, e in d['strings'].items() if e.get('extractionState') == 'stale']: del d['strings'][k]
    for k, e in d['strings'].items():
        if not prose(k): e['shouldTranslate'] = False
    save(MAIN, d)
    check()

a = sys.argv[1:]
if a[:1] == ['--add']: [add(p) for p in a[1:]]
elif a == ['--check']: sys.exit(1 if check() else 0)
elif len(a) == 1: sync(a[0])
else: print(__doc__)
