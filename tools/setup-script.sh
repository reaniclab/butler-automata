#!/bin/bash
# Claude Code 環境(Environments)の「Setup script」欄に貼る内容の控え(クラウド版のみ)。
#
# ★このファイルはリポジトリ上の"写し"であって、実行されるのはここではない。
#   実体は claude.ai/code の環境ダイアログ > Setup script 欄。編集したら両方直すこと。
#   片方だけ直すと「写しには書いてあるのに実環境に無い」が起きる(SessionStartフックが
#   毎回検査して、不足していれば会話の冒頭に警告を出す)。
#
# 実行タイミング: 新しいクラウドセッションの開始時、Claude Code が起動する"前"。root で動く。
#   ただし環境キャッシュがある場合はスキップされる(毎回は走らない)。
# 用途: プリインストールされていないツールの導入だけ。
# ★APIキーはここに書かない。環境変数(Environment variables)欄に置く。CLAUDE.md参照。
#
# 1行でも失敗するとセッションが始まらないと困るので、全部 `|| true` で握りつぶす。
# デスクトップ版では、同じものを自分の手で入れる(HANDOVER.md の「デスクトップ版の補足」)。

set -u
export DEBIAN_FRONTEND=noninteractive

# --- PDF ---------------------------------------------------------------------
# poppler-utils が無いと Read ツールが PDF を一切開けない("pdftoppm is not installed")。
# 表組みは `pdftotext -layout` が一番素直に取れる。apt-get update を先に打たないと404で落ちる。
apt-get update -qq || true
apt-get install -y -qq poppler-utils || true

# pymupdf: PDFのテキスト抽出用(pypdf は cryptography の拡張が import 時に落ちるため使わない)。
# pillow : 公開前にスクリーンショットを切り出して目視確認するのに使う。
pip install --quiet pymupdf pillow || true

# --- Word / Excel / PowerPoint -----------------------------------------------
# Read ツールは Office ファイルを binary として拒否するので、Python から開くしかない。
pip install --quiet openpyxl python-docx python-pptx || true

# --- 大きいファイルの受け渡し -------------------------------------------------
# git-lfs: GitHub側の認証はプロキシが代行するので、鍵の登録なしで往復できる。
apt-get install -y -qq git-lfs || true

# --- 非公開メモ(任意モジュール)を使う場合 ------------------------------------
# age: 暗号化・復号に使う。既に入っている環境では何もしない。
command -v age >/dev/null 2>&1 || apt-get install -y -qq age || true

exit 0
