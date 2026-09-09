# 非公開メモ（層B）

センシティブなトーク（会話）の記録置き場。**このフォルダに置いてよいのは暗号文（`*.age`）・
このREADME・公開鍵（`recipients.txt`）だけ**（`.gitignore` がそれ以外を無視する）。
層の使い分け（A 通常記録 / B 非公開記録 / C 記録しない）のルールは `CLAUDE.md` の「非公開メモ」が正。

**このREADMEには具体的な話題を一切書かない。話題の言葉を書いてよいのは暗号文の中だけ。**

## 状態

- **未設定**（テンプレート導入時の状態）。有効化の手順は `tools/HANDOVER.md` の 7-4「非公開メモ（暗号化した記録）」（初期化前は `HANDOVER.md`）。
  有効化したら、この節を「公開鍵: 設定済み（YYYY-MM-DD）／復号鍵: 登録済み／索引 `INDEX.md.age`: 配置済み」に書き換える。

## 仕組み（3行）

- **age**（https://age-encryption.org 。公開鍵方式のファイル暗号化ツール）で、ノートを**暗号文だけ**リポジトリに残す。
- **書く（暗号化）のは公開鍵だけでできる**ので、どのセッションでも合図なしにできる。
- **読む（復号）には秘密鍵が要る**。**既定は「クラウドは書き込み専用（公開鍵だけ）、読むのは手元PC」**——
  手元の合言葉付き鍵ファイル（`~/.config/age/private-notes.age`）で `tools/private-notes.sh` を使う。
  クラウドのセッションでも読みたい場合だけ、利用者が承知のうえで環境変数 `PRIVATE_NOTES_AGE_KEY` に秘密鍵を登録する
  （同じ環境を使う人は値を読める。合図の無い復号を止めるのは規則だけになる）。**利用者の合図があるまで復号しない。**

## ファイル構成

- `recipients.txt` — age公開鍵。1行=1鍵。**紙保管の予備鍵を2行目に足せる**（主鍵紛失への保険）
- `INDEX.md.age` — 暗号化された索引。1ノート1行（連番・日付・話題・関連ノート）
- `YYYY-MM-DD-p01.md.age` — ノート本体。**ファイル名は日付＋連番のみ。話題名を入れない**

## ブランチ名を乱数にする（**最初のpushより前に**）

クラウド版のハーネスが自動生成する作業ブランチ名 `claude/<説明>-<ランダム>` は**話題から作られる**ので、
そのまま push するとリモート（GitHub など）に話題名が残る。**層Bと分かった時点で、何かを push する前に改名する**:

    git branch -m "claude/$(python3 -c 'import secrets,string;a=string.ascii_lowercase+string.digits;print("".join(secrets.choice(a) for _ in range(12)))')"
    git push -u origin "$(git rev-parse --abbrev-ref HEAD)"

- ハーネス名は**ローカルにしか無い**（push して初めてリモートにできる）。`git branch -m` で消えるので、改名後は何も残らない
- **リモートに出してしまったら、クラウド版のセッションからは消せない**（`git push origin --delete` は
  エージェントプロキシが HTTP 403 で弾く）。利用者にリモート側（GitHub なら Branches ページ）で消してもらうしかないので、
  **「押す前に改名」が唯一の防御**
- `main` へのマージは通常どおり。**マージコミットは定型「セッション統合: 非公開メモを追加/更新」**

## 書く（どのセッションでも可・秘密鍵不要・合図不要）

1. 平文は scratchpad（リポジトリ外）でだけ書く。**リポジトリ配下に平文を置かない**
2. 暗号化: `age -R memory/private/recipients.txt -a -o memory/private/<日付>-p<連番>.md.age <平文ファイル>`
3. 索引を更新: `INDEX.md.age` を復号 → 1行追記 → 再暗号化
   （鍵が使えないセッションでは索引更新を諦めてよい。索引は全ノートを復号すれば再生成できる）
4. 平文を削除し、**定型メッセージ「非公開メモを追加」でコミット**（話題を書かない）

## 読む（利用者の合図があったときだけ）

合図は決まった文言でなくてよい。例: 「**シークレットの話を開始します**」（開始）・
「例の話の続き」「非公開メモを開いて」（続き）。
**開始の合図**では索引を復号して関連する過去ノートの有無を確認し、以後の会話を層B扱いにする
（終わりに「記録するか（層B）／しないか（層C）」を確認して暗号化保存）。
**続きの合図**では索引で当該ノートを特定してから本文を復号する。
環境変数の値を画面に出さない形:

    age -d -i <(printf '%s\n' "$PRIVATE_NOTES_AGE_KEY") memory/private/<ファイル>.age

- 復号した平文をファイルに置く必要がある場合も scratchpad のみ。セッションの終わりに消す
- 鍵が未登録のセッションでは復号できない（`no identity matched any of the recipients`）。
  その場合は利用者に「新しいセッションで」か「鍵ファイルの添付」を頼む
- **`-d` を忘れると失敗する**（age は既定が暗号化モード。ヒント行に「did you forget to specify -d/--decrypt?」と出る）

## 手元PC（VS Code）で利用者が自分で読む — `tools/private-notes.sh`

**Claude に頼まなくても、利用者が自分で開いて読める**ようにするための道具。
**平文はリポジトリの外（既定 `/dev/shm/notes` ＝ メモリ上）にしか置かない**ので、
再起動すれば消えるし SSD にも残らない。

    ./tools/private-notes.sh open     # 全部復号 → VS Code が開く（読み取り専用）
    ./tools/private-notes.sh close    # 平文を消す（編集していれば暗号化して書き戻す）

| コマンド | すること |
| --- | --- |
| `open` | 復号して VS Code で開く。**読み取り専用**（うっかり書き換えない） |
| `edit` | 同じだが**編集できる**。`close` で変更ぶんだけ暗号化して書き戻す |
| `close` | 変更を暗号化 → 平文を消す（`shred` してから削除）。**読み終えたら必ず打つ** |
| `status` | いま平文が展開されたままかを見る |
| `cat <名前>` | 1件だけ画面に出す。**ファイルを一切作らない**（Claude が使うのもこれでよい） |

- `open --wait` にすると、VS Code の窓を閉じた時点で自動的に `close` する（`code --wait` を使う）。
- `open --no-code` は復号だけして VS Code を起動しない。
- 平文の置き場は `PRIVATE_NOTES_DIR` で変えられるが、**リポジトリの中を指すと拒否する**。

### 端末で1件読むだけなら、スクリプトは要らない

    age -d -i ~/.config/age/private-notes.txt memory/private/<ファイル>.age

**画面に出すだけなので平文がファイルとして残らない**——この形がいちばん手軽。
スクリプトを挟む意味が出るのは「VS Code で開きたい」＝平文をファイルとして置くときから。

### 準備（手元PCで一度だけ）

1. **age を入れる。** Ubuntu(WSL) 24.04 なら標準のパッケージにある: `sudo apt install -y age`。macOS は `brew install age`
   （macOS には `/dev/shm` が無いので、平文の置き場は自動で `$TMPDIR` 配下になる。別の場所にするなら `PRIVATE_NOTES_DIR`）。
2. **鍵ペアを作る**（初回のみ。既にあるなら不要）: `age-keygen -o /dev/shm/k.txt`
   → 画面に出る `# public key: age1…` を `recipients.txt` に1行で置く（公開鍵はコミットしてよい）。
3. **秘密鍵を合言葉（パスフレーズ）で包んで置く。** 生のまま置くより一段安全で、
   `open` のときに合言葉を1回聞かれる（何件復号しても1回だけ）:

       mkdir -p ~/.config/age && umask 077
       age -p -o ~/.config/age/private-notes.age /dev/shm/k.txt
       shred -u /dev/shm/k.txt

   合言葉なしでよければ `~/.config/age/private-notes.txt` に鍵をそのまま置いてもよい（`chmod 600`）。
   **どちらの形かはスクリプトが中身を見て自動で判別する。** 別の場所に置くなら `PRIVATE_NOTES_IDENTITY` にパスを入れる。
   クラウド版のセッションでは環境変数 `PRIVATE_NOTES_AGE_KEY` が使われる（値は `AGE-SECRET-KEY-1…` そのもの）。
4. **鍵の控えはパスワードマネージャと紙に。** この鍵は API キーと違って失効・再発行ができない
   （漏れたら、履歴に残る暗号文は開かれる前提になる）。

### VS Code が平文の写しをディスクに残すのを止めている

VS Code は既定で、**保存のたびにファイル全体の写しを残す**（Local History）。未保存タブの退避（hot exit）も同様。
**これを放っておくと、暗号化した意味が薄れる。** そこで `open`/`edit` は作業場に `.vscode/settings.json` を
自動生成して、`workbench.localHistory.enabled: false` / `files.hotExit: "off"` を効かせている
（`open` ではさらに `files.readonlyInclude` で読み取り専用にする）。

**逆に言えば、この道具を通さずに `age -d` した平文を普通のフォルダで開くと写しが残る。** 必ずこのスクリプト経由で開くこと。
