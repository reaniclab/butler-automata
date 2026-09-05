#!/usr/bin/env python3
"""Stopフック — 記録の書き忘れを検知する。

このワークスペースの弱点は「セッションが終わったのに何も記録されていない」こと。
CLAUDE.mdに「重要な会話・決定事項があれば記録する」と書いてあっても、
Claudeが気づかなければそれまでなので、機械的に検知する。

ハーネス側の ~/.claude/stop-hook-git-check.sh が「未コミット・未追跡・未プッシュ」を
既にブロックしているため、ここはそれと重複せず
「そもそも memory/ にも research/ にも一度も書いていない」ケースだけを見る。

判定に使う基準点はセッション開始時のHEAD。session-start.sh が
.claude/state/<session_id>.base に控えている。

安全側の設計:
  - 1セッションにつき最大1回しか発火しない(.warned マーカー)。
  - 判断材料が欠けている場合は黙って通す。誤って作業を止めないことを優先する。
  - 「記録しろ」ではなく「記録すべきか判断しろ」と促す。重要度の判断はClaudeの仕事。
"""

import json
import os
import re
import subprocess
import sys

# これ以上のユーザー発話があったセッションは「記録の要否を検討する価値がある」とみなす。
MIN_USER_TURNS = 3

# 記録先とみなすディレクトリ。
RECORD_DIRS = ["memory", "research"]


def git(repo, *args):
    """gitを呼んで標準出力を返す。失敗したらNone。"""
    try:
        r = subprocess.run(
            ["git", "-C", repo, *args],
            capture_output=True, text=True, timeout=10,
        )
        return r.stdout.strip() if r.returncode == 0 else None
    except Exception:
        return None


def count_user_turns(transcript_path, limit):
    """トランスクリプトから実ユーザー発話を数える。limitに達したら打ち切る。

    type=="user" の行にはツール結果も含まれるので、それらは除外する。
    """
    n = 0
    try:
        with open(transcript_path, encoding="utf-8") as f:
            for line in f:
                try:
                    d = json.loads(line)
                except Exception:
                    continue
                if d.get("type") != "user" or d.get("isMeta"):
                    continue
                content = d.get("message", {}).get("content")
                if isinstance(content, str):
                    n += 1
                elif isinstance(content, list):
                    if not any(
                        isinstance(b, dict) and b.get("type") == "tool_result"
                        for b in content
                    ):
                        n += 1
                if n >= limit:
                    break
    except Exception:
        return None
    return n


def resolve_repo(payload):
    """ワークスペースの根と、CLAUDE_PROJECT_DIR を返す。

    通常は CLAUDE_PROJECT_DIR。ただし git worktree のセッションで途中から worktree に入ると、
    CLAUDE_PROJECT_DIR は元のフォルダを指したままになり、フック入力の cwd だけが worktree を指す
    (公式ドキュメント Worktrees「Hook paths don't follow the worktree」)。
    そこで cwd の属する checkout がこのワークスペース(このフックを持つ)なら、それを根にする。
    """
    project = os.environ.get("CLAUDE_PROJECT_DIR") or ""
    cwd = payload.get("cwd") or ""
    if cwd and os.path.isdir(cwd):
        top = git(cwd, "rev-parse", "--show-toplevel")
        if top and os.path.isfile(os.path.join(top, ".claude", "hooks", "record-check.py")):
            return top, project
    return project or cwd or os.getcwd(), project


def main():
    try:
        payload = json.load(sys.stdin)
    except Exception:
        return 0

    # 無限ループ防止。このフックが原因で継続した回のStopでは何もしない。
    if payload.get("stop_hook_active") is True:
        return 0

    repo, project = resolve_repo(payload)

    session_id = str(payload.get("session_id") or "")
    session_id = re.sub(r"[^A-Za-z0-9_-]", "", session_id)
    if not session_id:
        return 0

    state_dir = os.path.join(repo, ".claude", "state")
    base_file = os.path.join(state_dir, f"{session_id}.base")
    warned_file = os.path.join(state_dir, f"{session_id}.warned")
    # worktree に入る前に SessionStart が元のフォルダへ基準点を書いていた場合は、そちらを読む。
    if not os.path.exists(base_file) and project and project != repo:
        alt = os.path.join(project, ".claude", "state", f"{session_id}.base")
        if os.path.exists(alt):
            base_file = alt

    # 一度知らせたら、そのセッションではもう言わない。
    if os.path.exists(warned_file):
        return 0

    # 基準点が無ければ判定できない(SessionStartフックが動かなかった等)。黙って通す。
    try:
        with open(base_file, encoding="utf-8") as f:
            base = f.read().strip()
    except Exception:
        return 0
    if not re.fullmatch(r"[0-9a-f]{7,40}", base):
        return 0

    # (1) セッション開始以降に memory/ research/ を触ったコミットがあるか。
    committed = git(repo, "rev-list", "--count", f"{base}..HEAD", "--", *RECORD_DIRS)
    if committed is None:
        return 0  # 基準点が失われている(強制プッシュ等)。判定を諦める。
    if committed.isdigit() and int(committed) > 0:
        return 0

    # (2) 未コミットでも書きかけがあるなら書き忘れではない。
    #     (コミット漏れ自体はハーネス側のフックが別途ブロックする)
    pending = git(repo, "status", "--porcelain", "--", *RECORD_DIRS)
    if pending is None or pending:
        return 0

    # (3) 短いセッションは対象外。ここで初めてトランスクリプトを読む。
    transcript = payload.get("transcript_path")
    if not transcript:
        return 0
    turns = count_user_turns(transcript, MIN_USER_TURNS)
    if turns is None or turns < MIN_USER_TURNS:
        return 0

    try:
        os.makedirs(state_dir, exist_ok=True)
        with open(warned_file, "w", encoding="utf-8") as f:
            f.write("1")
    except Exception:
        return 0  # マーカーを書けないなら発火しない(繰り返し警告を避ける)

    print(
        "【記録の確認】このセッションでは memory/ にも research/ にも何も記録されていません。\n"
        "CLAUDE.md の運用ルールに照らして、記録すべき内容があるか判断してください。\n"
        "  - 調べ物だった → research/<テーマslug>/ にまとめる(クラウド版なら report.html を Artifact で公開する)\n"
        "  - 決定・指示があった → memory/YYYY-MM-DD-<短い説明>.md に記録し INDEX に1エントリ追加\n"
        "  - どちらでもない → 記録は不要。その旨を一言添えて終了してよい\n"
        "この確認は1セッションにつき1回だけです。",
        file=sys.stderr,
    )
    return 2


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception:
        # フックの不具合でセッションを止めない。
        sys.exit(0)
