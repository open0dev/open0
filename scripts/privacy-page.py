#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Make site/privacy.html (open0.dev/privacy) from PRIVACY.md, so the two never differ.

  scripts/privacy-page.py           write site/privacy.html
  scripts/privacy-page.py --check   fail if site/privacy.html is out of date (CI)

PRIVACY.md uses a small part of Markdown: # and ## headings, paragraphs, "- " lists with
two-space continuation lines, **bold**, [text](url) links and bare email addresses.
"""
import html, os, re, sys

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..')
SOURCE, PAGE = os.path.join(ROOT, 'PRIVACY.md'), os.path.join(ROOT, 'site', 'privacy.html')

def inline(text):
    out, last = [], 0
    for m in re.finditer(r'\[([^\]]+)\]\((https://[^)\s]+)\)|([\w.+-]+@[\w-]+(?:\.[\w-]+)+)', text):
        out.append(html.escape(text[last:m.start()], quote=False))
        if m[1]:
            out.append(f'<a href="{html.escape(m[2])}">{html.escape(m[1], quote=False)}</a>')
        else:
            out.append(f'<a href="mailto:{m[3]}">{m[3]}</a>')
        last = m.end()
    out.append(html.escape(text[last:], quote=False))
    return re.sub(r'\*\*(.+?)\*\*', r'<strong>\1</strong>', ''.join(out))

def body(md):
    blocks, para, items = [], [], []
    def flush():
        if para: blocks.append(f'  <p>{inline(" ".join(para))}</p>'); para.clear()
        if items:
            blocks.append('  <ul>\n' + '\n'.join(f'    <li>{inline(" ".join(i))}</li>' for i in items) + '\n  </ul>')
            items.clear()
    for line in md.splitlines():
        s = line.strip()
        if not s: flush(); continue
        if line.startswith('# '): flush(); continue                      # the page's own <h1>
        if line.startswith('## '): flush(); blocks.append(f'  <h2>{inline(s[3:])}</h2>'); continue
        if line.startswith('- '): para and flush(); items.append([s[2:]]); continue
        if line.startswith('  ') and items: items[-1].append(s); continue
        if items: flush()
        para.append(s)
    flush()
    return '\n'.join(blocks)

def page():
    md = open(SOURCE, encoding='utf-8').read()
    return f'''<!doctype html>
<!-- SPDX-License-Identifier: Apache-2.0 -->
<!-- Made from PRIVACY.md by scripts/privacy-page.py. Edit PRIVACY.md, then run the script. -->
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Open0 privacy policy</title>
<meta name="description" content="What Open0 for iPhone, iPad and Mac keeps, sends and never sees.">
<meta name="theme-color" content="#BFEBD3">
<link rel="canonical" href="https://open0.dev/privacy">
<link rel="icon" href="icon.png">
<link rel="stylesheet" href="style.css?v=3">
</head>
<body>
<a class="skip" href="#main">Skip to content</a>
<header class="bar">
  <a class="brand" href="/"><img src="logo.jpg" alt="" width="32" height="32">Open0</a>
  <nav aria-label="Main"><a href="/#get">Get it</a><a class="gh" href="https://github.com/open0dev/open0"><svg class="ghi" viewBox="0 0 16 16" width="18" height="18" aria-hidden="true" focusable="false"><path fill="currentColor" d="M8 0C3.58 0 0 3.58 0 8c0 3.54 2.29 6.53 5.47 7.59.4.07.55-.17.55-.38 0-.19-.01-.82-.01-1.49-2.01.37-2.53-.49-2.69-.94-.09-.23-.48-.94-.82-1.13-.28-.15-.68-.52-.01-.53.63-.01 1.08.58 1.23.82.72 1.21 1.87.87 2.33.66.07-.52.28-.87.51-1.07-1.78-.2-3.64-.89-3.64-3.95 0-.87.31-1.59.82-2.15-.08-.2-.36-1.02.08-2.12 0 0 .67-.21 2.2.82.64-.18 1.32-.27 2-.27.68 0 1.36.09 2 .27 1.53-1.04 2.2-.82 2.2-.82.44 1.1.16 1.92.08 2.12.51.56.82 1.27.82 2.15 0 3.07-1.87 3.75-3.65 3.95.29.25.54.73.54 1.48 0 1.07-.01 1.93-.01 2.2 0 .21.15.46.55.38A8.013 8.013 0 0016 8c0-4.42-3.58-8-8-8z"/></svg>GitHub</a></nav>
</header>

<main id="main">
<section class="wrap support">
  <h1>Privacy policy</h1>
{body(md)}
  <p class="fine">This page is <a href="https://github.com/open0dev/open0/blob/main/PRIVACY.md">PRIVACY.md</a> in the source, where its history is.</p>
</section>
</main>

<footer class="wrap"><p>Open0 is open source under <a href="https://github.com/open0dev/open0/blob/main/LICENSE">Apache-2.0</a>. It's an independent project, not affiliated with or endorsed by Tailscale, Apple or Anthropic. Product names belong to their owners.</p></footer>
</body>
</html>
'''

if __name__ == '__main__':
    new = page()
    if sys.argv[1:] == ['--check']:
        old = open(PAGE, encoding='utf-8').read() if os.path.exists(PAGE) else ''
        if old != new: sys.exit('site/privacy.html is out of date: run scripts/privacy-page.py')
        print('ok')
    else:
        open(PAGE, 'w', encoding='utf-8').write(new)
