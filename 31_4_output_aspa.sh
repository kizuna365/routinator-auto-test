#!/usr/bin/env bash
# 31_4_output_aspa.sh
#
# 3. VRP出力形式 → 3.1 出力形式 → ASPA の出力 (json・jsonext・slurm2)
#   ASPA の中身を出す 3 つの形式に、ASPA が正しく出るかを検証する。
#   rsync のキャッシュ (実データ) に、ローカル例外ファイル (--exceptions) で値の分かっている目印の ASPA を足し、
#   次を見る。
#     1. 目印が 3 形式ともその値で出る
#     2. 3 形式で中身 (customer ごとの provider の組) が一致する。3 形式は別々の vrps で出すので、
#        実行の合間に期限が来た customer は比べない (期限は最初の実行の jsonext から読む)
#     3. 実データの ASPA (.asa ファイル由来) が 1 件以上出ている
#     4. --disable-aspa を付けると、ASPA が 1 件も出なくなる
#     5. 例外ファイルの aspaFilters に実データの customer を書くと、その ASPA が 3 形式から消える
#     6. 実データと同じ customer に aspaAssertions で足すと、provider が元の組と足した分を合わせたものになる
#
#   0.15 系は例外ファイルで ASPA を扱えない (SLURM の版 2 の読み込みは 0.16 から) ため、
#   --enable-aspa を付けて、3 形式で中身が一致することと、ASPA が 1 件以上出ていることだけを見る。
#
#   python は出力の JSON を読んで 1 行 1 件のテキストに変えるだけにし、比べる・数える・判定は shell で行う。
#

set -euo pipefail

# sort・diff の並びを、手元と CI でそろえる。sort の並び方はロケールで変わる
# (手元の ja_JP.UTF-8 は大文字・小文字や記号をほぼ無視して並べ、CI の C はバイトの順に並べる)。
# 並べ方が食い違ったまま diff や comm で比べると、誤った差が出るので、どこでもバイトの順 (C) にする
export LC_ALL=C

# ===== 環境変数 =====
: "${ROUTINATOR_BIN:=routinator}"
: "${EXISTING_CACHE_DIR:=./routinator-rsync-cache}"

# ===== 表示用ヘルパ =====
pass() { printf '\e[32m[PASS]\e[0m %s\n' "$*"; }
fail() { printf '\e[31m[FAIL]\e[0m %s\n' "$*"; exit 1; }
info() { printf '\e[36m[INFO]\e[0m %s\n' "$*"; }

# ===== クリーンアップ =====
WORK_DIR=$(mktemp -d)
TO_LINES="${WORK_DIR}/aspa_lines.py"
trap 'rm -rf "${WORK_DIR}"' EXIT INT TERM

info "テスト開始（3.1 VRP出力形式：ASPA の出力）"
info "検証内容: json・jsonext・slurm2 の出力に ASPA が正しく出るか（値、3 形式の一致、例外ファイルで外す・足す操作、--disable-aspa）"

command -v "${ROUTINATOR_BIN}" >/dev/null 2>&1 || fail "Routinator の実行ファイルが見つかりません（ROUTINATOR_BIN='${ROUTINATOR_BIN}'）"
command -v python3 >/dev/null 2>&1 || fail "python3 コマンドが見つかりません"
[ -d "${EXISTING_CACHE_DIR}" ] || fail "キャッシュディレクトリが見つかりません: ${EXISTING_CACHE_DIR}"

# 例外ファイルで足す目印 (42_1 と同じ値)
MARK_CUSTOMER=64496
MARK_PROVIDERS="64497,64498"
# 実データの customer に足す provider の候補。文書用の AS 番号 (64496〜64511) のうち、目印と重ならないもの
EXTRA_CANDIDATES="64499 64500 64501 64502 64503 64504 64505 64506 64507 64508 64509 64510 64511"
# 外す・足す ASPA は、期限が今から 1 時間以上先のものから選ぶ (テストの途中で消えないように)
PICK_MARGIN="1 hour"

# ===== 出力の JSON を 1 行 1 件のテキストに変える (python3) =====
# 下の python は、実行時に一時ディレクトリ (mktemp -d。終わったら消す) へ aspa_lines.py として書き出し、
# このスクリプトの shell から呼ぶ。
# 使い方と、出すテキストの形:
#   python3 aspa_lines.py aspas <形式> <ファイル>
#       ASPA を 1 行 1 件で出す。形: 「customer provider,provider,...」(provider は小さい順)
#         例: 64496 64497,64498
#   python3 aspa_lines.py detail <jsonext のファイル>
#       jsonext の ASPA を、元のファイルと期限も付けて 1 行 1 件で出す。形: 「customer provider,... 元のファイル 期限」
#         元のファイル: asa (.asa ファイルだけ、つまり実データ) / exception (例外ファイルだけ) / mixed (両方)
#         期限: いちばん早い期限を 2026-11-26T15:00:00Z の形で。例外ファイルだけの ASPA は期限が無いので「-」
#         例: 43 293 asa 2026-11-26T15:00:00Z
#   python3 aspa_lines.py roa-count <json のファイル>
#       ROA の件数を 1 行で出す
# JSON として読めないときは、理由を出して終了コード 1 で終わる
cat > "${TO_LINES}" <<'PY'
import json
import sys
from datetime import datetime, timezone


def load(path):
    try:
        with open(path) as f:
            return json.load(f)
    except Exception as e:
        print(f"{path} を JSON として読めません（{type(e).__name__}: {e}）")
        sys.exit(1)


def asn_number(value):
    """"AS64496" (json・jsonext) と 64496 (slurm2) の両方を、数の 64496 にそろえる"""
    text = str(value)
    if text.startswith("AS"):
        text = text[2:]
    return int(text)


def join_providers(providers):
    """provider の数のリストを、小さい順のカンマ区切りにする。例: [64498, 64497] → "64497,64498" """
    numbers = sorted(providers)
    texts = []
    for n in numbers:
        texts.append(str(n))
    return ",".join(texts)


def parse_time(text):
    """jsonext の時刻 ("2026-11-26T15:00:00Z") を datetime にする。
       python 3.10 (Ubuntu 22.04) の fromisoformat は末尾の Z を読めないので、+00:00 に置き換える"""
    return datetime.fromisoformat(text.replace("Z", "+00:00"))


def read_aspas(fmt, data):
    """出力の JSON から ASPA を取り出し、(customer, provider のリスト, jsonext の元のファイルの一覧) のリストにする。
       slurm2 の形:
         {"slurmVersion": 2, "validationOutputFilters": {...},
          "locallyAddedAssertions": {"prefixAssertions": [...], "bgpsecAssertions": [...],
             "aspaAssertions": [{"customerAsn": 64496, "providerAsns": [64497, 64498], "comment": "N/A"}, ...]}}
         --disable-aspa のときは aspaAssertions が空のリストになる
       json・jsonext の形:
         {"metadata": {...}, "roas": [...], "routerKeys": [...],
          "aspas": [{"customer": "AS64496", "providers": ["AS64497", "AS64498"], ...}, ...]}
         jsonext では ASPA 1 件ごとに元のファイルの一覧 "source" が付く (source_kind・earliest_expiry を参照)
         --disable-aspa のときは "aspas" のキーごと無くなる"""
    result = []
    if fmt == "slurm2":
        for item in data["locallyAddedAssertions"]["aspaAssertions"]:
            result.append((item["customerAsn"], item["providerAsns"], None))
        return result
    if "aspas" not in data:
        return result
    for item in data["aspas"]:
        providers = []
        for p in item["providers"]:
            providers.append(asn_number(p))
        sources = None
        if fmt == "jsonext":
            sources = item["source"]
        result.append((asn_number(item["customer"]), providers, sources))
    return result


def source_kind(sources):
    """jsonext の元のファイルの一覧を asa / exception / mixed のどれかにまとめる。
       一覧の 1 件は、.asa ファイルなら {"type": "aspa", "uri": "rsync://.../xxx.asa", ...}、
       例外ファイルなら {"type": "exception", "path": "..."} の形"""
    from_asa = 0
    for s in sources:
        if s["type"] == "aspa" and "uri" in s and s["uri"].endswith(".asa"):
            from_asa += 1
    if from_asa == len(sources):
        return "asa"
    if from_asa == 0:
        return "exception"
    return "mixed"


def earliest_expiry(sources):
    """jsonext の元のファイルの一覧から、いちばん早い期限を 2026-11-26T15:00:00Z の形で返す。無ければ「-」。
       .asa ファイルの 1 件には、次の 3 つの期限が付いている。どれかを過ぎると、その後の検証ではその ASPA が出なくなる
         "validity":      {"notBefore": "...", "notAfter": "..."}   … ASPA の証明書の期限
         "chainValidity": {"notBefore": "...", "notAfter": "..."}   … 上位の CA 証明書と manifest の証明書を含めた期限
         "stale":         "..."                                     … manifest・CRL の次の更新の予定"""
    times = []
    for s in sources:
        if s["type"] != "aspa":
            continue
        if "validity" in s:
            times.append(parse_time(s["validity"]["notAfter"]))
        if "chainValidity" in s:
            times.append(parse_time(s["chainValidity"]["notAfter"]))
        if "stale" in s:
            times.append(parse_time(s["stale"]))
    if len(times) == 0:
        return "-"
    earliest = min(times).astimezone(timezone.utc)
    return earliest.strftime("%Y-%m-%dT%H:%M:%SZ")


# 1 つ目の引数で、するコマンドを選ぶ (aspas・detail・roa-count。使い方はこのヒアドキュメントの直前のコメント)
command = sys.argv[1]
if command == "aspas":
    fmt = sys.argv[2]
    data = load(sys.argv[3])
    for customer, providers, _ in read_aspas(fmt, data):
        print(f"{customer} {join_providers(providers)}")
elif command == "detail":
    data = load(sys.argv[2])
    for customer, providers, sources in read_aspas("jsonext", data):
        print(f"{customer} {join_providers(providers)} {source_kind(sources)} {earliest_expiry(sources)}")
elif command == "roa-count":
    data = load(sys.argv[2])
    print(len(data["roas"]))
else:
    print(f"知らないコマンドです: {command}")
    sys.exit(1)
PY

# 出力のファイルを 1 行 1 件のテキストに変え、並べ替えて書く。$1: 形式、$2: 出力のファイル、$3: 書き出すファイル
to_lines() {
    if ! python3 "${TO_LINES}" aspas "$1" "$2" > "$3.unsorted" 2> "$3.err"; then
        sed 's/^/   /' "$3.unsorted" "$3.err"
        fail "$1: 出力を JSON として読めません"
    fi
    sort "$3.unsorted" > "$3"
}

# jsonext を、元のファイルと期限を付けた 1 行 1 件のテキストに変える。$1: jsonext のファイル、$2: 書き出すファイル
to_detail() {
    if ! python3 "${TO_LINES}" detail "$1" > "$2" 2> "$2.err"; then
        sed 's/^/   /' "$2" "$2.err"
        fail "jsonext: 出力を JSON として読めません"
    fi
}

# 同じ customer が 2 行以上ないか (同じ customer の ASPA は provider が 1 つにまとめられるはず)。$1: 形式、$2: テキスト
check_no_duplicate() {
    local dup
    dup=$(cut -d' ' -f1 "$2" | sort | uniq -d)
    if [ -n "${dup}" ]; then
        printf '%s\n' "${dup}" | sed -n '1,5p' | sed 's/^/   AS/'
        fail "$1: 同じ customer の ASPA が 2 件以上あります（provider はまとめられるはず）"
    fi
}

# 3 形式で出力する。$1: 出力ファイルの接頭辞、$2 以降: vrps より前に付けるオプション
run_vrps() {
    local prefix="$1" fmt rc
    shift
    # jsonext を最初に出す。0.15 系では、ここで最初に出した jsonext の期限を使って、
    # 実行の合間に期限が来た ASPA を見分けるため (0.16 系は 1) の pick.jsonext の期限を使う)
    for fmt in jsonext json slurm2; do
        set +e
        "${ROUTINATOR_BIN}" "$@" \
            --repository-dir "${EXISTING_CACHE_DIR}" --disable-rrdp --disable-rsync \
            vrps --format "${fmt}" --output "${prefix}.${fmt}" \
            > "${prefix}.${fmt}.log" 2>&1
        rc=$?
        set -e
        if [ "${rc}" -ne 0 ]; then
            tail -n 10 "${prefix}.${fmt}.log" | sed 's/^/   [LOG] /'
            fail "Routinator の実行が失敗しました（--format ${fmt}、RC=${rc}）"
        fi
    done
}

# 判定 2: 3 形式の中身が一致するか。$1: 出力ファイルの接頭辞、$2: 比べない customer の一覧 (1 行 1 件)
# json を基準に、jsonext と slurm2 を diff で比べる。比べない customer の行は、先に awk で取り除く
# (awk は、1 つ目のファイル (比べない customer の一覧) を読み、2 つ目のファイルからその customer の行を除く)
check_same_in_all() {
    local prefix="$1" skip="$2" fmt
    for fmt in json jsonext slurm2; do
        awk -v skipfile="${skip}" 'FILENAME == skipfile { skip[$1] = 1; next } !($1 in skip)' \
            "${skip}" "${prefix}.${fmt}.txt" > "${prefix}.${fmt}.cmp"
    done
    # 比べる ASPA が 0 件なら、一致していても判定にならない
    if [ "$(wc -l < "${prefix}.json.cmp")" -eq 0 ]; then
        fail "json に、比べる ASPA が 1 件もありません（比べない customer $(wc -l < "${skip}") 件を除いたあと）"
    fi
    for fmt in jsonext slurm2; do
        if ! diff "${prefix}.json.cmp" "${prefix}.${fmt}.cmp" > "${prefix}.${fmt}.diff"; then
            info "   食い違い (diff の先頭 10 行。< が json、> が ${fmt}):"
            sed -n '1,10p' "${prefix}.${fmt}.diff" | sed 's/^/   /'
            fail "json と ${fmt} で ASPA の中身が違います（json $(wc -l < "${prefix}.json.cmp") 件、${fmt} $(wc -l < "${prefix}.${fmt}.cmp") 件）"
        fi
    done
}

# 期限が「今」までに来た customer を 1 行 1 件で書く。$1: detail のテキスト、$2: 書き出すファイル
# 期限は 2026-11-26T15:00:00Z の形にそろえてあるので、文字列の大小で比べられる
expired_customers() {
    local now
    now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    # detail の列: $1 customer、$2 provider (カンマ区切り)、$3 元のファイル、$4 期限
    awk -v now="${now}" '$4 != "-" && $4 <= now { print $1 }' "$1" > "$2"
}

# ===== 版による違い (0.15 系) =====
ROUTINATOR_HELP="$("${ROUTINATOR_BIN}" --help 2>&1 || true)"
case "${ROUTINATOR_HELP}" in
    *--enable-aspa*)
        info "この版は ASPA が既定で無効で、例外ファイルで ASPA を扱えないため、--enable-aspa を付けて 3 形式の一致と件数だけを見ます"
        info "1) --enable-aspa を付けた出力で、3 形式の ASPA が一致し、1 件以上出ているかを確認します"
        OLD="${WORK_DIR}/old"
        run_vrps "${OLD}" --enable-aspa
        for fmt in json jsonext slurm2; do
            to_lines "${fmt}" "${OLD}.${fmt}" "${OLD}.${fmt}.txt"
            check_no_duplicate "${fmt}" "${OLD}.${fmt}.txt"
        done
        to_detail "${OLD}.jsonext" "${OLD}.detail"
        expired_customers "${OLD}.detail" "${OLD}.skip"
        COUNT=$(wc -l < "${OLD}.json.txt")
        [ "${COUNT}" -ge 1 ] || fail "--enable-aspa を付けても ASPA が 1 件も出ていません"
        check_same_in_all "${OLD}" "${OLD}.skip"
        pass "json の ASPA ${COUNT} 件で 3 形式の中身が一致（実行の合間に期限が来て比べなかった customer $(wc -l < "${OLD}.skip") 件）"
        pass "テスト完了（3.1 VRP出力形式：ASPA の出力）"
        exit 0
        ;;
esac

# ===== 1) 外す customer と足す customer を実データから選ぶ =====
# 目印だけを足した例外ファイル
cat > "${WORK_DIR}/mark.json" <<EOF
{
  "slurmVersion": 2,
  "validationOutputFilters": {"prefixFilters": [], "bgpsecFilters": [], "aspaFilters": []},
  "locallyAddedAssertions": {
    "prefixAssertions": [], "bgpsecAssertions": [],
    "aspaAssertions": [{"customerAsn": ${MARK_CUSTOMER}, "providerAsns": [${MARK_PROVIDERS}]}]
  }
}
EOF

info "1) 例外ファイルで ASPA を外す・足す操作を 2) で試すため、実データの ASPA を 2 件選びます（aspaFilters で外す 1 件と、aspaAssertions で provider を足す 1 件）"
PICK="${WORK_DIR}/pick"
"${ROUTINATOR_BIN}" --repository-dir "${EXISTING_CACHE_DIR}" --disable-rrdp --disable-rsync \
    --exceptions "${WORK_DIR}/mark.json" \
    vrps --format jsonext --output "${PICK}.jsonext" > "${PICK}.log" 2>&1 \
    || { tail -n 10 "${PICK}.log" | sed 's/^/   [LOG] /'; fail "Routinator の実行が失敗しました（--format jsonext）"; }
to_detail "${PICK}.jsonext" "${PICK}.detail"

# 候補: 元のファイルが .asa だけ (実データ) で、次に当たらないもの。customer の小さい順に並べる
#   - provider が AS0 だけの ASPA。AS0 だけの ASPA に provider を足すと、Routinator は和集合ではなく
#     置き換えにする (0.16.0-rc1 の #1143。src/payload/validation.rs の aspa_assertions の処理) ため、判定 6 に使えない
#   - 期限が PICK_MARGIN より近い ASPA。テストの途中で消えると、判定 5・6 が正しく見られない
LIMIT=$(date -u -d "+${PICK_MARGIN}" +%Y-%m-%dT%H:%M:%SZ)
# detail の列: $1 customer、$2 provider (カンマ区切り)、$3 元のファイル、$4 期限
awk -v limit="${LIMIT}" '$3 == "asa" && $2 != "0" && $4 > limit' "${PICK}.detail" | sort -n -k1,1 > "${PICK}.candidates"
if [ "$(wc -l < "${PICK}.candidates")" -lt 2 ]; then
    fail "判定 5・6 に使える実データの ASPA が $(wc -l < "${PICK}.candidates") 件しかありません（外す用と足す用に 2 件要ります）"
fi
DROP=$(awk 'NR == 1 { print $1 }' "${PICK}.candidates")
ADD_TO=$(awk 'NR == 2 { print $1 }' "${PICK}.candidates")
ORIG=$(awk 'NR == 2 { print $2 }' "${PICK}.candidates")

# 足す provider は、その customer の provider に無いものを候補から選ぶ
EXTRA=""
for candidate in ${EXTRA_CANDIDATES}; do
    case ",${ORIG}," in
        *",${candidate},"*) ;;
        *) EXTRA="${candidate}"; break ;;
    esac
done
[ -n "${EXTRA}" ] || fail "AS${ADD_TO} に足す provider の候補が見つかりません（${ORIG}）"
# 判定 6 の期待値: 元の provider と足した provider を合わせ、小さい順に並べたもの
WANT=$( { printf '%s\n' "${ORIG}" | tr ',' '\n'; printf '%s\n' "${EXTRA}"; } | sort -n | paste -sd, )
info "   外す customer AS${DROP}、足す customer AS${ADD_TO}（provider ${ORIG} に AS${EXTRA} を足す）"

# ===== 2) 目印・外す・足すを入れて 3 形式で出力 =====
# 外す: 実データの customer を 1 件、aspaFilters に書く
# 足す: 目印と、実データの customer への provider の追加
cat > "${WORK_DIR}/main.exceptions.json" <<EOF
{
  "slurmVersion": 2,
  "validationOutputFilters": {
    "prefixFilters": [], "bgpsecFilters": [],
    "aspaFilters": [{"customerAsn": ${DROP}}]
  },
  "locallyAddedAssertions": {
    "prefixAssertions": [], "bgpsecAssertions": [],
    "aspaAssertions": [
      {"customerAsn": ${MARK_CUSTOMER}, "providerAsns": [${MARK_PROVIDERS}]},
      {"customerAsn": ${ADD_TO}, "providerAsns": [${EXTRA}]}
    ]
  }
}
EOF

info "2) 例外ファイルの ASPA が 3 形式に正しく出るかを確認します（目印の値、3 形式の一致、実データの有無、aspaFilters で外れるか、aspaAssertions で provider が合わさるか）"
MAIN="${WORK_DIR}/main"
run_vrps "${MAIN}" --exceptions "${WORK_DIR}/main.exceptions.json"
for fmt in json jsonext slurm2; do
    to_lines "${fmt}" "${MAIN}.${fmt}" "${MAIN}.${fmt}.txt"
    check_no_duplicate "${fmt}" "${MAIN}.${fmt}.txt"
done

# 1. 目印が 3 形式ともその値で出る
for fmt in json jsonext slurm2; do
    if ! grep -qx "${MARK_CUSTOMER} ${MARK_PROVIDERS}" "${MAIN}.${fmt}.txt"; then
        grep "^${MARK_CUSTOMER} " "${MAIN}.${fmt}.txt" | sed 's/^/   出力: /' || true
        fail "${fmt}: 目印の ASPA（AS${MARK_CUSTOMER} → ${MARK_PROVIDERS}）がその値で出ていません"
    fi
done

# 2. 3 形式で中身が一致する (1) の jsonext で読んだ期限が、3 形式を出し終えた今までに来た customer は比べない)
expired_customers "${PICK}.detail" "${MAIN}.skip"
check_same_in_all "${MAIN}" "${MAIN}.skip"

# 3. 実データの ASPA (元のファイルに .asa があるもの) が 1 件以上出ている
to_detail "${MAIN}.jsonext" "${MAIN}.detail"
# detail の 3 列目が元のファイル (asa・exception・mixed)
REAL_COUNT=$(awk '$3 == "asa" || $3 == "mixed"' "${MAIN}.detail" | wc -l)
[ "${REAL_COUNT}" -ge 1 ] || fail "実データの ASPA（jsonext の source が .asa のもの）が出ていません"

# 5. aspaFilters に書いた customer が 3 形式から消える
for fmt in json jsonext slurm2; do
    if grep -q "^${DROP} " "${MAIN}.${fmt}.txt"; then
        grep "^${DROP} " "${MAIN}.${fmt}.txt" | sed 's/^/   出力: /'
        fail "${fmt}: aspaFilters に書いた AS${DROP} の ASPA が消えていません"
    fi
done

# 6. 実データと同じ customer に足すと、provider が元の組と足した分を合わせたものになる
for fmt in json jsonext slurm2; do
    if ! grep -qx "${ADD_TO} ${WANT}" "${MAIN}.${fmt}.txt"; then
        grep "^${ADD_TO} " "${MAIN}.${fmt}.txt" | sed 's/^/   出力: /' || true
        info "   期待: ${ADD_TO} ${WANT}"
        fail "${fmt}: AS${ADD_TO} の provider が、元の組と足した分を合わせたものになっていません"
    fi
done

pass "json の ASPA $(wc -l < "${MAIN}.json.txt") 件で 3 形式の中身が一致（実行の合間に期限が来て比べなかった customer $(wc -l < "${MAIN}.skip") 件）、目印（AS${MARK_CUSTOMER} → ${MARK_PROVIDERS}）あり、実データの ASPA（.asa 由来）${REAL_COUNT} 件"
info "   aspaFilters の AS${DROP} は消え、AS${ADD_TO} は provider ${WANT}"

# ===== 3) --disable-aspa =====
info "3) --disable-aspa で、3 形式のどれにも ASPA が出なくなるかを確認します（目印を足した例外ファイルも付ける）"
OFF="${WORK_DIR}/off"
run_vrps "${OFF}" --disable-aspa --exceptions "${WORK_DIR}/mark.json"

# 4. どの形式にも ASPA が 1 件も出ない
for fmt in json jsonext slurm2; do
    to_lines "${fmt}" "${OFF}.${fmt}" "${OFF}.${fmt}.txt"
    COUNT=$(wc -l < "${OFF}.${fmt}.txt")
    if [ "${COUNT}" -ne 0 ]; then
        sed -n '1,5p' "${OFF}.${fmt}.txt" | sed 's/^/   出力: /'
        fail "${fmt}: --disable-aspa を付けても ASPA が ${COUNT} 件出ています"
    fi
done
# 出力そのものが空なら、ASPA が 0 件でも判定にならない。json に ROA が出ていることも確かめる
ROA_COUNT=$(python3 "${TO_LINES}" roa-count "${OFF}.json" 2>&1) || fail "--disable-aspa の json の出力から ROA の件数を読めません（${ROA_COUNT}）"
[ "${ROA_COUNT}" -ge 1 ] || fail "--disable-aspa の json の出力に ROA が 1 件もありません（出力そのものが空になっています）"
pass "--disable-aspa で 3 形式とも ASPA が 0 件（json の ROA は ${ROA_COUNT} 件）"

pass "テスト完了（3.1 VRP出力形式：ASPA の出力）"
