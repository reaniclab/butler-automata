#!/bin/bash
# record-check.py を起動する包み。python3 が無い環境(Windows の Git Bash など)では python を探す。
# どちらも無ければ何もしない(記録漏れの検知だけが無効になる。セッションは止めない)。
dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export PYTHONIOENCODING=utf-8 PYTHONUTF8=1
if command -v python3 >/dev/null 2>&1; then
  exec python3 "$dir/record-check.py"
elif command -v python >/dev/null 2>&1 && python -c 'import sys; sys.exit(0 if sys.version_info[0] == 3 else 1)' >/dev/null 2>&1; then
  exec python "$dir/record-check.py"
fi
exit 0
