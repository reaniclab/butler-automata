#!/usr/bin/env python3
"""本文だけのHTML(Artifact用に書いた report.html)を、ローカルで開ける完全なHTMLに包む。

    python3 tools/make-standalone.py research/<slug>/report.html            # → 同じ場所に <名前>.standalone.html
    python3 tools/make-standalone.py research/<slug>/report.html 出力.html   # 出力先を指定

- Artifact用の本文は <!DOCTYPE> や <head> を持たない。そのまま配ると、日本語Windowsのブラウザが
  文字コードを誤認して文字化けする。ここで <meta charset="utf-8"> を付け、さらに BOM付きUTF-8 で書き出す
  (BOMは文字コード指定より優先されるので、誤った Content-Type で配信されても耐える)。
- Artifact側が付けるのと同じ最小のリセット(margin 0 / 14px system font / img max-width / [hidden])を head に入れる。
- <title> は本文の先頭にあればそのまま使う(head には複製しない)。
"""
import pathlib
import re
import sys

HEAD = (
    '<!DOCTYPE html>\n<html lang="ja">\n<head>\n<meta charset="utf-8">\n'
    '<meta name="viewport" content="width=device-width, initial-scale=1">\n'
    '{title}'
    '<style>\n:root{{color-scheme:light dark}}\nbody{{margin:0;font:14px system-ui,sans-serif;background:#fafaf6}}\n'
    'img{{max-width:100%}}\n[hidden]{{display:none!important}}\n</style>\n</head>\n<body>\n'
)
FOOT = "\n</body>\n</html>\n"


def main(argv):
    if len(argv) < 2:
        print(__doc__)
        return 2
    src = pathlib.Path(argv[1])
    body = src.read_text(encoding="utf-8")
    if body.lstrip().lower().startswith("<!doctype"):
        print(f"{src}: すでに完全なHTMLです(何もしません)")
        return 1
    m = re.search(r"<title>.*?</title>\s*", body, flags=re.S | re.I)
    title = ""
    if m:
        title = m.group(0).strip() + "\n"
        body = body[: m.start()] + body[m.end():]
    dst = pathlib.Path(argv[2]) if len(argv) > 2 else src.with_name(src.stem + ".standalone.html")
    dst.write_text(HEAD.format(title=title) + body + FOOT, encoding="utf-8-sig")
    print(f"{dst} ({dst.stat().st_size:,} bytes, BOM付きUTF-8)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
