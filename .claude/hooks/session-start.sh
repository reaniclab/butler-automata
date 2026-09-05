#!/bin/bash
set -euo pipefail

# ==========================================================================
# SessionStart フック
#
#   (0) JSONの読み書きに jq か python3 のどちらかを使う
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

read_session_id() {
  if have jq; then
    printf '%s' "$hook_input" | jq -r '.session_id // empty' 2>/dev/null || true
  elif have python3; then
    printf '%s' "$hook_input" | python3 -c '
import json, sys
try:
    print(json.load(sys.stdin).get("session_id") or "")
except Exception:
    pass
' 2>/dev/null || true
  fi
}

read_cwd() {
  if have jq; then
    printf '%s' "$hook_input" | jq -r '.cwd // empty' 2>/dev/null || true
  elif have python3; then
    printf '%s' "$hook_input" | python3 -c '
import json, sys
try:
    print(json.load(sys.stdin).get("cwd") or "")
except Exception:
    pass
' 2>/dev/null || true
  fi
}

# 注入する本文は環境変数で渡す(引数だとクォートで壊れやすいため)。
emit_context() {
  if have jq; then
    jq -n --arg content "$CONTEXT" '{
      hookSpecificOutput: {
        hookEventName: "SessionStart",
        additionalContext: $content
      }
    }'
  elif have python3; then
    python3 -c '
import json, os
print(json.dumps({
    "hookSpecificOutput": {
        "hookEventName": "SessionStart",
        "additionalContext": os.environ["CONTEXT"],
    }
}, ensure_ascii=False))
'
  else
    echo "session-start.sh: jq も python3 も見つからず、記憶を注入できません。" >&2
    echo "  → WSL なら 'sudo apt install jq' で解決します。" >&2
    exit 2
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
if git -C "$ROOT" rev-parse --git-dir >/dev/null 2>&1 && have timeout; then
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
  if [ -n "$remote" ] && GIT_TERMINAL_PROMPT=0 timeout 8 git -C "$ROOT" \
       fetch --quiet "$remote" "$branch" >/dev/null 2>&1; then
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
  if have python3 && ! python3 -c 'import pymupdf, PIL' >/dev/null 2>&1; then
    missing="${missing:+${missing} / }pymupdf・pillow"
  fi
  # Officeの3種。無いと Word/Excel/PowerPoint が一切読めない(Readツールはbinaryとして拒否する)。
  # スキル側のSKILL.mdは「preinstalled」前提で書かれているが、この環境には入っていない。
  if have python3 && ! python3 -c 'import openpyxl, docx, pptx' >/dev/null 2>&1; then
    missing="${missing:+${missing} / }openpyxl・python-docx・python-pptx"
  fi
  # git-lfs。大きいファイルをGitHubに置く経路。鍵は要らない(プロキシが認証を代行する)。
  have git-lfs || missing="${missing:+${missing} / }git-lfs"
  if [ -n "$missing" ]; then
    setup_note="> **注意: セットアップスクリプトの導入物が入っていません(不足: ${missing})。**
> 環境キャッシュでスキップされたか、環境ダイアログ側がまだ古いかのどちらかです。
> **poppler-utils が無いと \`Read\` ツールはPDFを一切開けません。**
> **openpyxl・python-docx・python-pptx が無いと Word/Excel/PowerPoint が一切読めません。**
> 必要になった時点でその場で入れてよい(数秒。**apt は \`apt-get update\` を先に打つこと**):
> \`apt-get update -qq && apt-get install -y -qq poppler-utils git-lfs\`
> \`pip install --quiet pymupdf pillow openpyxl python-docx python-pptx\`
> 恒久対応は環境ダイアログの Setup script 欄の見直し(写しは tools/setup-script.sh)。
> **これは利用者が手元で実行できる確認ではないので、利用者に確認を依頼しないこと。**"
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
if have python3 && [ -f "$health_script" ]; then
  if have timeout; then
    health_note="$(timeout 5 python3 "$health_script" --quiet 2>/dev/null || true)"
  else
    health_note="$(python3 "$health_script" --quiet 2>/dev/null || true)"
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
    below_count="$(sed -n '/^[[:space:]]*<!-- INJECT-CUT/,$p' "$index_file" | grep -oE '#[0-9]+' | wc -l | tr -d ' \n' || true)"
    context+=$'\n\n'"> **（この下に完了テーマ ${below_count} 件の名前一覧があるが、注入していない。新しいテーマフォルダを作る前に、必ず \`ls research/\` か \`research/INDEX.md\` 本体で既存テーマを確認すること。）**"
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

if [ -z "$context" ]; then
  # 注入するものが無くても、警告だけは出す価値がある。
  [ -n "$notes" ] || exit 0
  context="$notes"
else
  [ -z "$notes" ] || context="$notes"$'\n\n---\n\n'"$context"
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
if have python3 && mkdir -p "$notes_state_dir" 2>/dev/null; then
  # 数え方は index-health.py に合わせる: フック出力の全体 − **INDEXファイルの実サイズの和**。
  # `$(cat …)` は末尾の改行を落とすので、$context 側から引くとその分ずれる(実測5字)。
  CTX="$context" python3 -c '
import os, pathlib, sys
try:
    n = len(os.environ["CTX"])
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
# 本家の環境で実測: フック出力が17,352字のとき、ハーネスは
#   "Output too large (16.9KB). Full output saved to: ... Preview (first 2KB):"
# として**全文をファイルへ退避し、会話には先頭2KBのプレビューしか載せなかった。**
# 報告値の 16.9KB は 17352÷1024 に一致するので、**単位は字**(バイトではない)。
# 上限は 16,384字(16KiB) と推定される。
#
# **これが最悪の壊れ方**である理由は、フックが正常終了しエラーも出ないこと。
# 「継続中の宿題」が丸ごと見えないまま1セッション進み、決着済みの判断を
# 利用者にもう一度求める事故が実際に起きた。
#
# **だから黙って消させない。** 上限より手前でこちら側が切り、
# **何字落としたかと、どこを読み直せばよいかを本文に書く。**
# 切る場所は末尾(research/INDEX.md の後ろ側)で、行の途中では切らない。
#
# python3 が無い環境では切り詰めない(文字数を正しく数える手段が無いため。
# この環境の `wc -m` はバイト数を返す)。WSLの既定イメージには python3 がある。
# --------------------------------------------------------------------------
INJECT_LIMIT=15800   # 推定上限16,384字に対する安全側の値

if have python3; then
  context="$(CONTEXT="$context" LIMIT="$INJECT_LIMIT" python3 -c '
import os, sys

s = os.environ["CONTEXT"]
limit = int(os.environ["LIMIT"])

if len(s) <= limit:
    sys.stdout.write(s)
    raise SystemExit

banner_tpl = (
    "> **⚠️ 記憶の注入を切り詰めました（全 {total:,} 字 → {kept:,} 字）。**\n"
    "> ハーネスは約16,384字を超えるフック出力を**先頭2KBのプレビューだけに差し替える**ため、\n"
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

sys.stdout.write(
    banner_tpl.format(total=len(s), kept=len(cut))
    + cut
    + footer_tpl.format(dropped=len(s) - len(cut))
)
')"
fi

export CONTEXT="$context"
emit_context
