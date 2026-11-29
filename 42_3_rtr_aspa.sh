#!/usr/bin/env bash
# 42_3_rtr_aspa.sh
#
# 4. RTRプロトコル機能 → 4.2 RTRプロトコル動作 → 4.2.3 RTR で配信される ASPA
#   RTR (v2) で配信される ASPA を検証する。サーバを 2 回起動し、v2 の Reset Query で次を見る。
#     前提. ASPA を有効にして起動すると、実データの ASPA が RTR で 1 件以上届く
#     1. --disable-aspa を付けて起動すると、ASPA が RTR で 1 件も届かない
#   前提をサーバで確かめるのは、「サーバで ASPA が載らない」壊れ方と「--disable-aspa が効いた」状態を見分けるため
#   (vrps で確かめると、サーバのときだけ ASPA が載らない退行を見逃す)。
#
#   例外ファイル (--exceptions) は使わない。0.16.2 では、--disable-aspa を付けても例外ファイルで足した ASPA は
#   RTR と /json-delta で配信される (vrps の出力からは消える) ため。
#
#   0.15 系は --disable-aspa が無い (ASPA は既定で無効)。前提は --enable-aspa を付けて起動し、
#   判定 1 は --enable-aspa を付けずに起動して、ASPA が届かないことを見る。
#
#   サーバは必ず本スクリプトが起動する (常駐のデーモンではデータを制御できないため)。
#   REPOSITORY_DIR に rsync のキャッシュ (21_1 の成果物) を渡す。
#
#   python は RTR で問い合わせ、届いた PDU を 1 行 1 件のテキストに変えるだけにし、数える・判定は shell で行う。
#

set -euo pipefail

# ===== 環境変数 =====
: "${ROUTINATOR_BIN:=routinator}"
: "${REPOSITORY_DIR:=}"
: "${RTR_PORT:=3332}"
: "${HTTP_PORT:=8332}"
: "${SERVER_WAIT:=60}"
: "${DATA_WAIT:=180}"

# ===== 表示用ヘルパ =====
pass() { printf '\e[32m[PASS]\e[0m %s\n' "$*"; }
fail() { printf '\e[31m[FAIL]\e[0m %s\n' "$*"; exit 1; }
info() { printf '\e[36m[INFO]\e[0m %s\n' "$*"; }

# ===== クリーンアップ =====
WORK_DIR=$(mktemp -d)
DELTA_FILE="${WORK_DIR}/json-delta.json"
SERVER_LOG="${WORK_DIR}/server.log"
CLIENT="${WORK_DIR}/rtr_client.py"
STARTED_PID=""
cleanup() {
    if [ -n "${STARTED_PID}" ]; then
        kill "${STARTED_PID}" 2>/dev/null || true
        wait "${STARTED_PID}" 2>/dev/null || true
    fi
    rm -rf "${WORK_DIR}"
}
trap cleanup EXIT INT TERM

show_server_log() {
    info "サーバーログ (末尾10行):"
    tail -n 10 "${SERVER_LOG}" | awk '{print "   [LOG] " $0}'
}

info "テスト開始（4.2 RTRプロトコル動作：RTR で配信される ASPA）"
info "検証内容: --disable-aspa を付けると、RTR (v2) で ASPA が配信されなくなるか"

for cmd in "${ROUTINATOR_BIN}" python3 curl ss; do
    command -v "${cmd}" >/dev/null 2>&1 || fail "${cmd} コマンドが見つかりません"
done
if [ -z "${REPOSITORY_DIR}" ] || [ ! -d "${REPOSITORY_DIR}" ]; then
    fail "REPOSITORY_DIR に rsync のキャッシュを指定してください（今: '${REPOSITORY_DIR}'）"
fi
for port in "${RTR_PORT}" "${HTTP_PORT}"; do
    if ss -tln 2>/dev/null | grep -q ":${port} "; then
        fail "ポート ${port} は既に使われています（RTR_PORT / HTTP_PORT で変えられます）"
    fi
done

# ===== RTR で問い合わせ、届いた PDU を 1 行 1 件のテキストに変える (python3) =====
# 下の python は、実行時に一時ディレクトリ (mktemp -d。終わったら消す) へ rtr_client.py として書き出し、
# このスクリプトの shell から呼ぶ。
# 使い方と、出すテキストの形:
#   python3 rtr_client.py query-v2 <RTR のポート>
#       v2 の Reset Query を送り、届いた PDU を 1 行 1 件で出す。例:
#         3                     … Cache Response (応答の始まり)
#         4                     … IPv4 の VRP (6 は IPv6 の VRP、9 は router key)
#         11 64496 64497,64498  … ASPA (customer と provider)
#         7                     … End of Data (応答の終わり)
#       Error Report は「10 エラーの番号」、途中で接続が切れたら最後に「closed」
#   python3 rtr_client.py announced-count <json-delta のファイル>
#       /json-delta の announced の件数を 1 行で出す (読めなければ 0)
cat > "${CLIENT}" <<'PY'
import json
import socket
import sys

# RTR の PDU の形 (RFC 8210、版 2 は draft-ietf-sidrops-8210bis)。先頭 8 バイトはどの種類でも同じ
#   1 バイト目     版 (0・1・2)
#   2 バイト目     種類 (3 = Cache Response、4 = IPv4 の VRP、6 = IPv6 の VRP、7 = End of Data、
#                        8 = Cache Reset、10 = Error Report、11 = ASPA)
#   3〜4 バイト目  種類ごとの値 (Error Report ならエラーの番号)
#   5〜8 バイト目  PDU 全体の長さ (バイト)
# ASPA (種類 11) は、9〜12 バイト目が customer の AS 番号、13 バイト目から後ろが 4 バイトずつ provider の AS 番号
TYPE_ASPA = 11
TYPE_END_OF_DATA = 7
TYPE_CACHE_RESET = 8
TYPE_ERROR_REPORT = 10

# v2 の Reset Query: 版 2、種類 2、値 0、長さ 8
RESET_QUERY_V2 = bytes([2, 2, 0, 0, 0, 0, 0, 8])


def pdu_line(raw):
    """受け取った PDU 1 つ (バイト列) を 1 行のテキストにする。
       ASPA は「11 customer provider,provider,...」、Error Report は「10 エラーの番号」、ほかは種類の番号だけ"""
    pdu_type = raw[1]
    if pdu_type == TYPE_ASPA:
        customer = int.from_bytes(raw[8:12], "big")
        providers = []
        for i in range(12, len(raw), 4):
            providers.append(str(int.from_bytes(raw[i:i + 4], "big")))
        return f"{pdu_type} {customer} {','.join(providers)}"
    if pdu_type == TYPE_ERROR_REPORT:
        code = int.from_bytes(raw[2:4], "big")
        return f"{pdu_type} {code}"
    return str(pdu_type)


def cmd_query_v2(port):
    """v2 の Reset Query を送り、応答の終わり (End of Data / Cache Reset / Error Report) までの PDU を 1 行ずつ出す。
       終わりの PDU が来る前にサーバが接続を閉じたら、最後に「closed」と出す"""
    sock = socket.create_connection(("127.0.0.1", port), timeout=30)
    # 全件の応答は数十 MB になる。makefile で受け取りを溜めておき、PDU ごとに必要なバイト数だけ読む
    reader = sock.makefile("rb")
    try:
        sock.sendall(RESET_QUERY_V2)
        while True:
            header = reader.read(8)
            if len(header) < 8:
                print("closed")
                return
            length = int.from_bytes(header[4:8], "big")
            rest = reader.read(length - 8)
            print(pdu_line(header + rest))
            if header[1] in (TYPE_END_OF_DATA, TYPE_CACHE_RESET, TYPE_ERROR_REPORT):
                return
    finally:
        reader.close()
        sock.close()


def cmd_announced_count(path):
    """/json-delta の出力の announced の件数を出す。読めないときは 0
       /json-delta の形: {"reset": true, "session": ..., "serial": ..., "announced": [...], ...}"""
    try:
        with open(path) as f:
            delta = json.load(f)
    except Exception:
        print(0)
        return
    if "announced" in delta:
        print(len(delta["announced"]))
    else:
        print(0)


# 1 つ目の引数で、するコマンドを選ぶ (query-v2・announced-count。使い方はこのヒアドキュメントの直前のコメント)
command = sys.argv[1]
if command == "query-v2":
    cmd_query_v2(int(sys.argv[2]))
elif command == "announced-count":
    cmd_announced_count(sys.argv[2])
else:
    print(f"知らないコマンドです: {command}")
    sys.exit(1)
PY

# v2 の Reset Query を送り、応答の形を確かめてから、届いた ASPA を ASPA_FILE に書く。VRP の件数は VRP_COUNT に入れる
#   応答の形: 1 行目が 3 (Cache Response)、最後の行が 7 (End of Data)。VRP (4 か 6) が 1 件以上
#   (VRP が 1 件も無いなら、データが届いていない。ASPA が 0 件でも判定に進まない)
query_v2() {
    local out="${WORK_DIR}/pdus.txt" first last
    if ! python3 "${CLIENT}" query-v2 "${RTR_PORT}" > "${out}" 2> "${out}.err"; then
        sed 's/^/   /' "${out}.err"
        show_server_log
        fail "v2 の Reset Query に失敗しました"
    fi
    first=$(sed -n '1p' "${out}")
    last=$(sed -n '$p' "${out}")
    if [ "${first}" != 3 ] || [ "${last}" != 7 ]; then
        info "   応答の最初の行: ${first} / 最後の行: ${last}"
        show_server_log
        fail "v2: Cache Response で始まり End of Data で終わる形になっていません"
    fi
    VRP_COUNT=$(grep -c -x -E '4|6' "${out}" || true)
    if [ "${VRP_COUNT}" -eq 0 ]; then
        fail "v2: VRP が 1 件も届いていません"
    fi
    grep '^11 ' "${out}" > "${ASPA_FILE}" || true
}

# サーバを起動し、RTR のポートが開いて /json-delta にデータが出るまで待つ。引数: サーバに付けるオプション
start_server() {
    info "   サーバーを起動します（${*:-追加のオプションなし}、RTR ${RTR_PORT}、HTTP ${HTTP_PORT}）"
    "${ROUTINATOR_BIN}" "$@" \
        --repository-dir "${REPOSITORY_DIR}" --disable-rrdp --disable-rsync \
        server --rtr "127.0.0.1:${RTR_PORT}" --http "127.0.0.1:${HTTP_PORT}" \
        > "${SERVER_LOG}" 2>&1 &
    STARTED_PID=$!

    local waited=0
    until ss -tln 2>/dev/null | grep -q ":${RTR_PORT} "; do
        if [ "${waited}" -ge "${SERVER_WAIT}" ] || ! kill -0 "${STARTED_PID}" 2>/dev/null; then
            show_server_log
            fail "RTR ポート ${RTR_PORT} が開きませんでした"
        fi
        sleep 1
        waited=$(( waited + 1 ))
    done

    waited=0
    until [ "$(announced_count)" -gt 0 ]; do
        if [ "${waited}" -ge "${DATA_WAIT}" ]; then
            show_server_log
            fail "${DATA_WAIT} 秒待っても /json-delta の announced が空のままです"
        fi
        sleep 5
        waited=$(( waited + 5 ))
    done
    info "   データが利用可能になりました（${waited}秒）"
}

# 今のサーバの /json-delta を取り、announced の件数を出す。取れなかったら 0
# (前に取ったファイルを先に消す。消さないと、取れなかったときに前のサーバの件数を読んでしまう)
announced_count() {
    rm -f "${DELTA_FILE}"
    curl -s --max-time 30 -o "${DELTA_FILE}" "http://127.0.0.1:${HTTP_PORT}/json-delta" 2>/dev/null || true
    python3 "${CLIENT}" announced-count "${DELTA_FILE}"
}

# start_server で起動したサーバを止め、ポートが空くまで待つ
stop_server() {
    kill "${STARTED_PID}" 2>/dev/null || true
    wait "${STARTED_PID}" 2>/dev/null || true
    STARTED_PID=""
    local waited=0
    while ss -tln 2>/dev/null | grep -q ":${RTR_PORT} "; do
        if [ "${waited}" -ge "${SERVER_WAIT}" ]; then
            fail "サーバーを止めても RTR ポート ${RTR_PORT} が空きません"
        fi
        sleep 1
        waited=$(( waited + 1 ))
    done
}

# ===== 版による違い =====
# ENABLED_OPTS: ASPA を有効にして起動するオプション、DISABLED_OPTS: ASPA を無効にして起動するオプション
# ENABLED_HOW・DISABLED_HOW: 表示に出す、ASPA を有効・無効にした方法
ROUTINATOR_HELP="$("${ROUTINATOR_BIN}" --help 2>&1 || true)"
case "${ROUTINATOR_HELP}" in
    *--enable-aspa*)
        ENABLED_OPTS=(--enable-aspa)
        ENABLED_HOW="--enable-aspa を付けた"
        DISABLED_OPTS=()
        DISABLED_HOW="--enable-aspa を付けない"
        info "この版は ASPA が既定で無効なので、--enable-aspa を付けると届き、付けないと届かないかを見ます"
        ;;
    *)
        ENABLED_OPTS=()
        ENABLED_HOW="既定のまま"
        DISABLED_OPTS=(--disable-aspa)
        DISABLED_HOW="--disable-aspa を付けた"
        ;;
esac

ASPA_FILE="${WORK_DIR}/aspas.txt"

# ===== 1) 前提: ASPA を有効にしたサーバで、実データの ASPA が RTR で届く =====
info "1) 前提: ASPA を有効にしたサーバで、実データの ASPA が RTR v2 で届くかを確認します（届かないなら、2) で「届かない」ことを確かめても意味がないため）"
start_server ${ENABLED_OPTS[@]+"${ENABLED_OPTS[@]}"}
query_v2
ASPA_COUNT=$(wc -l < "${ASPA_FILE}")
if [ "${ASPA_COUNT}" -eq 0 ]; then
    show_server_log
    fail "ASPA を有効にしたサーバ (${ENABLED_HOW}) で、ASPA が RTR で 1 件も届きません（キャッシュに ASPA が無いか、サーバで ASPA が載っていません。判定 1 が意味を持たないため中止します）"
fi
pass "ASPA を有効にしたサーバ (${ENABLED_HOW}) では、ASPA が RTR で ${ASPA_COUNT} 件届きました（VRP は ${VRP_COUNT} 件）"
stop_server

# ===== 2) ASPA を無効にしたサーバで、ASPA が RTR で届かない =====
info "2) ASPA を無効にしたサーバで、ASPA が RTR v2 で 1 件も届かないかを確認します"
start_server ${DISABLED_OPTS[@]+"${DISABLED_OPTS[@]}"}
query_v2
ASPA_COUNT=$(wc -l < "${ASPA_FILE}")
if [ "${ASPA_COUNT}" -ne 0 ]; then
    sed -n '1,5p' "${ASPA_FILE}" | sed 's/^/   届いた ASPA: /'
    fail "ASPA を無効にしたサーバ (${DISABLED_HOW}) でも、ASPA が RTR で ${ASPA_COUNT} 件届いています"
fi
pass "ASPA を無効にしたサーバ (${DISABLED_HOW}) では、ASPA は RTR で 1 件も届きませんでした（VRP は ${VRP_COUNT} 件）"

pass "テスト完了（4.2 RTRプロトコル動作：RTR で配信される ASPA）"
