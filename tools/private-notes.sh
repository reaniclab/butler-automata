#!/usr/bin/env bash
#
# 非公開メモ(層B)を一時的に復号して読む/書くための道具。
#
#   ./tools/private-notes.sh open    読む(読み取り専用) → VS Code で開く
#   ./tools/private-notes.sh edit    書く(編集可)      → VS Code で開く
#   ./tools/private-notes.sh close   変更を暗号化して戻し、平文を消す
#   ./tools/private-notes.sh status  いま平文が展開されているか
#   ./tools/private-notes.sh cat <名前>  1件だけ標準出力へ(ファイルを作らない)
#
# 平文はリポジトリの外にしか置かない(既定 /dev/shm = RAM上。再起動で消え、SSDに残らない)。
# 仕組みと運用ルールは memory/private/README.md と CLAUDE.md の「非公開メモ」が正。
set -euo pipefail
umask 077

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
ENC_DIR="$REPO_ROOT/memory/private"
RECIPIENTS="$ENC_DIR/recipients.txt"
# 平文の置き場。/dev/shm(メモリ上)があればそこ、無ければ(macOS など) $TMPDIR 配下。
if [ -n "${PRIVATE_NOTES_DIR:-}" ]; then WORK="$PRIVATE_NOTES_DIR"
elif [ -d /dev/shm ]; then WORK=/dev/shm/notes
else WORK="${TMPDIR:-/tmp}/private-notes-${USER:-me}"; fi
MANIFEST_NAME=".manifest"

die() { printf 'エラー: %s\n' "$*" >&2; exit 1; }

# sha256 は環境で名前が違う(GNU: sha256sum / macOS: shasum -a 256)。どちらも無ければ復号前に止める。
if command -v sha256sum >/dev/null 2>&1; then sha256() { sha256sum | cut -d' ' -f1; }
elif command -v shasum >/dev/null 2>&1; then sha256() { shasum -a 256 | cut -d' ' -f1; }
else die "sha256sum も shasum も見つかりません(平文の変更検知に要る)"; fi
info() { printf '%s\n' "$*" >&2; }

usage() {
  cat >&2 <<'EOF'
非公開メモ(層B)を一時的に復号して読む/書くための道具。

  private-notes.sh open    読む(読み取り専用)  → VS Code で開く
  private-notes.sh edit    書く(編集できる)    → VS Code で開く
  private-notes.sh close   変更を暗号化して戻し、平文を消す
  private-notes.sh status  いま平文が展開されているか
  private-notes.sh cat <名前>   1件だけ画面に出す(ファイルを作らない)

open / edit の指定:
  --no-code   VS Code を起動しない(復号だけする)
  --wait      VS Code の窓を閉じたら自動で close する

環境変数:
  PRIVATE_NOTES_DIR       平文の置き場(既定 /dev/shm/notes。無い環境では $TMPDIR/private-notes-<user>。リポジトリの中は拒否)
  PRIVATE_NOTES_AGE_KEY   秘密鍵そのもの(クラウドのセッション用)
  PRIVATE_NOTES_IDENTITY  鍵ファイルのパス(既定 ~/.config/age/private-notes.txt / .age)

平文はリポジトリの外にしか置かない(既定 /dev/shm = メモリ上。再起動で消え、SSDに残らない)。
仕組みと運用ルールは memory/private/README.md と CLAUDE.md の「非公開メモ」が正。
EOF
  exit "${1:-0}"
}

# ---- 平文の置き場が安全かを確かめる ------------------------------------------
check_work_dir() {
  case "$WORK" in
    "$REPO_ROOT"|"$REPO_ROOT"/*)
      die "平文の置き場 ($WORK) がリポジトリの中にあります。外を指してください。" ;;
    /*) ;;
    *) die "PRIVATE_NOTES_DIR は絶対パスにしてください: $WORK" ;;
  esac
  local parent; parent=$(dirname "$WORK")
  [ -d "$parent" ] || die "置き場の親ディレクトリがありません: $parent（PRIVATE_NOTES_DIR で別の場所を指定できます）"
}

# ---- 秘密鍵の取り出し(値は画面にもファイルにも出さない) ----------------------
AGE_KEY=""
load_key() {
  [ -n "$AGE_KEY" ] && return 0
  if [ -n "${PRIVATE_NOTES_AGE_KEY:-}" ]; then
    AGE_KEY="$PRIVATE_NOTES_AGE_KEY"                       # クラウドのセッション用
    return 0
  fi
  local f
  for f in "${PRIVATE_NOTES_IDENTITY:-}" \
           "$HOME/.config/age/private-notes.txt" \
           "$HOME/.config/age/private-notes.age"; do
    [ -n "$f" ] && [ -f "$f" ] || continue
    local first; first=$(head -1 "$f" 2>/dev/null || true)
    case "$first" in
      "age-encryption.org/v1"|"-----BEGIN AGE ENCRYPTED FILE-----")
        info "鍵ファイルの合言葉(パスフレーズ)を入力してください: $f"
        AGE_KEY=$(age -d "$f") ;;                          # 合言葉で守った鍵ファイル
      *)
        AGE_KEY=$(cat "$f") ;;                             # 平文の鍵ファイル(先頭の # 行は age が無視する)
    esac
    return 0
  done
  die "秘密鍵が見つかりません。次のどれかを用意してください:
  - 環境変数 PRIVATE_NOTES_AGE_KEY
  - ~/.config/age/private-notes.txt      (鍵をそのまま置く)
  - ~/.config/age/private-notes.age      (合言葉で守った鍵。推奨)
  - 環境変数 PRIVATE_NOTES_IDENTITY で上記いずれかのパスを指定"
}

decrypt_to_stdout() { age -d -i <(printf '%s\n' "$AGE_KEY") "$1"; }

# ---- VS Code 用の設定(平文の写しがディスクに残るのを止める) ------------------
write_vscode_settings() {
  local mode="$1" ro=""
  [ "$mode" = "ro" ] && ro='
  "files.readonlyInclude": { "**/*": true },'
  mkdir -p "$WORK/.vscode"
  cat > "$WORK/.vscode/settings.json" <<EOF
{
  "//": "非公開メモの一時作業場。平文の写しがディスクに残らないようにするための設定。",$ro
  "workbench.localHistory.enabled": false,
  "files.hotExit": "off",
  "files.autoSave": "off",
  "git.enabled": false,
  "telemetry.telemetryLevel": "off",
  "workbench.editorAssociations": { "*.age": "default" }
}
EOF
}

# ---- open / edit -------------------------------------------------------------
cmd_open() {
  local mode="$1"; shift
  local launch=1 wait_flag=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --no-code) launch=0 ;;
      --wait) wait_flag=1 ;;
      *) die "知らない指定です: $1" ;;
    esac
    shift
  done

  check_work_dir
  [ -d "$ENC_DIR" ] || die "暗号文の置き場がありません: $ENC_DIR"
  if [ -e "$WORK" ]; then
    die "すでに平文が展開されています: $WORK
  先に close してください:  $0 close"
  fi
  load_key

  mkdir -p "$WORK"
  local n=0 f base
  : > "$WORK/$MANIFEST_NAME"
  for f in "$ENC_DIR"/*.age; do
    [ -e "$f" ] || continue
    base=$(basename "$f" .age)
    decrypt_to_stdout "$f" > "$WORK/$base"
    printf '%s  %s\n' "$(sha256 < "$WORK/$base")" "$base" >> "$WORK/$MANIFEST_NAME"
    n=$((n + 1))
  done
  [ "$n" -gt 0 ] || die "暗号文が1件もありません: $ENC_DIR"

  if [ "$mode" = "ro" ]; then
    chmod 400 "$WORK"/*.md 2>/dev/null || true
    write_vscode_settings ro
  else
    write_vscode_settings rw
  fi

  local label="編集可"; [ "$mode" = "ro" ] && label="読み取り専用"
  info "$n 件を復号しました → $WORK  ($label)"
  if [ "$launch" = 1 ] && command -v code >/dev/null 2>&1; then
    if [ "$wait_flag" = 1 ]; then
      code --wait -n "$WORK" || true
      cmd_close
      return
    fi
    code -n "$WORK" || info "VS Code の起動に失敗しました。手で開いてください: $WORK"
  fi
  info ""
  info "読み終えたら必ず:  $0 close"
}

# ---- close -------------------------------------------------------------------
cmd_close() {
  check_work_dir
  if [ ! -d "$WORK" ]; then
    info "展開されている平文はありません。"
    return 0
  fi
  [ -f "$RECIPIENTS" ] || die "公開鍵がありません: $RECIPIENTS"

  local changed=0 added=0 f base old new
  for f in "$WORK"/*; do
    [ -f "$f" ] || continue
    base=$(basename "$f")
    case "$base" in "$MANIFEST_NAME"|.*) continue ;; esac
    new=$(sha256 < "$f")
    old=$(awk -v b="$base" '$2 == b { print $1 }' "$WORK/$MANIFEST_NAME" 2>/dev/null || true)
    if [ -z "$old" ]; then
      case "$base" in
        *.md) ;;
        *) info "⚠ 拡張子が .md ではないので暗号化しません: $base"; continue ;;
      esac
      age -R "$RECIPIENTS" -a -o "$ENC_DIR/$base.age" "$f"
      info "＋ 新規: $base.age"
      added=$((added + 1))
    elif [ "$old" != "$new" ]; then
      age -R "$RECIPIENTS" -a -o "$ENC_DIR/$base.age" "$f"
      info "✎ 更新: $base.age"
      changed=$((changed + 1))
    fi
  done

  # 平文側で消したファイルがあっても暗号文は消さない(取り返しがつかないため)
  if [ -f "$WORK/$MANIFEST_NAME" ]; then
    while read -r _ base; do
      [ -n "$base" ] || continue
      [ -e "$WORK/$base" ] || info "⚠ 平文が見当たりません(暗号文はそのまま残します): $base"
    done < "$WORK/$MANIFEST_NAME"
  fi

  chmod -R u+w "$WORK" 2>/dev/null || true
  if command -v shred >/dev/null 2>&1; then
    find "$WORK" -type f -exec shred -u {} + 2>/dev/null || true
  fi
  rm -rf "$WORK"

  info "平文を消しました。暗号文の変更: 更新 $changed 件 / 新規 $added 件"
  if [ $((changed + added)) -gt 0 ]; then
    info ""
    info "コミットは定型メッセージで(話題を書かない):"
    info "  git -C \"$REPO_ROOT\" add memory/private && git -C \"$REPO_ROOT\" commit -m '非公開メモを更新'"
  fi
}

# ---- status ------------------------------------------------------------------
cmd_status() {
  check_work_dir
  if [ ! -d "$WORK" ]; then
    printf '施錠中(平文は展開されていません)。暗号文 %s 件。\n' \
      "$(find "$ENC_DIR" -name '*.age' | wc -l)"
    return 0
  fi
  local n dirty=0 f base old new
  n=$(find "$WORK" -maxdepth 1 -type f ! -name "$MANIFEST_NAME" ! -name '.*' | wc -l)
  for f in "$WORK"/*; do
    [ -f "$f" ] || continue
    base=$(basename "$f")
    case "$base" in "$MANIFEST_NAME"|.*) continue ;; esac
    new=$(sha256 < "$f")
    old=$(awk -v b="$base" '$2 == b { print $1 }' "$WORK/$MANIFEST_NAME" 2>/dev/null || true)
    [ "$old" = "$new" ] || dirty=$((dirty + 1))
  done
  printf '⚠ 開錠中: %s に平文 %s 件(未反映の変更 %s 件)。読み終えたら close してください。\n' \
    "$WORK" "$n" "$dirty"
}

# ---- cat ---------------------------------------------------------------------
cmd_cat() {
  [ $# -ge 1 ] || die "ファイル名を指定してください(例: INDEX.md / 2026-08-27-p01.md)"
  local name="$1" f
  f="$ENC_DIR/$name"
  [ -e "$f" ] || f="$ENC_DIR/$name.age"
  [ -e "$f" ] || f="$ENC_DIR/$name.md.age"
  [ -e "$f" ] || die "見つかりません: $name"
  load_key
  decrypt_to_stdout "$f"
}

case "${1:-}" in
  open)   shift; cmd_open ro "$@" ;;
  edit)   shift; cmd_open rw "$@" ;;
  close|lock) cmd_close ;;
  status) cmd_status ;;
  cat)    shift; cmd_cat "$@" ;;
  -h|--help|help|"") usage 0 ;;
  *) printf 'エラー: 知らないコマンドです: %s\n\n' "$1" >&2; usage 1 ;;
esac
