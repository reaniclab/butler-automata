#!/usr/bin/env python3
"""両INDEXの健全性を機械的に点検する。

CLAUDE.md に散らばっていた点検用ワンライナー(字数・概要欄の上限・リンク切れ・
ArtifactのURL未記載)を1本にまとめたもの。SessionStartフックから毎回呼ばれ、
**問題があるときだけ**出力する(--quiet)。手で叩くときは引数なしで全項目を表示する。

    python3 tools/index-health.py            # 全項目を表示
    python3 tools/index-health.py --quiet    # 問題があるときだけ出力(フック用)

**この点検が見るのは「測れるもの」だけ。** 正確性の毀損のうち機械で見えない種類
(振り分けの失敗・要約だけで断言・古くなった記述)は memory/ACCURACY-LOG.md に
人手で記録する。両者を突き合わせて運用自体を見直す手順は CLAUDE.md にある。

出力の順番は **切り詰め → 正確性 → 予算 → 見直し期限**。字数は正確性のための手段であって
目的ではないので、字数超過より正確性の毀損を先に出す。ただし切り詰めだけは最上位に置く
——注入そのものが失われると、他のどの指摘も読まれないため。
"""

import datetime
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent

# --- 上限。見直しで変えてよい。変えたら CLAUDE.md の記述も同じコミットで直すこと ---
TOTAL_LIMIT = 15000        # 注入される2ファイルの合計
CAP_WIP = 200              # research/INDEX.md 進行中の概要
CAP_DONE = 80              # research/INDEX.md 完了・保留の概要
CAP_LEARNINGS = 300        # 「横断的な学び」スタブ。本文は CLAUDE.md / LESSONS.md に置く——ここが育っていたら退行
REVIEW_INTERVAL_DAYS = 90  # 運用自体の見直しの間隔
OPEN_INCIDENTS_TRIGGER = 3 # 未処理の正確性事故がこの件数に達したら見直す
MISSING_URL_NAMES = 5      # ArtifactのURL未記載を名前で並べる上限(超えたら件数だけ出す)

# --- ハーネスがフック出力を切り詰める線。TOTAL_LIMIT と違い、これは**こちらで決めた値ではない** ---
# 本家の環境で実測: 17,352字の出力が "Output too large (16.9KB)" として
# 先頭2KBのプレビューだけに差し替えられた(16.9KB = 17352/1024 なので単位は字)。
# session-start.sh は INJECT_LIMIT(15,800字)で自分から切るので全滅はしないが、
# **切られた分の research/INDEX.md 末尾は見えなくなる**ので、手前で知らせる。
INJECT_HARD_LIMIT = 16384  # ハーネス側の推定上限
INJECT_LIMIT = 15800       # session-start.sh が自分から切る線。**実際に先に効くのはこちら**
NOTES_ALLOWANCE = 900      # 実測値が読めないときの、警告文の保守的な見込み
TIDY_MARGIN = 2000         # 棚卸しで落とす先を「切り詰め点 − これ」にする

# オーバヘッド(警告文＋区切り)の実測値の置き場。session-start.sh が毎セッション書く。
# **固定値で見込めない**: 警告は4種類あり出方で0〜1,400字ほど動く。とくに health の
# 指摘は予算超過で出るので、**超過するほど切り詰め点が下がる**(本家で実測)。
NOTES_CHARS_STATE = ".claude/state/notes-chars"

INJECTED = ["memory/INDEX.md", "research/INDEX.md"]
LINK_SOURCES = ["memory/INDEX.md", "memory/ARCHIVE.md",
                "research/INDEX.md", "research/ARCHIVE.md", "CLAUDE.md"]
ACCURACY_LOG = "memory/ACCURACY-LOG.md"
# レポートを「公開済み」とみなす印。クラウド版は Artifact のURL、デスクトップ版は「ローカル閲覧」の語。
PUBLISHED_MARKERS = ("claude.ai/code/artifact", "ローカル閲覧")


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
        size = len("## 横断的な学び") + len(mem.split("## 横断的な学び")[-1])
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

    # 表の行のうち状態が「未処理」のもの
    open_n = sum(1 for line in log.split("\n")
                 if line.startswith("|") and "未処理" in line)
    if open_n >= OPEN_INCIDENTS_TRIGGER:
        out.append("未処理の正確性事故が %d件(発火は%d件)" % (open_n, OPEN_INCIDENTS_TRIGGER))

    return out


def main():
    quiet = "--quiet" in sys.argv
    accuracy = check_accuracy()
    budget, total = check_budget()
    truncation = check_truncation(total)
    due = check_review_due()

    if quiet and not (accuracy or budget or due or truncation):
        return 0

    lines = []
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
        # **切り詰め点も併記する。** 予算(15,000)は超えてよいと決まっているので、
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
