#!/bin/bash
set -euo pipefail

# ==========================================================================
# SessionStart フック
#
#   (0) JSONの読み書きは jq → python3/python → 素の bash の順で使えるものを選ぶ
#   (1) セッション開始時のHEADを控える(Stopフックの基準点)
#   (2) 他セッションの記録に遅れていないかを見る
#   (3) memory/INDEX.md と research/INDEX.md を additionalContext として注入する
#
# 前提: クラウド版(Claude Code on the web)と、手元PC(Linux/WSL/macOS)のCLI版の両方で動くこと。
# SessionStartフックは失敗してもセッションを止めない(exit 2 でも "Can block? No")。
# つまり壊れても**注入だけが黙って消える**ので、依存は少なく・失敗しても続行する設計にする。
# ==========================================================================

hook_input="$(cat 2>/dev/null || true)"

# --------------------------------------------------------------------------
# (0) JSONヘルパ。
#
# 以前は jq に固定していたが、**Ubuntu(WSL含む)の既定イメージに jq は入っていない**
# (24.04 の WSL マニフェスト526パッケージを確認。python3・git・curl・bash はある)。
# jq が無いだけで注入が丸ごと消えるのは割に合わないので、python3 に倒せるようにする。
# --------------------------------------------------------------------------
have() { command -v "$1" >/dev/null 2>&1; }

# python3 が無い環境(Windows の Git Bash など)では python を探す。見つからなければ空。
# 出力は常に UTF-8 で書く(日本語 Windows のパイプは cp932 になり、'—' や '⚠' で
# UnicodeEncodeError を起こして注入が 0 バイトになる)。
export PYTHONIOENCODING=utf-8 PYTHONUTF8=1
PY=""
if have python3; then
  PY=python3
elif have python && python -c 'import sys; sys.exit(0 if sys.version_info[0] == 3 else 1)' >/dev/null 2>&1; then
  PY=python
fi
have_py() { [ -n "$PY" ]; }

# 素の bash で文字数を数える(python が無いときの切り詰め用)には UTF-8 ロケールが要る。
# 無い環境(ロケールが C のまま)ではバイト数で数えることになり、安全側(短め)に切れる。
for loc in C.UTF-8 en_US.UTF-8 ja_JP.UTF-8; do
  if [ "$(LC_ALL=$loc bash -c 'x="あ"; printf %s "${#x}"' 2>/dev/null)" = 1 ]; then export LC_ALL="$loc"; break; fi
done

# timeout が無い環境(macOS 標準)では gtimeout(Homebrew coreutils)を探し、どちらも無ければ空。
TIMEOUT=""
if have timeout; then TIMEOUT=timeout; elif have gtimeout; then TIMEOUT=gtimeout; fi

# フック入力(JSON)から1つの文字列を取り出す。jq → python → 素の bash(簡易)の順。
json_field() {  # $1 = キー名
  if have jq; then
    printf '%s' "$hook_input" | jq -r --arg k "$1" '.[$k] // empty' 2>/dev/null || true
  elif have_py; then
    printf '%s' "$hook_input" | "$PY" -c '
import json, sys
try:
    v = json.load(sys.stdin).get(sys.argv[1]) or ""
    sys.stdout.buffer.write(str(v).encode("utf-8"))
except Exception:
    pass
' "$1" 2>/dev/null || true
  else
    # 最後の手段: "key":"value" の素朴な取り出し(エスケープを含まない値だけ扱える)
    printf '%s' "$hook_input" | sed -n 's/.*"'"$1"'"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1
  fi
}
read_session_id() { json_field session_id; }
read_cwd() { json_field cwd; }

# JSON 文字列のエスケープ(jq も python も無いときの最後の手段)。
json_escape() {
  local s="$1"
  s=${s//\\/\\\\}; s=${s//\"/\\\"}; s=${s//$'\n'/\\n}; s=${s//$'\r'/\\r}; s=${s//$'\t'/\\t}
  printf '%s' "$s"
}

# jq の --rawfile は jq 1.6 から(1.5 のマニュアルには無い)。古い jq が入っている環境でそのまま使うと
# 出力が空になり、注入が表示なしに消える。使える jq のときだけ jq を使い、そうでなければ次の手段へ倒す。
have_jq_rawfile() { have jq && jq -n --rawfile x /dev/null 'null' >/dev/null 2>&1; }

# 注入する本文は標準入力(パイプ)か一時ファイルで渡す。環境変数や引数で渡すと、索引が
# 約43,000字(1引数 128KiB)を超えたところで "Argument list too long" になり注入が丸ごと消える。
# 同じ理由で本文を export しない(子プロセスの環境にも同じ上限が掛かる)。
emit_context() {
  if have_jq_rawfile; then
    local tmp; tmp="$(mktemp 2>/dev/null || printf '%s' "$ROOT/.claude/state/context.$$")"
    printf '%s' "$CONTEXT" > "$tmp"
    jq -n --rawfile content "$tmp" '{hookSpecificOutput: {hookEventName: "SessionStart", additionalContext: $content}}'
    rm -f "$tmp"
  elif have_py; then
    printf '%s' "$CONTEXT" | "$PY" -c '
import json, sys
s = sys.stdin.buffer.read().decode("utf-8")
sys.stdout.buffer.write(json.dumps({"hookSpecificOutput": {"hookEventName": "SessionStart", "additionalContext": s}}, ensure_ascii=False).encode("utf-8"))
'
  else
    printf '{"hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":"%s"}}' "$(json_escape "$CONTEXT")"
  fi
}

# --------------------------------------------------------------------------
# (0.5) このワークスペースの根を決める。
#
# 通常は $CLAUDE_PROJECT_DIR。ただし git worktree のセッション(デスクトップアプリは既定でセッションごとに
# worktree を作る。CLI は `claude --worktree`)で途中から worktree に入ると、$CLAUDE_PROJECT_DIR は
# 元のフォルダを指したままになり、フック入力の cwd だけが worktree を指す
# (公式ドキュメント Worktrees「Hook paths don't follow the worktree」)。
# そこで cwd から `git rev-parse --show-toplevel` で根を求め、それがこのワークスペースの checkout
# (このフックを持つ)なら採用する。複数リポジトリのセッションで cwd が別のリポジトリを指す場合は採らない。
# --------------------------------------------------------------------------
ROOT="${CLAUDE_PROJECT_DIR:-$PWD}"
hook_cwd="$(read_cwd)"
if [ -n "$hook_cwd" ] && [ -d "$hook_cwd" ]; then
  top="$(git -C "$hook_cwd" rev-parse --show-toplevel 2>/dev/null || true)"
  if [ -n "$top" ] && [ -f "$top/.claude/hooks/session-start.sh" ]; then
    ROOT="$top"
  fi
fi

# --------------------------------------------------------------------------
# (1) セッション開始時のHEADを控える。
#
# Stopフック(record-check.py)が「このセッションで memory/ research/ に
# 何か記録したか」を判定するための基準点。ここが無ければ判定は諦める側に倒れるので、
# 失敗してもコンテキスト注入は必ず続行する。
#
# 重要: 既に控えてあるなら上書きしない。
# SessionStart は startup だけでなく resume / compact / clear でも発火するため、
# 毎回上書きすると「そのセッションで既に記録したコミット」が基準点より手前に隠れ、
# record-check.py が「何も記録していない」と誤検知する(実際に発生した)。
# 基準点はセッションで最初のSessionStartのものを最後まで使い続ける。
# --------------------------------------------------------------------------
session_id="$(read_session_id)"
session_id="$(printf '%s' "$session_id" | tr -cd 'A-Za-z0-9_-')"

if [ -n "$session_id" ]; then
  state_dir="$ROOT/.claude/state"
  base_file="$state_dir/${session_id}.base"
  if [ ! -f "$base_file" ] && head_sha="$(git -C "$ROOT" rev-parse HEAD 2>/dev/null)"; then
    mkdir -p "$state_dir" 2>/dev/null || true
    printf '%s\n' "$head_sha" > "$base_file" 2>/dev/null || true
  fi
fi

# --------------------------------------------------------------------------
# (2) 他セッションの記録に遅れていないかを見る。
#
# 別のセッションが同時に main を進めていることがある。気づかずに古いINDEXのまま
# 作業すると research/INDEX.md のテーマ番号が衝突する(本家の環境で実際に発生した)。
# 手元PCとクラウドを交互に使うようになると、これは常態になる。
#
# 自動でmergeはしない(作業ツリーが汚れていると事故る)。**遅れを知らせるだけ。**
# ネットワークに触るので必ずタイムアウトを付け、認証待ちで固まらないようにし、
# 失敗しても注入は続行する。
# --------------------------------------------------------------------------
behind_note=""
if git -C "$ROOT" rev-parse --git-dir >/dev/null 2>&1; then
  # リモートが無い運用(手元だけ・push しない)では何もしない。
  # あるなら main の追跡先(無ければ現在のブランチの追跡先、それも無ければ最初のリモートの main)を見る。
  # GitHub でも Gitea などの自前サーバでも同じ(リモート名・ブランチ名を決め打ちしない)。
  upstream="$(git -C "$ROOT" rev-parse --abbrev-ref 'main@{upstream}' 2>/dev/null \
           || git -C "$ROOT" rev-parse --abbrev-ref '@{upstream}' 2>/dev/null || true)"
  if [ -n "$upstream" ]; then
    remote="${upstream%%/*}"; branch="${upstream#*/}"
  else
    remote="$(git -C "$ROOT" remote 2>/dev/null | head -1 || true)"; branch="main"
  fi
  fetched=0
  if [ -n "$remote" ]; then
    if [ -n "$TIMEOUT" ]; then
      GIT_TERMINAL_PROMPT=0 $TIMEOUT 8 git -C "$ROOT" fetch --quiet "$remote" "$branch" >/dev/null 2>&1 && fetched=1
    else
      # timeout が無い環境: 通信が固まったときは git 側の低速判定(8秒)で諦める
      GIT_TERMINAL_PROMPT=0 git -C "$ROOT" -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=8 \
        fetch --quiet "$remote" "$branch" >/dev/null 2>&1 && fetched=1
    fi
  fi
  if [ "$fetched" = 1 ]; then
    behind="$(git -C "$ROOT" rev-list --count HEAD..FETCH_HEAD -- memory research 2>/dev/null || true)"
    if [ -n "$behind" ] && [ "$behind" -gt 0 ] 2>/dev/null; then
      behind_note="> **注意: \`${remote}/${branch}\` に、この作業ツリーに無い記録が ${behind} コミットぶんあります。**
> 別のセッションが \`memory/\` か \`research/\` を更新しています。
> **コミットする前に \`git fetch ${remote} ${branch}\` して追随してください。**
> 追随しないと research/INDEX.md のテーマ番号が衝突し、push も \`(fetch first)\` で弾かれます。"
    fi
  fi
fi

# --------------------------------------------------------------------------
# (2.5) セットアップスクリプトの導入物が実際に入っているかを見る。
#
# セットアップスクリプト(環境ダイアログのSetup script欄)は**環境キャッシュがあると
# スキップされる**うえ、リポジトリ上の写し(tools/setup-script.sh)を直しただけでは
# 当然効かない。この2つが理由で「写しには書いてあるのに実環境に無い」が起きる
# (本家の環境で実際に発生し、poppler-utils が無くPDFが開けない状態だった)。
#
# 利用者はチャット越しなので、クラウド環境でコマンドを打って確かめることができない。
# **確認はこちら側で毎回自動でやる**。不足しているときだけ知らせる。
#
# クラウド限定にするのは、デスクトップ版にはセットアップスクリプトという仕組み自体が無く、
# 毎セッション無意味に警告してしまうため。判定は CLAUDE_CODE_REMOTE_SESSION_ID の有無。
# コストは実測13ms。
# --------------------------------------------------------------------------
setup_note=""
if [ -n "${CLAUDE_CODE_REMOTE_SESSION_ID:-}" ]; then
  missing=""
  have pdftoppm || missing="poppler-utils"
  if have_py && ! "$PY" -c 'import pymupdf, PIL' >/dev/null 2>&1; then
    missing="${missing:+${missing} / }pymupdf・pillow"
  fi
  # Officeの3種。無いと Word/Excel/PowerPoint が一切読めない(Readツールはbinaryとして拒否する)。
  # スキル側のSKILL.mdは「preinstalled」前提で書かれているが、この環境には入っていない。
  if have_py && ! "$PY" -c 'import openpyxl, docx, pptx' >/dev/null 2>&1; then
    missing="${missing:+${missing} / }openpyxl・python-docx・python-pptx"
  fi
  # git-lfs。大きいファイルをGitHubに置く経路。鍵は要らない(プロキシが認証を代行する)。
  have git-lfs || missing="${missing:+${missing} / }git-lfs"
  if [ -n "$missing" ]; then
    setup_note="> **お知らせ: PDF・Office ファイルを読むための道具がまだ入っていません(不足: ${missing})。**
> **まだ Setup script を登録していないなら、この案内は正常です**(登録すれば次のセッションから消えます)。
> 登録済みなのに出る場合は、環境キャッシュでスキップされたか、環境ダイアログ側が古いかのどちらかです。
> **poppler-utils が無いと \`Read\` ツールはPDFを一切開けません。**
> **openpyxl・python-docx・python-pptx が無いと Word/Excel/PowerPoint が一切読めません。**
> 必要になった時点でその場で入れてよい(数秒。**apt は \`apt-get update\` を先に打つこと**):
> \`apt-get update -qq && apt-get install -y -qq poppler-utils git-lfs\`
> \`pip install --quiet pymupdf pillow openpyxl python-docx python-pptx\`
> 恒久対応は環境ダイアログの Setup script 欄に tools/setup-script.sh の中身を貼ること。
> **クラウドのコマンドは利用者が打てないので、確認を依頼しない。上のインストールはこのセッションで実行してよい。**"
  fi
fi

# --------------------------------------------------------------------------
# (2.6) 両INDEXの健全性を点検する。
#
# 見ているのは 字数/概要欄の上限/リンク切れ/ArtifactのURL未記載/運用見直しの期限。
# **問題が無ければ何も出力しない**(--quiet)ので、平時のコストは実測31msだけ。
#
# なぜフックに載せるか: **人が思い出して測る方式は実際に機能しなかった。**
# 棚卸しの閾値は元々「行数」で判定していたが、1行を長く書く運用なので行数は増えず、
# 一度も発火しないまま肥大化した。判定を字数に変えても、測るのが手作業なら
# 同じことが起きる。**発火条件は毎セッション自動で評価されるここに置く。**
#
# 点検が見るのは測れるものだけ。振り分けの失敗・要約だけで断言・古くなった記述といった
# 機械で見えない毀損は memory/ACCURACY-LOG.md に人手で記録し、両方を突き合わせて
# CLAUDE.md「棚卸しの運用自体を見直す」の手順で直す。
# --------------------------------------------------------------------------
health_note=""
health_script="$ROOT/tools/index-health.py"
if have_py && [ -f "$health_script" ]; then
  if [ -n "$TIMEOUT" ]; then
    health_note="$($TIMEOUT 5 "$PY" "$health_script" --quiet 2>/dev/null || true)"
  else
    health_note="$("$PY" "$health_script" --quiet 2>/dev/null || true)"
  fi
fi

# --------------------------------------------------------------------------
# (3) memory/INDEX.md(セッションの時系列インデックス)と research/INDEX.md(調査テーマ一覧)を
#     連結して additionalContext として注入する。どちらも無い場合は何もしない。
# --------------------------------------------------------------------------
INDEX_FILES=(
  "$ROOT/memory/INDEX.md"
  "$ROOT/research/INDEX.md"
)

# 「注入の窓化」: ファイル内に INJECT-CUT マーカー行があれば、そこから下は注入しない。
# 代わりに「下に何があるか・どう確認するか」の案内を1行足す(黙って消さない)。
# 切り方は tools/index-health.py の injected_view() と同一に保つこと。
# マーカーが無いファイルは従来どおり全文注入する。
context=""
for index_file in "${INDEX_FILES[@]}"; do
  [ -f "$index_file" ] || continue
  if [ -n "$context" ]; then
    context+=$'\n\n---\n\n'
  fi
  if grep -q '^[[:space:]]*<!-- INJECT-CUT' "$index_file" 2>/dev/null; then
    context+="$(awk '/^[[:space:]]*<!-- INJECT-CUT/{exit} {print}' "$index_file")"
    below="$(sed -n '/^[[:space:]]*<!-- INJECT-CUT/,$p' "$index_file")"
    # 案内文はファイルごとに変える。research は「テーマ」、memory は「セッション記録の行」。
    # 文言と件数が中身と食い違うと、それ自体が事故型「腐った記述」になる。0件なら何も足さない。
    case "$index_file" in
      */research/INDEX.md)
        # 表の行 `| NN |` と、旧版の名前一覧の `#NN`(バッククォート付き)の両方を数える
        below_count="$(printf '%s' "$below" | grep -oE '`#[0-9]+`|^\| *[0-9]+ *\|' | wc -l | tr -d ' \n' || true)"
        if [ "${below_count:-0}" -gt 0 ] 2>/dev/null; then
          context+=$'\n\n'"> **（この下に完了テーマ ${below_count} 件があるが、注入していない。新しいテーマフォルダを作る前に、必ず \`ls research/\` か \`research/INDEX.md\` 本体で既存テーマを確認すること。）**"
        fi
        ;;
      */memory/INDEX.md)
        below_count="$(printf '%s' "$below" | grep -cE '^\| *20[0-9][0-9]-' | tr -d ' \n' || true)"
        also=""
        if [ -f "$ROOT/memory/ARCHIVE.md" ]; then also="（旧版から更新した場合は \`memory/ARCHIVE.md\` も）"; fi
        if [ "${below_count:-0}" -gt 0 ] 2>/dev/null; then
          context+=$'\n\n'"> **（この下に古いセッション記録 ${below_count} 行があるが、注入していない。過去に同じ相談をしていないか確かめるときは \`memory/INDEX.md\` 本体${also}を開くこと。）**"
        fi
        ;;
      *)
        context+=$'\n\n'"> **（この下は注入していない。全文は \`${index_file#"$ROOT"/}\` にある。）**"
        ;;
    esac
  else
    context+="$(cat "$index_file")"
  fi
done

# 警告(あれば)を先頭にまとめる。すべて空なら何も足さない。
notes=""
for note in "$behind_note" "$setup_note" "$health_note"; do
  [ -n "$note" ] || continue
  [ -z "$notes" ] || notes+=$'\n\n'
  notes+="$note"
done

index_context="$context"
if [ -z "$context" ]; then
  # 注入するものが無くても、警告だけは出す価値がある。
  [ -n "$notes" ] || exit 0
  context="$notes"
else
  [ -z "$notes" ] || context="$notes"$'\n\n---\n\n'"$context"
fi

# --------------------------------------------------------------------------
# (3-c) 回復行 — **出力のいちばん先頭に置く**。
#
# 万一この出力がハーネスに退避されても、会話に載る先頭2,000字は必ず生き残る。
# **そこに回復手順が書いてあれば、退避は静かな事故ではなくなる。**
# 本家で実測した12回の注入では、この行が無かったために「継続中の宿題」も
# 「進行中テーマ」もプレビューの外にあり、退避に気づかないまま作業が進んでいた。
# 短く保つこと(先頭2,000字を食うため)。索引を注入しない回(警告だけ)には付けない。
# --------------------------------------------------------------------------
if [ -n "$index_context" ]; then
  context="> **この行が見えていて、下の「継続中の宿題」が見えないなら、注入は途中で失われています。**
> その場合は \`<persisted-output>\` が示す退避ファイルを \`Read\` するか、\`memory/INDEX.md\` と
> \`research/INDEX.md\` を自分で開いてから作業を始めてください。

---

$context"
fi

# --------------------------------------------------------------------------
# (3-b) このセッションの「オーバヘッド」(警告文＋区切り)の実測値を控える。
#
# **なぜ要るか**: 切り詰めが起きる線は `INJECT_LIMIT`(下記)だが、それが見るのは
# **警告文を含むフック出力の全体**で、`index-health.py` が測るのは**2ファイルだけ**。
# 差はオーバヘッドぶんで、**警告の出方によって0〜1,400字ほど動く**(4種類あり、
# とくに health の指摘は「予算を超えると出る」ので、超過するほど切り詰め点が下がる)。
# 固定値で見込むと、警告が重なった日に切り詰めへ間に合わない(本家で実測)。
#
# → **毎セッション実測してここに置き、`index-health.py` が読む。**
#    `.claude/state/` は .gitignore 済みなので、コミットには出ない。
# --------------------------------------------------------------------------
notes_state_dir="$ROOT/.claude/state"
if have_py && mkdir -p "$notes_state_dir" 2>/dev/null; then
  # 数え方は index-health.py に合わせる: フック出力の全体 − **INDEXファイルの実サイズの和**。
  # `$(cat …)` は末尾の改行を落とすので、$context 側から引くとその分ずれる(実測5字)。
  printf '%s' "$context" | "$PY" -c '
import pathlib, sys
try:
    n = len(sys.stdin.buffer.read().decode("utf-8"))
    for f in sys.argv[2:]:
        q = pathlib.Path(f)
        if q.is_file():
            t = q.read_text(encoding="utf-8")
            # 窓化(INJECT-CUT)されていれば注入したぶんだけ引く(index-health.py と同じ切り方)
            lines = t.splitlines(keepends=True)
            for i, line in enumerate(lines):
                if line.lstrip().startswith("<!-- INJECT-CUT"):
                    t = "".join(lines[:i]); break
            n -= len(t)
    if n >= 0:
        pathlib.Path(sys.argv[1], "notes-chars").write_text(str(n), encoding="utf-8")
except Exception:
    pass
' "$notes_state_dir" "${INDEX_FILES[@]}" 2>/dev/null || true
fi

# --------------------------------------------------------------------------
# (4) ハーネスの注入上限で、こちらから先に切り詰める。
#
# **本家で実測しなおした結果、以前の推定(16,384字)は誤りだった。**
# 本家に残っていたセッション開始時の注入12件を全部測ったところ、**12件すべてが
# ファイルへ退避されていた**(会話に載るのは先頭2,000字だけ)。退避された最小は14,496字で、
# 旧 INJECT_LIMIT=15,800 は**一度も退避を防げていなかった**。
# 単位は「字」(ハーネスの報告値 "14.9KB" は 15,233÷1024 に一致し、バイト数とは不一致)。
# Claude Code 本体もフックの追加コンテキストを **10,000字** で打ち切る定数を持っており、
# ハーネス自身の「安全圏」は1万字である。**だから上限はその内側の 9,600字に置く。**
#
# **これが最悪の壊れ方**である理由は、フックが正常終了しエラーも出ないこと。
# フックが「自分で切った」と報告するので、防護が効いているように見えてしまう。
#
# **だから黙って消させない。** 上限より手前でこちら側が切り、
# **何字落としたかと、どこを読み直せばよいかを本文に書く。**
# さらに出力の先頭に回復行((3-c))を置き、実寸を(5)で記録して次回の点検が確かめる。
# 切る場所は末尾(research/INDEX.md の後ろ側)で、行の途中では切らない。
#
# python が無い環境では bash の文字数(UTF-8 ロケール)で同じ切り方をする。
# `wc -m` はバイト数を返す環境があるので使わない。
# --------------------------------------------------------------------------
INJECT_LIMIT=9600    # Claude Code 本体の上限(10,000字)の内側。本家の実測では退避の最小は14,496字

if have_py; then
  context="$(printf '%s' "$context" | LIMIT="$INJECT_LIMIT" "$PY" -c '
import os, sys

s = sys.stdin.buffer.read().decode("utf-8")
limit = int(os.environ["LIMIT"])

if len(s) <= limit:
    sys.stdout.buffer.write(s.encode("utf-8"))
    raise SystemExit

banner_tpl = (
    "> **⚠️ 記憶の注入を切り詰めました（全 {total:,} 字 → {kept:,} 字）。**\n"
    "> 大きすぎるフック出力はハーネスが**先頭2,000字のプレビューだけに差し替える**ため、\n"
    "> 黙って消えるのを避けてこちら側で先に切っています。\n"
    "> **落としたのは末尾（`research/INDEX.md` の後ろ側）です。**\n"
    "> **既存テーマの続きかどうかを判断する前に、`research/INDEX.md` を直接開いてください。**\n"
    "> 恒久対応は棚卸し（`tools/index-tidy.md`）で字数を戻すこと。\n\n---\n\n"
)
footer_tpl = (
    "\n\n> **⚠️ 上限のためここで打ち切りました（残り {dropped:,} 字）。"
    "全文は `research/INDEX.md` にあります。**\n"
)

# バナーとフッタの長さぶんを見込んで本体を切る(桁数の変動は数字なので数字で埋める)
overhead = len(banner_tpl.format(total=999999, kept=999999)) + len(footer_tpl.format(dropped=999999))
keep = max(0, limit - overhead)

cut = s[:keep]
nl = cut.rfind("\n")
if nl > keep // 2:
    cut = cut[:nl]

sys.stdout.buffer.write((
    banner_tpl.format(total=len(s), kept=len(cut))
    + cut
    + footer_tpl.format(dropped=len(s) - len(cut))
).encode("utf-8"))
')"
elif [ "${#context}" -gt "$INJECT_LIMIT" ]; then
  total=${#context}
  keep=$((INJECT_LIMIT - 420))
  cut="${context:0:$keep}"
  cut_nl="${cut%$'\n'*}"
  [ "${#cut_nl}" -gt $((keep / 2)) ] && cut="$cut_nl"
  context="> **⚠️ 記憶の注入を切り詰めました（全 ${total} 字 → ${#cut} 字）。**
> 大きすぎるフック出力はハーネスが**先頭2,000字のプレビューだけに差し替える**ため、
> 黙って消えるのを避けてこちら側で先に切っています。
> **落としたのは末尾（\`research/INDEX.md\` の後ろ側）です。**
> **既存テーマの続きかどうかを判断する前に、\`research/INDEX.md\` を直接開いてください。**
> 恒久対応は棚卸し（\`tools/index-tidy.md\`）で字数を戻すこと。

---

${cut}

> **⚠️ 上限のためここで打ち切りました（残り $((total - ${#cut})) 字）。全文は \`research/INDEX.md\` にあります。**
"
fi

# --------------------------------------------------------------------------
# (5) **この注入が実際に何字だったかを控える。**
#
# 本家では、注入が12回連続でハーネスに退避されていたのに誰も気づかなかった。
# フックは「自分で切った」と報告するので防護が効いているように見え、
# **効いていないことを測る仕組みが無かった。** 実寸を残しておけば、
# 次のセッションの点検(index-health.py)が上限(10,000字)に届いていないかを確かめられる。
# --------------------------------------------------------------------------
if [ -n "${notes_state_dir:-}" ] && [ -d "$notes_state_dir" ] && have_py; then
  printf '%s' "$context" | "$PY" -c '
import pathlib, sys
try:
    n = len(sys.stdin.buffer.read().decode("utf-8"))
    pathlib.Path(sys.argv[1], "inject-size").write_text(str(n), encoding="utf-8")
except Exception:
    pass
' "$notes_state_dir" 2>/dev/null || true
fi

CONTEXT="$context"
emit_context
