#!/usr/bin/env bash
# 21_3_check_all_rir.sh
#
# 2. データ取得と検証機能 → 2.1 RPKIデータの取得
#   各RIRリポジトリからのデータダウンロード確認テスト
#
#   21_1_fetch_rsync (rsync) と 21_2_fetch_rrdp (RRDP) が出力した vrps.json を読み、
#   どちらにも 5 つの RIR (AFRINIC・APNIC・ARIN・LACNIC・RIPE) の TA から来た VRP があるかを検証する。
#   vrps.json が 1 つでも無ければ、確かめられなかったものとして FAIL にする。
#

set -euo pipefail

# ===== 環境変数 =====
: "${RSYNC_JSON:=./routinator-rsync-out/vrps.json}"
: "${RRDP_JSON:=./routinator-rrdp-out/vrps.json}"

# ===== 表示用ヘルパ =====
pass() { printf '\e[32m[PASS]\e[0m %s\n' "$*"; }
fail() { printf '\e[31m[FAIL]\e[0m %s\n' "$*"; exit 1; }
info() { printf '\e[36m[INFO]\e[0m %s\n' "$*"; }
warn() { printf '\e[33m[WARN]\e[0m %s\n' "$*"; }

# ===== クリーンアップ =====
WORK_DIR=$(mktemp -d)
LIST_TA="${WORK_DIR}/list_ta.py"
trap 'rm -rf "${WORK_DIR}"' EXIT

info "テスト開始（2.1 RPKIデータの取得）: rsync と RRDP のそれぞれで取ったデータに、5 つの RIR (AFRINIC・APNIC・ARIN・LACNIC・RIPE) の VRP がそろっているか"

command -v python3 >/dev/null 2>&1 || fail "python3 が見つかりません"

# ===== vrps.json の VRP ごとの TA を 1 行 1 件で出す (python3) =====
# 出すテキストの形 (VRP 1 件につき 1 行、その VRP が来た TA の名前)。例:
#   apnic
#   ripe
# JSON が読めない、roas が無いなどのときは、エラーを標準エラーに出して 0 以外で終わる
cat > "${LIST_TA}" <<'PY'
import json
import sys

# vrps.json (Routinator の --format json) の形:
#   {"metadata": {...},
#    "roas": [{"asn": "AS13335", "prefix": "1.0.0.0/24", "maxLength": 24, "ta": "apnic"}, ...],
#    "routerKeys": [...], "aspas": [...]}
# TA の名前は TAL のファイル名 (afrinic・apnic・arin・lacnic・ripe)
with open(sys.argv[1], encoding="utf-8") as f:
    data = json.load(f)
for roa in data["roas"]:
    print(roa["ta"])
PY

# 5 つの RIR の TA の名前。comm で比べるので、LC_ALL=C の sort の順に並べておく
REQUIRED="${WORK_DIR}/required.txt"
printf '%s\n' afrinic apnic arin lacnic ripe > "${REQUIRED}"

# 1 つの vrps.json を確かめる。引数: 表示名 (rsync / RRDP)、vrps.json のパス、出力元のスクリプト
# 5 つそろっていれば PASS を出して 0 を返す。そろっていない・読めないときは材料を WARN で出して 1 を返す
# (FAIL はもう一方も確かめてから、最後にまとめて出す)
check_rir() {
    local label="$1" json="$2" producer="$3"
    local tas="${WORK_DIR}/${label}-ta.txt" found="${WORK_DIR}/${label}-found.txt" missing vrp_count

    if [ ! -f "${json}" ]; then
        warn "${label} 版の vrps.json が見つかりません: ${json}（${producer} の出力）"
        return 1
    fi
    if ! python3 "${LIST_TA}" "${json}" > "${tas}" 2> "${tas}.err"; then
        # python のエラーは、最後の行 (例外の種類と理由) だけを出す
        tail -n 1 "${tas}.err" | sed 's/^/   /'
        warn "${label} 版の vrps.json を読めません: ${json}"
        return 1
    fi
    vrp_count=$(wc -l < "${tas}")

    # 手元は ja_JP.UTF-8、CI は C で動く。ロケールで sort の並びが変わり、comm に渡す 2 つのファイルの並べ方が
    # 食い違うと comm が誤った差を返すので、sort と comm は LC_ALL=C で動かす
    # TA の名前は小文字にそろえてから比べる (大文字で出ても、同じ RIR として数える)
    tr '[:upper:]' '[:lower:]' < "${tas}" | LC_ALL=C sort -u > "${found}"
    missing=$(LC_ALL=C comm -23 "${REQUIRED}" "${found}" | paste -sd ' ' -)
    if [ -n "${missing}" ]; then
        info "   ${label} 版で VRP があった TA: $(paste -sd ' ' "${found}")"
        warn "${label} 版に VRP が無い RIR があります: ${missing}（VRP ${vrp_count} 件）"
        return 1
    fi
    pass "${label} 版: 5 つの RIR の VRP がそろっています（VRP ${vrp_count} 件）"
    return 0
}

FAILED=""

info "1) rsync で取ったデータに、5 つの RIR の VRP がそろっているかを確認します"
check_rir rsync "${RSYNC_JSON}" 21_1_fetch_rsync.sh || FAILED="${FAILED} rsync"

info "2) RRDP で取ったデータに、5 つの RIR の VRP がそろっているかを確認します"
check_rir RRDP "${RRDP_JSON}" 21_2_fetch_rrdp.sh || FAILED="${FAILED} RRDP"

if [ -n "${FAILED}" ]; then
    fail "5 つの RIR の VRP がそろっていることを確かめられませんでした:${FAILED}"
fi

pass "テスト完了（2.1 RPKIデータの取得）"
