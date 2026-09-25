# HANDOVER — このワークスペースを初期化する手順（Claude Code が読む）

<!-- claude-workspace-template v1.0.9（2026-09-25） -->

**読者は Claude Code。** 利用者が「`HANDOVER.md` を読んで、書いてあるとおりに初期化して」と頼んだセッション、または
配布ページの一言「https://template.reanic.page にアクセスして、私の執事をここに呼んで」を貼ったセッションで読む。
人向けの説明は配布元の解説ページ（https://template.reanic.page ）にある（利用者はそれを読んでここに来ている）。
**利用者は情報リテラシーが無い前提**——質問は既定値付きで1回だけ、用語には日常語を添え、やることは番号付きで短く。

この手順は**共通部（1〜7章）**と、末尾の**クラウド版の補足**・**デスクトップ版の補足**からなる。
1章で判定した側の補足だけ読めばよい。

**進め方の原則:**

- **利用者に確認を求めるのは「人にしかできないこと」だけ**（画面操作・鍵の作成・方針の選択）。手順は黙って進め、終わりにまとめて報告する。
- **途中で失敗したら、推測で先へ進まない。** どこで止まったかと、何ができなかったかを報告して終わる。
- **利用者は専門家ではない前提で報告する。** 用語は日常語の説明を添え、利用者がやることは番号付きで短く書く。

## 0. これは何か（30秒）

このテンプレートは「会話の記憶が続く Claude Code の個人ワークスペース」の雛形です。中身は:

| 区分 | ファイル | 役割 |
| --- | --- | --- |
| 必須 | `CLAUDE.md` | 毎セッション読まれるルールブック |
| 必須 | `.claude/settings.json` `.claude/hooks/session-start.sh` `.claude/hooks/record-check.sh` `.claude/hooks/record-check.py` | 記憶の自動読み込み（SessionStart）と記録漏れの検知（Stop。登録されているのは `record-check.sh` で、Python を探して `record-check.py` を起動する） |
| 必須 | `memory/` `research/` | 記憶の置き場（索引2枚の、目印 `<!-- INJECT-CUT -->` より上が毎セッション注入される） |
| 必須 | `tools/index-health.py` `tools/index-tidy.md` `tools/index-tidy.log` | 索引の点検と棚卸しの手順 |
| 必須 | `.gitattributes` `.gitignore` | 改行コードの固定と、一時ファイル・平文の誤コミット防止 |
| 任意 | `.mcp.json.example` | 外部サービス接続（MCP）の雛形 |
| 任意 | `tools/setup-script.sh` | クラウド版の導入物の一覧（環境ダイアログに貼る写し） |
| 任意 | `memory/private/` `tools/private-notes.sh` | 非公開メモ（暗号化した記録） |
| 任意 | `tools/make-standalone.py` | デスクトップ版でレポートをブラウザで開くための包み |
| 任意 | `tools/OPTIONS.md` | 動作設定のオプション（相談役 advisor など）を後から足す・戻す手順 |

**この手順が終わると**: 次に開いた新しいセッションから、索引2枚が自動で読み込まれ、記録を忘れると終了時に確認が入る。

## 1. 環境を判定する（共通）

次を実行して、結果を控える（報告に使う）:

```
pwd; git rev-parse --show-toplevel 2>&1; ls -a
echo "REMOTE=${CLAUDE_CODE_REMOTE_SESSION_ID:-}"; echo "PROJECT_DIR=${CLAUDE_PROJECT_DIR:-}"
python3 --version; git --version; command -v jq || echo "jq: なし(不要)"
git remote -v; git branch --show-current; git rev-parse --git-common-dir; git --version
```

| 見るもの | 判定 |
| --- | --- |
| `CLAUDE_CODE_REMOTE_SESSION_ID` が入っている | **クラウド版**（claude.ai/code）。末尾の「クラウド版の補足」を読む |
| 入っていない | **デスクトップ版**（CLI／VS Code拡張）。「デスクトップ版の補足」を読む |
| `pwd` がリポジトリの中（`git rev-parse --show-toplevel` が成功する） | 通常。フックは動く |
| `pwd` がリポジトリの**親**で、複数のリポジトリが並んでいる | **複数リポジトリのセッション。フックは動かない。** 先に `cd <このリポジトリ>` してから2章以降を実行する。初期化は続けてよいが、6章の「新しいセッションで確かめる」は「このリポジトリだけを選んだ新しいセッション」でやるよう利用者に伝える |
| `python3` も `python` も無い（Windows でありうる） | 記憶の注入は素の bash でも動くが、点検（`index-health.py`）と記録漏れの検知（`record-check.py`）は Python が要る。6章の報告で Python の導入を頼む（`winget install -e --id Python.Python.3.12`、または Microsoft Store の Python。入れたらアプリを再起動） |
| `git --version` が 2.28 未満 | `git init -b` が使えない。2章の代替コマンドを使う（動作はする） |
| `git rev-parse --show-toplevel` が失敗する（Git 管理されていないフォルダ） | デスクトップ版でありうる。`git init -b main` してから続ける（手元だけの運用でも履歴は要る） |
| `git rev-parse --git-common-dir` が `.git` 以外を指す（例: `.claude/worktrees/…` の中） | **worktree のセッション**（デスクトップアプリの既定）。ブランチは自動で切られている。`main` へのマージは元のフォルダで行う（「デスクトップ版の補足」） |
| `git remote -v` が空 | **リモート無し**の運用（デスクトップ版。GitHub にもオンプレミスの Git サーバにも置かない）。push の手順を省き、6章でバックアップを勧める |

## 2. ファイルの配置を確かめる（共通）

期待するファイルは0章の表のとおり。`ls -a` と `ls .claude/hooks tools memory research` で確かめ、次のどれかに当たる:

- **(a) 揃っている**（利用者が zip を展開してコミット済み） → 3章へ。
- **(b) zip がある**（チャットに添付されている＝クラウド版なら `/mnt/user-data/uploads/*.zip`、
  またはリポジトリ直下にアップロードされている）→ 中身を確かめてから展開する:

      unzip -l <zip> | head -20            # ルート直下に CLAUDE.md と .claude/ があること
      unzip -o <zip> -d "$(git rev-parse --show-toplevel)"
      # リポジトリ直下に置かれていた zip は展開後に消す（追跡済みでも未追跡でも）:
      git rm -q <zip> 2>/dev/null || rm -f <zip>

- **(c) 何も無いが、配布元に到達できる**（パソコン版で、空のフォルダを選んだだけの状態など） → 取得して展開する:

      curl -fsSL https://template.reanic.page/latest.zip -o /tmp/butler-automata.zip
      unzip -l /tmp/butler-automata.zip | head -20     # ルート直下に CLAUDE.md と .claude/ があること
      unzip -o /tmp/butler-automata.zip -d . && rm /tmp/butler-automata.zip

  `unzip` が無ければ `python3 -m zipfile -e /tmp/butler-automata.zip .`。Git 管理されていないフォルダなら先に
  `git init -b main 2>/dev/null || { git init && git symbolic-ref HEAD refs/heads/main; }`（古い git は `-b` が無い）。
  取得した zip の `sha256sum`（macOS は `shasum -a 256`）を控え、6章の報告に書く（利用者が種リポジトリの `SHA256SUMS` と見比べられる）。
  **`git` が無い**（Windows で `git --version` が失敗する）なら、利用者に Git for Windows を入れてもらう
  （`winget install --id Git.Git -e --source winget`。Claude Desktop はその後に再起動が要る）。
- **(d) 何も無く、配布元にも到達できない**（ネットワークが閉じている） → 利用者に「配布元から zip をダウンロードして、このチャットに添付するか、リポジトリに展開してください」と頼んで止まる。

揃ったら整える:

```
chmod +x .claude/hooks/*.sh .claude/hooks/*.py tools/*.py tools/*.sh
grep -rl $'\r' .claude tools CLAUDE.md memory research 2>/dev/null || echo "CRLFなし"   # 何も出なければ正常
# 種リポジトリの同期用ワークフローが複製されていたら消す（利用者のリポジトリでは要らない。種リポジトリ以外では動かない作りだが、念のため）
[ -e .github/workflows/sync-from-site.yml ] && { git rm -rq .github/workflows/sync-from-site.yml 2>/dev/null || rm -rf .github/workflows/sync-from-site.yml; }
git add -A
# Windows（core.fileMode=false）でも索引側の実行ビットを立てる。これが無いと、クラウドや Linux に持ち込んだときフックが動かない
git update-index --chmod=+x .claude/hooks/session-start.sh .claude/hooks/record-check.sh .claude/hooks/record-check.py tools/index-health.py tools/make-standalone.py tools/private-notes.sh tools/setup-script.sh
git status --short | head
```

CRLF のファイルが出たら `sed -i 's/\r$//' <ファイル>` で直す（Windows側で展開すると混入することがある）。

## 3. 個人化する（共通・利用者に聞くのは1回だけ）

次の3点を**1つのメッセージで**聞く。既定値を示し、「全部そのままで」と答えられるようにする。**答えが無い・分からないと言われたら既定で進める**（聞き直さない）:

1. **ワークスペースの名前** — `CLAUDE.md` の1行目の見出し。既定はリポジトリ名。
2. **このリポジトリは Private か**（GitHub でリポジトリ名の横に「Private」と出る。手元だけで GitHub に置かないなら「手元だけ」）。
   **答えが「Private」か「手元だけ」のときだけ**、個人情報（住所・勤務先など）を記録してよい既定にする。
   「Public」「分からない」「無回答」のときは安全側に倒し、`CLAUDE.md`「注意事項」を「個人情報は書かない。必要なら伏せ字にする」に書き換える
   （後で Private と分かれば戻せる）。`git remote -v` が空ならリモート無し＝手元だけ、と判定してよい。
3. **コネクタの線引き** — 既定は `CLAUDE.md`「コネクタ」の表（メールは下書きまで・カレンダーは読み取りのみ・タスクは印付きで読み書き）。
   接続する予定が無ければそのままでよい。

答えを受けたら反映する:

- `CLAUDE.md` の見出し（`# claude-workspace`）を名前に置き換える。
- `memory/ACCURACY-LOG.md` の「最終見直し:」の行を**今日の日付**にする（90日タイマーの起点）:
  `python3 -c "import re,pathlib,datetime;p=pathlib.Path('memory/ACCURACY-LOG.md');p.write_text(re.sub(r'^最終見直し: .*','最終見直し: '+datetime.date.today().isoformat(),p.read_text(encoding='utf-8'),count=1,flags=re.M),encoding='utf-8')"`
- `memory/REPOS.md` の1行目の `（このワークスペース）` をリポジトリ名にする。
- 2・3で既定から変えた場合は該当節を書き換える。

## 4. 動かして確かめる（共通）

**このセッションではフックはまだ効いていない**（`.claude/settings.json` はセッション開始時に読まれる）。
だから手で実行して確かめる:

```
bash -n .claude/hooks/session-start.sh .claude/hooks/record-check.sh && python3 -m py_compile .claude/hooks/record-check.py tools/index-health.py && echo "構文OK"
git ls-files -s .claude/hooks tools | grep -v '^100755' | grep -E '\.(sh|py)$' && echo "実行ビットが立っていないファイルがある（2章の update-index をやり直す）" || echo "実行ビットOK"
python3 -c 'import json; json.load(open(".claude/settings.json")); print("settings.json OK")'
printf '{"session_id":"handover-test"}' | CLAUDE_PROJECT_DIR="$(pwd)" .claude/hooks/session-start.sh \
  | python3 -c 'import json,sys; c=json.load(sys.stdin)["hookSpecificOutput"]["additionalContext"]; print(len(c),"字を注入"); print(c[:300])'
ls .claude/state/            # handover-test.base・notes-chars・inject-size ができている
rm -f .claude/state/handover-test.base
python3 tools/index-health.py    # 「INDEX健全性: 問題なし(…)」が出ること
echo '{}' | .claude/hooks/record-check.sh; echo "record-check exit=$?"   # 0 であること(判断材料が無いので黙って通る)
```

期待どおりでなければ、原因を調べて直してから先へ進む（直せなければ報告して止まる）。
よくある原因: 実行権限が無い／CRLF／`python3` が無い。リモートが無くても問題ない（遅れ検知は何もせずに続行する）。

## 5. 最初の記録とコミット（共通）

1. `memory/YYYY-MM-DD-setup.md` を作る（今日の日付）。内容: テンプレートの版、判定した環境、3章で決めたこと、
   有効化していない任意モジュール、利用者にやってもらうこと（6章）。
2. `memory/INDEX.md` の「セッションの記録」の表の先頭（目印 `<!-- INJECT-CUT -->` より上）に1行足す: `| YYYY-MM-DD | このワークスペースを初期化した（テンプレート v1.0.9） | [詳細](YYYY-MM-DD-setup.md) |`
3. `git mv HANDOVER.md tools/HANDOVER.md`（初期化後の置き場。`CLAUDE.md` はこの場所を指している）。
4. コミットする。メッセージは `初期化: claude-workspace-template v1.0.9 を導入`。
   - クラウド版: ハーネスが指定した作業ブランチでコミット → `CLAUDE.md`「運用ルール」の手順で `main` にマージして push。
   - デスクトップ版: 最初のコミットは `main` に直接でよい。以後はブランチを切る（補足を参照）。リモートがあれば push する
     （リモート名や既定ブランチ名が `origin` `main` でなければ読み替える）。
   - **リモートが無い**（`git remote -v` が空）場合は、コミットだけで終わる。push は要らない。6章の報告にバックアップの取り方を含める。
   - **worktree のセッション**では、いまのブランチ（`worktree-<名前>`）にコミットし、`main` へのマージは元のフォルダに対して行う
     （`git checkout main` は失敗する。手順は「デスクトップ版の補足」——**元のフォルダが `main` にいて未コミットの変更が無いことを確かめてから**）。

## 6. 利用者にやってもらうこと（報告に含める）

報告は「できたこと」「利用者がやること（番号付き）」「任意で後から足せること」の3つに分ける。

**利用者がやること（クラウド版）:**

1. claude.ai/code の環境（Environment）の設定を開き、**Setup script 欄に `tools/setup-script.sh` の中身を貼る**
   （PDF や Office ファイルを読むための道具。無くても記憶の仕組みは動く）。
2. **新しいセッションを開いて「私の記憶には何がある？」と聞く。** 索引の内容（初期化の記録1行）が返れば成功。
   返らなければ、その旨をこのワークスペースの次のセッションに伝える（フックが走らない原因を調べる）。
   「許可しますか」と出たら「許可」を押す、と添える。
3. 外部サービスのキーを使うときは、同じ画面の Environment variables 欄に `KEY=value` で登録する（次のセッションから有効）。

**利用者がやること（デスクトップ版）:**

1. 必要な道具を入れる（PDFを読むなら `poppler-utils`、Office ファイルなら `pip install openpyxl python-docx python-pptx`）。
2. 同じフォルダで新しいセッションを開き（Claude Desktop の Code タブ、`claude` コマンド、または VS Code）、「私の記憶には何がある？」と聞く。
   「許可しますか」と出たら「許可」を押す、と添える。
3. **置き場を決める。** GitHub やオンプレミスの Git サーバ（Gitea・GitLab など）に置くなら `git remote add origin <URL>` → `git push -u origin main`。
   **手元だけで使う（どこにも送らない）なら、フォルダごと定期的にバックアップする**——記録がすべてこのフォルダにある
   （例: `git bundle create <保存先>/workspace.bundle --all`。丸ごとの複製でもよい）。

**任意で後から足せること**（頼まれたら7章）: 外部サービス接続（MCP）／コネクタ／棚卸しの自動実行（Routine・クラウド版のみ）／
非公開メモ（暗号化した記録）／他リポジトリの台帳／動作設定のオプション（相談役 advisor・ultracode の無効化など）。

## 7. 任意モジュールの有効化（頼まれたときに読む）

### 7-1. 外部サービス接続（MCP）

1. `cp .mcp.json.example .mcp.json` して、使うサーバーだけ残す。キーは `${環境変数名}` の参照で書く（値は書かない）。
2. 利用者にキーを環境変数へ登録してもらう（クラウド版は環境ダイアログ、デスクトップ版は補足のとおり）。
3. 次のセッションで、そのサーバーのツールが使えることを確かめる（未設定なら `${…}` が未展開のまま接続に失敗し、警告が出る）。
4. `CLAUDE.md`「APIキーと環境変数」に、変数名・サービス名・認証方式を1行足す（値は書かない）。

### 7-2. コネクタ（Gmail・カレンダー・タスク管理など）

1. 利用者が claude.ai の 設定 → コネクタ で接続する（画面操作）。
2. 線引きを `CLAUDE.md`「コネクタ」の表に書く。**最初は読み取り専用から始め、書き込みは1つずつ解禁する**のを勧める。
3. 書き込みを許可するときは「印」（ラベルとフッタ）の形を同じ節に書く。

### 7-3. 棚卸しの自動実行（Routine・クラウド版のみ）

`tools/index-tidy.md` の冒頭に理由があるとおり、**「毎回新しいセッションを立てる」Routine ではリポジトリが渡らない。**
次の順で組む（claude-code-remote MCP のツール）:

1. `create_session` で専用セッションを作る: `source_url` にこのリポジトリのURL、`title` は「INDEX棚卸しワーカー」、
   `prompt` は「このセッションは週次の棚卸し専用です。指示が来るまで待機してください。」
2. `create_trigger` で発火を作る: `persistent_session_id` に1のセッションID、`cron_expression` は `0 22 * * 0`（月曜07:00 JST）、
   `name` は「INDEX棚卸し（週次・閾値超過時のみ）」、`prompt` は
   「週次の棚卸しの時間です。`git fetch origin main` で追随してから `tools/index-tidy.md` を読み、そのとおりに実行してください。
   何もしない場合も `tools/index-tidy.log` に1行残して push してください。」
3. 返ってきた `trig_…` と `session_…` を `tools/index-tidy.md` の冒頭の表に書き、コミットする。
4. 利用者に伝える: 完了通知は付けられない（サーバが拒否する）ので、実行の記録は `tools/index-tidy.log` の行と
   `git log --grep='^自動棚卸し'` で見ること。**ログに行が無い週は「到達できなかった」を意味する。**

### 7-4. 非公開メモ（暗号化した記録）

手順の正は `memory/private/README.md`。要点:

1. **利用者が手元PCで鍵ペアを作る**（`age-keygen`。秘密鍵は利用者しか持たない）。公開鍵 `age1…` だけを受け取る。
2. `memory/private/recipients.txt` に公開鍵を1行で置き、空の索引 `INDEX.md.age` を暗号化して置く（READMEの手順）。
3. 利用者が秘密鍵を登録する: クラウド版は環境変数 `PRIVATE_NOTES_AGE_KEY`、デスクトップ版は `~/.config/age/` の鍵ファイル。
4. 次のセッションで索引の復号を実測して「読み」を確認し、`memory/private/README.md` の「状態」を稼働中に書き換える。
5. `CLAUDE.md`「非公開メモ」の「未設定の間」の行を消す。

### 7-5. 他リポジトリの台帳

コードを別リポジトリで扱い始めたら `memory/REPOS.md` に1行足す。複数リポジトリを1つのセッションに入れると
フックが動かないことを、そのセッションの最初に思い出す（`CLAUDE.md`「他リポジトリの開発」）。

### 7-6. 動作設定のオプション（相談役 advisor など）

**手順と一覧の正は `tools/OPTIONS.md`。** 要点:

1. 書く先は環境で決まる。**デスクトップ版は `.claude/settings.local.json`（Git 管理外・本人だけに効く）、
   クラウド版は `.claude/settings.json`（コミットする。自動実行を含む全セッションに効く）**——クラウド版は毎回リポジトリを取り直すので、
   Git 管理外のファイルは残らない。
2. 書く前に「何が変わるか・前提・費用・書く先・戻し方」を示して同意を取る。
3. 既存の内容を読んでキーを1つ足すだけにし、書いた直後に `python3 -m json.tool` で壊れていないかを確かめる。
4. `memory/` に記録する。戻すときはキーを消す。

### 7-7. 旧版で導入したワークスペースを、この版に合わせる（頼まれたときに読む）

利用者に「新しい版に合わせて」と頼まれたときの手順。**記録（`memory/` `research/` の中身）は1行も消さない・書き換えない。**
変えるのは仕組みのファイルと、索引2枚への目印 `<!-- INJECT-CUT -->` の挿入だけ。

1. 新しい版の zip を取得し、**リポジトリの外**（`/tmp` など）に展開する（2章(c)と同じ取得方法。sha256 を控える）。
2. 仕組みのファイルを展開物で上書きする: `.claude/hooks/` の3本・`tools/index-health.py`・`tools/index-tidy.md`・`tools/OPTIONS.md`・
   `tools/setup-script.sh`・`tools/make-standalone.py`・`tools/private-notes.sh`・`tools/TEMPLATE-LICENSE.txt`、
   それと展開物の `HANDOVER.md` を `tools/HANDOVER.md` へ。**上書きの前に** `tools/index-tidy.md` 冒頭の Routine の表（trigger ID など）を控え、上書き後に書き戻す。
3. **上書きしないもの**: `CLAUDE.md`（利用者の運用ルールが入っている）と `.claude/settings.json`（利用者が足した設定が消える）。
   新しい版と見比べて差分を示し、取り込むかを利用者に聞く（`.claude/settings.json` はフックの登録が違うときだけ直す）。
4. 索引2枚に目印を入れる（行の中身は変えない）:
   - `memory/INDEX.md`: 節の順を「継続中の宿題 → 横断的な学び → セッションの記録」に並べ替え、記録の表の中で、
     直近の日付2つぶんの行の直後に `<!-- INJECT-CUT -->` の1行を入れる。
   - `research/INDEX.md`: `## 進行中` の表の直後（`## 完了・保留` の前）に `<!-- INJECT-CUT -->` の1行を入れる。
   - 旧版の `memory/ARCHIVE.md`・`research/ARCHIVE.md` はそのまま残す（リンクが生きていて、点検も見る）。今後そこへは移さない。
5. `python3 tools/index-health.py` で「窓が無い」の指摘が出ないことを確かめ、4章の手順でフックを手で動かして確かめる。
6. `memory/` に記録を残し（どの版からどの版へ・何を上書きし何を残したか）、コミットする。

---

## クラウド版（claude.ai/code）の補足

- **環境ダイアログ**（claude.ai/code → 環境の設定）に2つの欄がある。**Setup script** は新しいセッションの開始前に root で走る導入コマンド
  （写しは `tools/setup-script.sh`。編集したら両方直す。環境キャッシュがあるとスキップされる）。**Environment variables** は
  `KEY=value` 形式の秘密の置き場（次のセッションから有効）。**どちらも画面操作なので利用者にしかできない。**
- **ネットワーク**は環境のポリシーに従う。外向きの取得は `curl` を第一手にする。
- **Artifact**: `report.html` を公開する手段。公開したらURLをテーマREADMEに書く（`research/INDEX.md` には書かない）。
- **作業ブランチ**はハーネスが指定する。`main` へは PR を使わずローカルでマージして push（`CLAUDE.md`「運用ルール」）。
  マージ済みブランチは消せない（プロキシが403で弾く）ので放置する。
- **添付ファイル**は `/mnt/user-data/uploads/` に着地する。
- **複数リポジトリのセッションではフックが動かない**（1章）。記憶の注入・記録の確認を自分でやる。
- **Routine** は7-3のとおり。

## デスクトップ版（CLI・VS Code拡張）の補足

- **前提**: Claude Code の CLI（`claude`）か VS Code 拡張か Claude Desktop、`git`、Python 3（`python3` か `python`）。`jq` は不要。
  **Windows（Claude Desktop・Git Bash）**: Git for Windows に Python は付かないので別に入れる（`winget install -e --id Python.Python.3.12` か Microsoft Store）。
  無くても記憶の注入は動くが、点検と記録漏れの検知が働かない。macOS で `timeout` が無い場合は遅れ検知が git 側の低速判定で代替される（`brew install coreutils` で本来の形）。
- **リモートは任意**: GitHub でなくてよい。オンプレミスの Gitea や GitLab などの Git サーバでも、リモート無し（手元だけ）でもよい。
  フックの遅れ検知は `main` の追跡先（無ければ最初のリモート）を見るので、リモート名が `origin` でなくても動き、
  リモートが無ければ何もしない。`CLAUDE.md`「運用ルール」の fetch／push の行は環境に合わせて読み替える（無ければ省く）。
- **WSL** なら、リポジトリは ext4 側（`~/` 配下）に置く。`/mnt/c` に置くと極端に遅く、実行ビットも保持されないのでフックが動かない。
- **改行コード**: `.gitattributes` で LF に固定してある。Windows 側のエディタでフックを編集しない。
- **環境変数**: シェルの設定（`~/.bashrc` 等）に `export KEY=value` を書くか、`.claude/settings.local.json`（`.gitignore` 済み）に
  `{"env": {"KEY": "value"}}` を置く（後者は Claude Code の設定機能。本家では未使用）。**リポジトリに追跡されるファイルには書かない。**
- **導入物**: `tools/setup-script.sh` の中身を参考に、必要なものだけ手で入れる（`sudo apt install poppler-utils age` など）。
- **Artifact が無い**: レポートは `python3 tools/make-standalone.py research/<slug>/report.html` で包んでブラウザで開く。
  READMEには `report.html（ローカル閲覧）` と書く（`tools/index-health.py` はこの語を公開済みとみなす）。
- **クラウド版の Routine は無い**（Claude Desktop 自体にはローカルの予約実行があるが、本雛形では未検証）。棚卸しは、フックの警告を見たセッションで「`tools/index-tidy.md` の手順で棚卸しして」と頼む。
- **作業ブランチ**: セッションの最初に `git checkout -b claude/$(date +%Y%m%d)-<短い説明>` を切り、終わりに
  `git checkout main && git merge --no-ff <ブランチ>` で戻す（`git log --first-parent main` がセッション一覧になる）。
- **worktree のセッション**（デスクトップアプリは新しいセッションごとに自動で `.claude/worktrees/<名前>/` に作る。CLI は `claude --worktree <名前>`）:
  ブランチ `worktree-<名前>` が自動で切られているので、上の `checkout -b` は要らない。**worktree の中では `git checkout main` ができない**
  （`main` は元のフォルダが開いている）ので、マージは元のフォルダに対して行う。**元のフォルダが `main` にいて、未コミットの変更が無いことを確かめてから**
  （違っていたら推測で進まず、利用者に報告して止まる）:

      MAIN="$(git worktree list --porcelain | head -1 | cut -d' ' -f2-)"
      [ "$(git -C "$MAIN" branch --show-current)" = main ] && [ -z "$(git -C "$MAIN" status --porcelain)" ] \
        && git -C "$MAIN" merge --no-ff worktree-<名前> || echo "元のフォルダが main でないか、未コミットの変更がある"

  既定では `origin/main` から枝分かれする。リモートの無い運用で worktree の作成に失敗する古い版では、
  `.claude/settings.json` に `"worktree": {"baseRef": "head"}` を足す（2.1.208 以降はリモート無しでも自動でローカル HEAD から作られる）。
  フック2本はフック入力の `cwd` から根を求めるので、worktree 側の索引・状態・コミットで判定する。`.claude/worktrees/` は `.gitignore` 済み。
- **クラウドのセッションを PC に引き継ぐ**: `claude --teleport <セッションID>`（同一アカウント・同じリポジトリ・作業ツリーがクリーン・
  ブランチが push 済みが前提）。逆方向は不可。
- **本家での検証状況**: フック・点検・棚卸し・非公開メモはクラウド版で運用して確認したもの。デスクトップ版は WSL で動く前提で
  設計してある（`jq` 不要・LF固定はそのため）が、Routine の代替（OSのスケジューラから `claude -p`）は未検証。
