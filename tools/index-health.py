#!/usr/bin/env python3
"""両INDEXの健全性を機械的に点検する。

CLAUDE.md に散らばっていた点検用ワンライナー(字数・概要欄の上限・リンク切れ・
ArtifactのURL未記載)を1本にまとめたもの。SessionStartフックから毎回呼ばれ、
**問題があるときだけ**出力する(--quiet)。手で叩くときは引数なしで全項目を表示する。

    python3 tools/index-health.py            # 全項目を表示
    python3 tools/index-health.py --quiet    # 問題があるときだけ出力(フック用)

**この点検が見るのは「測れるもの」だけ。** 正確性の毀損のうち機械で見えない種類
(振り分けの失敗・要約だけで断言・腐った記述・確認の不成立)は memory/ACCURACY-LOG.md に
人手で記録する。両者を突き合わせて運用自体を見直す手順は CLAUDE.md にある。

出力の順番は **注入の防護(窓) → 切り詰め → 正確性 → 予算 → 見直し期限**。字数は正確性のための
手段であって目的ではないので、字数超過より正確性の毀損を先に出す。ただし注入そのものに関わる2つは
最上位に置く——注入が失われると、他のどの指摘も読まれないため。
"""

import datetime
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent

# --- 上限。見直しで変えてよい。変えたら CLAUDE.md の記述も同じコミットで直すこと ---
TOTAL_LIMIT = 8500         # 注入される2ファイルの合計(切り詰め点 約8,700〜9,600字の手前に置く)
CAP_WIP = 200              # research/INDEX.md 進行中の概要
CAP_DONE = 80              # research/INDEX.md 完了・保留の概要
CAP_LEARNINGS = 300        # 「横断的な学び」スタブ。本文は CLAUDE.md / LESSONS.md に置く——ここが育っていたら退行
REVIEW_INTERVAL_DAYS = 90  # 運用自体の見直しの間隔
OPEN_INCIDENTS_TRIGGER = 3 # 未処理の正確性事故がこの件数に達したら見直す
MISSING_URL_NAMES = 5      # ArtifactのURL未記載を名前で並べる上限(超えたら件数だけ出す)
CAP_LIST_NUMBERS = 3       # 「継続中の宿題」1項目に並べてよいテーマ番号の数。超えると陳腐化する一覧とみなす

# --- ハーネスがフック出力を切り詰める線。TOTAL_LIMIT と違い、これは**こちらで決めた値ではない** ---
# **本家で実測しなおした結果、以前の値(16,384/15,800)はどちらも誤りだった。**
# 本家に残っていたセッション開始時の注入12件を全部測ったところ、**12件すべてが
# ファイルへ退避されており**(会話に載るのは先頭2,000字だけ)、退避された最小は14,496字。
# 単位は字(報告値 "14.9KB" は 15,233/1024 に一致)。Claude Code 本体はフックの追加コンテキストを
# **10,000字で打ち切る**——ハーネス自身の「安全圏」がこの1万字である。
INJECT_HARD_LIMIT = 10000  # Claude Code 本体の上限。ここを超えて書いても届かない
INJECT_LIMIT = 9600        # session-start.sh が自分から切る線。**実際に先に効くのはこちら**
NOTES_ALLOWANCE = 900      # 実測値が読めないときの、警告文の保守的な見込み
TIDY_MARGIN = 500          # 棚卸しで落とす先を「切り詰め点 − これ」にする(上限を下げたので縮小)

# オーバヘッド(警告文＋区切り)の実測値の置き場。session-start.sh が毎セッション書く。
# **固定値で見込めない**: 警告は4種類あり出方で0〜1,400字ほど動く。とくに health の
# 指摘は予算超過で出るので、**超過するほど切り詰め点が下がる**(本家で実測)。
NOTES_CHARS_STATE = ".claude/state/notes-chars"
# 前回のフック出力の実寸。session-start.sh が毎セッション書く(効いているかの唯一の証拠)。
INJECT_SIZE_STATE = ".claude/state/inject-size"

INJECTED = ["memory/INDEX.md", "research/INDEX.md"]
# ARCHIVE.md は v1.0.8 以前の退避先。v1.0.9 からは同梱しない(窓化で不要になった)が、
# 旧版から更新したワークスペースには残るので、あればリンクを点検する(無ければ飛ばす)。
LINK_SOURCES = ["memory/INDEX.md", "memory/ARCHIVE.md",
                "research/INDEX.md", "research/ARCHIVE.md", "CLAUDE.md"]
ACCURACY_LOG = "memory/ACCURACY-LOG.md"
# レポートを「公開済み」とみなす印。クラウド版は Artifact のURL、デスクトップ版は「ローカル閲覧」の語。
# Artifact のURLは2種類ある。現行は `claude.ai/artifact/<id>`、以前は `claude.ai/code/artifact/<uuid>`
# （本家で実測）。片方しか見ないと、新しい形のURLを書いても「URL未記載」と誤って指摘する。
PUBLISHED_MARKERS = ("claude.ai/artifact/", "claude.ai/code/artifact/", "ローカル閲覧")


def read(rel):
    p = ROOT / rel
    return p.read_text(encoding="utf-8") if p.is_file() else None


# 「注入の窓化」: INJECTED のファイルに INJECT-CUT マーカー行があると、
# session-start.sh はそこから下を注入しない。字数の判定はフックが実際に注入する
# ぶん(=ビュー)で行う。**切り方はフック側と同一に保つこと**(session-start.sh の (3) 参照)。
# マーカーが無ければファイル全文＝従来どおり。
INJECT_CUT_MARK = "<!-- INJECT-CUT"


def injected_view(text):
    if text is None:
        return None
    lines = text.splitlines(keepends=True)
    for i, line in enumerate(lines):
        if line.lstrip().startswith(INJECT_CUT_MARK):
            return "".join(lines[:i])
    return text


def summaries(section, cap):
    """表の概要欄(3列目)のうち上限を超えたものを返す。"""
    over = []
    for line in section.split("\n"):
        if not line.startswith("|"):
            continue
        cells = [c.strip() for c in line.strip().strip("|").split("|")]
        # ヘッダ行と区切り行を除く
        if len(cells) < 3 or cells[0] in ("#", "") or set(cells[0]) <= set("-: "):
            continue
        if len(cells[2]) > cap:
            over.append((cells[0], len(cells[2])))
    return over


def homework_items():
    """「継続中の宿題」を項目ごとに分けて返す（原文のまま）。

    **ここが唯一の数え直し口。** 宿題の件数や内訳を固定で書き残すと必ず腐るので
    (CLAUDE.md「作業の鉄則」の「機械で数え直せるものを固定で書かない」)、必要なときに数える。
    """
    memory = read("memory/INDEX.md")
    if not memory:
        return []
    section = memory.split("## 継続中の宿題", 1)
    if len(section) != 2:
        return []
    body = section[1].split("\n## ", 1)[0]
    items, cur = [], []
    for line in body.split("\n"):
        if line.startswith("- "):
            if cur:
                items.append("\n".join(cur))
            cur = [line]
        elif cur and line.strip():
            cur.append(line)
        elif cur:
            items.append("\n".join(cur))
            cur = []
    if cur:
        items.append("\n".join(cur))
    return items


def check_accuracy():
    """機械で見える正確性の毀損。リンク切れとArtifactのURL未記載。"""
    out = []

    broken = []
    for rel in LINK_SOURCES:
        text = read(rel)
        if text is None:
            continue
        base = (ROOT / rel).parent
        for link in re.findall(r"\]\((?!https?:|#|mailto:)([^)\s]+)\)", text):
            target = (base / link.split("#")[0]).resolve()
            if not target.exists():
                broken.append(f"{rel} → {link}")
    if broken:
        out.append("リンク切れ %d件: %s" % (len(broken), " / ".join(broken)))

    # レポートを公開したテーマは README が唯一の到達手段。書き忘れるとどこからも辿れない。
    # **判定はファイルの実在で行う**(READMEの本文に "report.html" と書いてあるかではない)。
    # 書き換えで言及が消えると、公開済みのテーマが黙って点検から外れるため。
    missing = []
    for html in sorted((ROOT / "research").glob("*/*.html")):
        readme = html.parent / "README.md"
        if not readme.is_file():
            continue
        name = html.parent.name
        if name in missing:
            continue
        text = readme.read_text(encoding="utf-8")
        if not any(m in text for m in PUBLISHED_MARKERS):
            missing.append(name)
    if missing:
        # **件数が多いときに名前を並べない**のは、この指摘文がそのまま注入され、
        # 切り詰め点を押し下げるため(本家では一度に59件が同時に立ったことがある)。
        if len(missing) > MISSING_URL_NAMES:
            out.append("レポートの公開URL未記載 %d件(各テーマのREADMEに公開URLを書くこと)"
                       % len(missing))
        else:
            out.append("レポートの公開URL未記載 %d件: %s" % (len(missing), " / ".join(missing)))

    # 「継続中の宿題」に**機械で数え直せる一覧**(テーマ番号の羅列)が固定で書かれていないか。
    # テーマの状態は日々動くのに、宿題側の一覧は書いた時点で固定されるので必ず腐る
    # (本家で、宿題の「更新なし7件」が存在しないテーマ2件を含み、生きている3件を落としていた)。
    for it in homework_items():
        nums = sorted(set(re.findall(r"#(\d+)", it)))
        if len(nums) >= CAP_LIST_NUMBERS:
            head = re.sub(r"\s+", " ", it)[2:42]
            out.append("宿題に固定のテーマ番号が%d件並んでいる(「%s…」)。"
                       "**状態は動くので一覧は腐る**——判断してほしいことだけ書き、"
                       "該当は答える前に数え直す(CLAUDE.md「作業の鉄則」)"
                       % (len(nums), head))

    return out


def check_budget():
    out, sizes = [], {}
    total = 0
    for rel in INJECTED:
        text = read(rel)
        if text is None:
            continue
        text = injected_view(text)  # 窓化されていれば注入されるぶんだけ数える
        sizes[rel] = len(text)
        total += len(text)
    if total > TOTAL_LIMIT:
        out.append("合計 %d字 が閾値 %d字 を超過(%s)"
                   % (total, TOTAL_LIMIT,
                      " + ".join(f"{k.split('/')[0]} {v}" for k, v in sizes.items())))

    idx = read("research/INDEX.md")
    if idx and "## 完了・保留" in idx:
        wip = idx.split("## 進行中")[-1].split("## 完了・保留")[0]
        done = idx.split("## 完了・保留")[-1]
        for label, sec, cap in (("進行中", wip, CAP_WIP), ("完了", done, CAP_DONE)):
            over = summaries(sec, cap)
            if over:
                out.append("%s の概要が%d字超過: %s"
                           % (label, cap, ", ".join(f"#{n}={c}字" for n, c in over)))

    mem = read("memory/INDEX.md")
    if mem and "## 横断的な学び" in mem:
        # 次の見出し(\n## )までに限る。ファイル末尾まで数えると、学びの後ろに置いた
        # セッション記録まで巻き込んで誤検知する(本家で節を並べ替えたときに起きた)。
        tail = mem.split("## 横断的な学び")[-1]
        nxt = tail.find("\n## ")
        if nxt >= 0:
            tail = tail[:nxt]
        size = len("## 横断的な学び") + len(tail)
        if size > CAP_LEARNINGS:
            out.append("「横断的な学び」スタブが %d字 で上限 %d字 を超過(本文はCLAUDE.md/LESSONS.mdへ。ここに書かない)" % (size, CAP_LEARNINGS))

    return out, total


def measured_overhead():
    """前回のセッション開始時に実測した「警告文＋区切り」の字数。

    読めなければ保守的な見込み(NOTES_ALLOWANCE)を返す。**保守的＝大きめ**にするのは、
    見込みが小さいと切り詰め点を高く見積もって手遅れになるため。
    戻り値は (字数, 実測かどうか)。
    """
    raw = read(NOTES_CHARS_STATE)
    if raw is not None:
        try:
            n = int(raw.strip())
            if 0 <= n <= 8000:
                return n, True
        except ValueError:
            pass
    return NOTES_ALLOWANCE, False


def cut_point():
    """2ファイル合計が何字を超えると末尾が落ちるか。

    `INJECT_LIMIT` が見るのは**警告文を含むフック出力の全体**なので、
    2ファイルぶんに換算するにはオーバヘッドを引く。
    """
    overhead, measured = measured_overhead()
    return INJECT_LIMIT - overhead, overhead, measured


def check_truncation(total):
    """注入が切り詰められる危険域か。予算超過より重い(注入自体が失われる)。"""
    cut, overhead, measured = cut_point()
    if total <= cut:
        return []
    src = "実測" if measured else "見込み"
    return ["注入 %d字 が切り詰め点 %d字 を超えている(＝%d − 警告文%d[%s])。"
            "**session-start.sh が末尾を落とすので research/INDEX.md の後ろ側が見えなくなる。**"
            "棚卸しで **%d字以下**まで落とすこと。"
            % (total, cut, INJECT_LIMIT, overhead, src, max(0, cut - TIDY_MARGIN))]


def check_window():
    """窓化(INJECT-CUT)が効いているか、前回の注入が上限に届いていないか。

    **なぜこの2つを見るか**: 本家では注入が12回連続でハーネスに退避されていたのに、
    誰も気づかなかった。原因は「効いていないことを測る仕組みが無かった」こと。
    ①マーカーが消えれば、注入はテーマ数・記録数に比例して伸びる状態へ黙って戻る。
    ②実際の出力字数は、切り詰めたあとでなければ分からない(警告文の量で動く)ので、
    session-start.sh が毎回 .claude/state/inject-size に実寸を残す。ここではそれを読む。
    """
    out = []
    for rel in INJECTED:
        text = read(rel)
        # 行頭のマーカーだけを数える(フック・injected_view と同じ判定)。索引の説明文に
        # `<!-- INJECT-CUT -->` と書いてあるだけでは窓にならないので、部分一致で見てはいけない。
        if text is not None and not any(l.lstrip().startswith(INJECT_CUT_MARK) for l in text.splitlines()):
            out.append("%s に窓(%s)が無い。**注入がテーマ数・記録数に比例して伸びる状態になっている。**"
                       "置き場所は CLAUDE.md「棚卸し」(旧版から更新したなら tools/HANDOVER.md 7-7)"
                       % (rel, INJECT_CUT_MARK))

    raw = read(INJECT_SIZE_STATE)
    if raw and raw.strip().isdigit():
        n = int(raw.strip())
        if n >= INJECT_HARD_LIMIT:
            out.append("**前回のフック出力が %d字 で、ハーネスの上限 %d字に達している。**"
                       "会話に載るのは先頭2,000字だけになっている可能性が高い。"
                       % (n, INJECT_HARD_LIMIT))
    return out


def check_review_due():
    """運用自体の見直しが必要か。期限切れか、未処理の事故が溜まったか。"""
    log = read(ACCURACY_LOG)
    if log is None:
        return ["%s が無い。運用見直しの記録先なので作ること" % ACCURACY_LOG]

    out = []
    m = re.search(r"最終見直し:\s*(\d{4})-(\d{2})-(\d{2})", log)
    if not m:
        out.append("%s に「最終見直し: YYYY-MM-DD」の行が無く、期限を判定できない" % ACCURACY_LOG)
    else:
        last = datetime.date(*(int(g) for g in m.groups()))
        days = (datetime.date.today() - last).days
        if days >= REVIEW_INTERVAL_DAYS:
            out.append("前回の運用見直しから %d日 経過(間隔 %d日)。最終 %s"
                       % (days, REVIEW_INTERVAL_DAYS, last.isoformat()))

    # 表の行のうち「状態」欄(最終列)が「未処理」のもの。
    # ⚠️ 行に「未処理」が含まれるかで数えてはいけない——「見直しの実施記録」の本文が
    # 「未処理の事故3件を処理した」のように書くため、過去の実施記録まで数えて
    # 見直しが誤って発火する(本家で実際に発火した)。
    def _is_open(line):
        if not line.startswith("|"):
            return False
        cells = [c.strip() for c in line.strip().strip("|").split("|")]
        return len(cells) >= 2 and cells[-1] == "未処理"

    open_n = sum(1 for line in log.split("\n") if _is_open(line))
    if open_n >= OPEN_INCIDENTS_TRIGGER:
        out.append("未処理の正確性事故が %d件(発火は%d件)" % (open_n, OPEN_INCIDENTS_TRIGGER))

    return out


def main():
    quiet = "--quiet" in sys.argv
    accuracy = check_accuracy()
    budget, total = check_budget()
    truncation = check_truncation(total)
    window = check_window()
    due = check_review_due()

    if quiet and not (accuracy or budget or due or truncation or window):
        return 0

    lines = []
    if window:
        # 切り詰めより上に出す。窓が外れていると、他のどの指摘より早く注入が壊れる。
        lines.append("**⚠️ 注入の防護**(最優先。ここが壊れると他の指摘は読まれない)")
        lines += [f"- {x}" for x in window]
    if truncation:
        lines.append("**⚠️ 注入の切り詰め**(最優先。他の指摘より先に直す)")
        lines += [f"- {x}" for x in truncation]
    if accuracy:
        lines.append("**正確性**(字数より優先して直す)")
        lines += [f"- {x}" for x in accuracy]
    if budget:
        lines.append("**予算**")
        lines += [f"- {x}" for x in budget]
    if due:
        lines.append("**棚卸し運用の見直し時期**(手順は CLAUDE.md「棚卸しの運用自体を見直す」)")
        lines += [f"- {x}" for x in due]

    cut, overhead, measured = cut_point()
    src = "実測" if measured else "見込み"

    if not lines:
        # **切り詰め点も併記する。** 予算(8,500)は超えてよいと決まっているので、
        # 実際に効くのはこちらの線。数字が見えないと動的にした意味が無い。
        print("INDEX健全性: 問題なし(注入 %d字 / 予算 %d / 切り詰め %d[警告文%d %s] 残り%d字)"
              % (total, TOTAL_LIMIT, cut, overhead, src, cut - total))
        return 0

    if quiet:
        print("> **INDEXの点検で指摘があります。**")
        print("> " + "\n> ".join(lines))
    else:
        print("【INDEX健全性】注入 %d字 / 予算 %d / 切り詰め %d[警告文%d %s] 残り%d字"
              % (total, TOTAL_LIMIT, cut, overhead, src, cut - total))
        print("\n".join(lines))
    return 0


if __name__ == "__main__":
    sys.exit(main())
