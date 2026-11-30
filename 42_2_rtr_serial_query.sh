#!/usr/bin/env bash
# 42_2_rtr_serial_query.sh
#
# 4. RTRプロトコル機能 → 4.2 RTRプロトコル動作 → 4.2.2 差分の送信 (Serial Query)
#   データが変わったときに、RTR で差分を正しく送るかを検証する。
#   空のリポジトリとローカル例外ファイル (--exceptions) だけでサーバを動かし、例外ファイルを書き換えて
#   データを A → B → C → D → E と変える (例外ファイルは検証のたびに読み直される)。
#   そのたびに、Serial Notify、Serial Query への差分、Cache Reset、/json-delta の差分が期待どおりかを見る。
#
#   キャッシュもネットワークも使わない。サーバは必ず本スクリプトが起動する。
#

set -euo pipefail

# ===== 環境変数 =====
: "${ROUTINATOR_BIN:=routinator}"
: "${RTR_PORT:=3331}"
: "${HTTP_PORT:=8331}"
: "${SERVER_WAIT:=60}"
# 1 回の書き換えが serial に反映されるまでの上限。検証は --refresh の間隔で走る
: "${SERIAL_WAIT:=60}"

# ===== 表示用ヘルパ =====
pass() { printf '\e[32m[PASS]\e[0m %s\n' "$*"; }
fail() { printf '\e[31m[FAIL]\e[0m %s\n' "$*"; exit 1; }
info() { printf '\e[36m[INFO]\e[0m %s\n' "$*"; }

# ===== クリーンアップ =====
WORK_DIR=$(mktemp -d)
REPO_DIR="${WORK_DIR}/repository"
EXCEPTIONS="${WORK_DIR}/exceptions.json"
DELTA_FILE="${WORK_DIR}/json-delta.json"
DELTA_LINES="${WORK_DIR}/json-delta.txt"
SERVER_LOG="${WORK_DIR}/server.log"
CLIENT="${WORK_DIR}/rtr_client.py"
NOTIFY_OUT="${WORK_DIR}/notify.out"
NOTIFY_READY="${WORK_DIR}/notify.ready"
STARTED_PID=""
NOTIFY_PID=""
cleanup() {
    for pid in "${NOTIFY_PID}" "${STARTED_PID}"; do
        if [ -n "${pid}" ]; then
            kill "${pid}" 2>/dev/null || true
            wait "${pid}" 2>/dev/null || true
        fi
    done
    rm -rf "${WORK_DIR}"
}
trap cleanup EXIT INT TERM
mkdir -p "${REPO_DIR}"

# サーバログ (末尾 10 行) を出してから FAIL にする
fail_with_log() {
    info "サーバログ (末尾10行):"
    tail -n 10 "${SERVER_LOG}" | awk '{print "   [LOG] " $0}'
    fail "$@"
}

info "テスト開始（4.2 RTRプロトコル動作）: データが変わったときに、Serial Notify と、Serial Query への差分 (または Cache Reset) を正しく送るか"

for cmd in "${ROUTINATOR_BIN}" python3 curl ss; do
    command -v "${cmd}" >/dev/null 2>&1 || fail "${cmd} コマンドが見つかりません"
done
for port in "${RTR_PORT}" "${HTTP_PORT}"; do
    if ss -tln 2>/dev/null | grep -q ":${port} "; then
        fail "ポート ${port} は既に使われています（RTR_PORT / HTTP_PORT で変えられます）"
    fi
done

# ===== RTR で問い合わせ、届いた PDU や /json-delta を 1 行 1 件のテキストに変える (python3) =====
# 出すテキストの形:
#   query-reset・query-serial (v1 の Reset Query / Serial Query を送る): 届いた PDU を 1 行 1 件。1 列目が種類、2 列目が版。例:
#     3 1 61234                             … Cache Response (session)
#     4 1 announce 192.0.2.0/24 24 64496    … IPv4 の VRP (announce か withdraw、prefix、maxLength、AS 番号)
#     6 1 withdraw 2001:db8::/32 48 64496   … IPv6 の VRP
#     7 1 61234 1                           … End of Data (session、serial)
#     8 1                                   … Cache Reset
#     10 1 2                                … Error Report (エラーの番号)
#     途中で接続が切れたら、最後に「closed」
#   wait-notify (v1 の Reset Query の全件を読み捨て、接続したまま Serial Notify を待つ。読み捨てたら、準備できたしるしのファイルを作る):
#     そのあと届いた PDU を上と同じ形で。Serial Notify は「0 1 session serial」。待つ秒数を過ぎたら「timeout」
#   json-delta: /json-delta を次の形で。読めなければ何も出さない。例:
#     reset false
#     session 1795951748
#     serial 1
#     announce 203.0.113.0/24 24 64497      … announced の routeOrigin (prefix、maxLength、AS 番号)
#     withdraw 198.51.100.0/24 24 64496     … withdrawn の routeOrigin
cat > "${CLIENT}" <<'PY'
import ipaddress
import json
import socket
import sys

# RTR の PDU の形 (RFC 8210)。先頭 8 バイトはどの種類でも同じ
#   1 バイト目     版
#   2 バイト目     種類 (0 = Serial Notify、3 = Cache Response、4 = IPv4 の VRP、6 = IPv6 の VRP、7 = End of Data、
#                        8 = Cache Reset、10 = Error Report)
#   3〜4 バイト目  種類ごとの値 (Serial Notify・Cache Response・End of Data なら session、Error Report ならエラーの番号)
#   5〜8 バイト目  PDU 全体の長さ (バイト)
# 種類ごとの残り:
#   IPv4 の VRP   9 バイト目 flags、10 バイト目 prefix 長、11 バイト目 maxLength、13〜16 バイト目 アドレス、17〜20 バイト目 AS 番号
#   IPv6 の VRP   9〜11 バイト目は IPv4 と同じ、13〜28 バイト目 アドレス、29〜32 バイト目 AS 番号
#   Serial Notify と End of Data   9〜12 バイト目 serial
# flags の最下位ビットが 1 なら announce、0 なら withdraw
TYPE_SERIAL_NOTIFY = 0
TYPE_CACHE_RESPONSE = 3
TYPE_IPV4 = 4
TYPE_IPV6 = 6
TYPE_END_OF_DATA = 7
TYPE_CACHE_RESET = 8
TYPE_ERROR_REPORT = 10


def number(raw, start, end):
    """raw の start から end の手前までのバイトを、符号なしの整数として読む"""
    return int.from_bytes(raw[start:end], "big")


def flag_word(flags):
    if flags & 1:
        return "announce"
    return "withdraw"


def read_pdus(reader, stop_types, show):
    """reader から PDU を読み、種類が stop_types のどれかの PDU まで読んだら返る。
       show が True なら、読んだ PDU を 1 行ずつ出す。終わりの PDU の前に接続が閉じたら「closed」と出す"""
    while True:
        header = reader.read(8)
        if len(header) < 8:
            print("closed")
            return
        length = number(header, 4, 8)
        raw = header + reader.read(length - 8)
        version = raw[0]
        pdu_type = raw[1]

        if show:
            # PDU 1 つを 1 行のテキストにする (形はヒアドキュメントの直前のコメント)
            header_value = number(raw, 2, 4)
            if pdu_type == TYPE_CACHE_RESPONSE:
                line = f"{pdu_type} {version} {header_value}"
            elif pdu_type == TYPE_IPV4:
                address = ipaddress.IPv4Address(raw[12:16])
                line = f"{pdu_type} {version} {flag_word(raw[8])} {address}/{raw[9]} {raw[10]} {number(raw, 16, 20)}"
            elif pdu_type == TYPE_IPV6:
                address = ipaddress.IPv6Address(raw[12:28])
                line = f"{pdu_type} {version} {flag_word(raw[8])} {address}/{raw[9]} {raw[10]} {number(raw, 28, 32)}"
            elif pdu_type in (TYPE_SERIAL_NOTIFY, TYPE_END_OF_DATA):
                line = f"{pdu_type} {version} {header_value} {number(raw, 8, 12)}"
            elif pdu_type == TYPE_ERROR_REPORT:
                line = f"{pdu_type} {version} {header_value}"
            else:
                line = f"{pdu_type} {version}"
            print(line, flush=True)

        if pdu_type in stop_types:
            return


# Reset Query: 版 1、種類 2、値 0、長さ 8
RESET_QUERY = bytes([1, 2, 0, 0, 0, 0, 0, 8])
RESPONSE_END = (TYPE_END_OF_DATA, TYPE_CACHE_RESET, TYPE_ERROR_REPORT)


def cmd_query(port, pdu):
    """pdu を送り、応答の終わり (End of Data / Cache Reset / Error Report) までの PDU を 1 行ずつ出す"""
    sock = socket.create_connection(("127.0.0.1", port), timeout=30)
    reader = sock.makefile("rb")
    try:
        sock.sendall(pdu)
        read_pdus(reader, RESPONSE_END, True)
    finally:
        reader.close()
        sock.close()


def cmd_wait_notify(port, ready_path, timeout):
    """Reset Query の応答を読み捨ててから ready_path を作り、Serial Notify (か Error Report) が届くまで待つ"""
    sock = socket.create_connection(("127.0.0.1", port), timeout=30)
    reader = sock.makefile("rb")
    try:
        sock.sendall(RESET_QUERY)
        read_pdus(reader, RESPONSE_END, False)
        open(ready_path, "w").close()
        sock.settimeout(timeout)
        try:
            read_pdus(reader, (TYPE_SERIAL_NOTIFY, TYPE_ERROR_REPORT), True)
        except socket.timeout:
            print("timeout")
    finally:
        reader.close()
        sock.close()


def cmd_json_delta(path):
    """/json-delta を「reset」「session」「serial」と、routeOrigin の announce / withdraw の行にする。読めないときは何も出さない
       /json-delta の形: {"reset": false, "session": "1795951748", "fromSerial": 0, "serial": 1,
                          "announced": [{"type": "routeOrigin", "asn": "AS64497", "prefix": "203.0.113.0/24", "maxLength": 24}],
                          "withdrawn": [{"type": "routeOrigin", "asn": "AS64496", "prefix": "198.51.100.0/24", "maxLength": 24}]}"""
    try:
        with open(path) as f:
            delta = json.load(f)
    except Exception:
        return
    print(f"reset {str(delta['reset']).lower()}")
    print(f"session {delta['session']}")
    print(f"serial {delta['serial']}")
    for word, key in (("announce", "announced"), ("withdraw", "withdrawn")):
        if key not in delta:
            continue
        for item in delta[key]:
            if item["type"] != "routeOrigin":
                continue
            asn = item["asn"].removeprefix("AS")
            print(f"{word} {item['prefix']} {item['maxLength']} {asn}")


# 1 つ目の引数で、するコマンドを選ぶ (query-reset・query-serial・wait-notify・json-delta)
command = sys.argv[1]
if command == "query-reset":
    cmd_query(int(sys.argv[2]), RESET_QUERY)
elif command == "query-serial":
    # Serial Query: 版 1、種類 1、session (2 バイト)、長さ 12、serial (4 バイト)
    session = int(sys.argv[3])
    serial = int(sys.argv[4])
    serial_query = bytes([1, 1]) + session.to_bytes(2, "big") + (12).to_bytes(4, "big") + serial.to_bytes(4, "big")
    cmd_query(int(sys.argv[2]), serial_query)
elif command == "wait-notify":
    cmd_wait_notify(int(sys.argv[2]), sys.argv[3], float(sys.argv[4]))
elif command == "json-delta":
    cmd_json_delta(sys.argv[2])
else:
    print(f"知らないコマンドです: {command}")
    sys.exit(1)
PY

# ===== データ =====
# 例外ファイルに書く VRP (prefix、maxLength、AS 番号)。データ A〜E は、この中のいくつかを組み合わせたもの
vrp_of() {
    case "$1" in
        P1) echo "192.0.2.0/24 24 64496" ;;
        P2) echo "198.51.100.0/24 24 64496" ;;
        P3) echo "203.0.113.0/24 24 64497" ;;
        P4) echo "2001:db8::/32 48 64496" ;;
    esac
}
# 例外ファイルをデータ $1 (A〜E) にする。書きかけを読まれないよう、別名で書いてから置き換える
write_exceptions() {
    local keys entries="" key prefix maxlen asn
    # データ A〜E の中身 (どの VRP を書くか)
    case "$1" in
        A) keys="P1 P2" ;;
        B) keys="P1 P3" ;;
        C) keys="P1 P3 P4" ;;
        D) keys="P3 P4" ;;
        E) keys="P2 P3 P4" ;;
    esac
    for key in ${keys}; do
        read -r prefix maxlen asn <<< "$(vrp_of "${key}")"
        if [ -n "${entries}" ]; then
            entries="${entries}, "
        fi
        entries="${entries}{\"asn\": ${asn}, \"prefix\": \"${prefix}\", \"maxPrefixLength\": ${maxlen}}"
    done
    cat > "${EXCEPTIONS}.tmp" <<EOF
{
  "slurmVersion": 1,
  "validationOutputFilters": {"prefixFilters": [], "bgpsecFilters": []},
  "locallyAddedAssertions": {"prefixAssertions": [${entries}], "bgpsecAssertions": []}
}
EOF
    mv "${EXCEPTIONS}.tmp" "${EXCEPTIONS}"
}

# 期待する変化 $1 (「-P2 +P3」のように、- が withdraw、+ が announce) を、
# 「announce|withdraw prefix maxLength AS番号」の行にしてファイル $2 に書く。例: -P2 → withdraw 198.51.100.0/24 24 64496
# 手元は ja_JP.UTF-8、CI は C で動く。ロケールで sort の並びが変わり、cmp で比べる 2 つのファイルの並べ方が
# 食い違うと、同じ中身でも違うと判定するので、sort は LC_ALL=C で動かす
expect_change() {
    local word flag
    for word in $1; do
        if [ "${word:0:1}" = + ]; then
            flag=announce
        else
            flag=withdraw
        fi
        echo "${flag} $(vrp_of "${word:1}")"
    done | LC_ALL=C sort > "$2"
}

# 届いた PDU の行 (ファイル $1) の、最初と最後を除いた中身を「announce|withdraw prefix maxLength AS番号」にしてファイル $2 に書く。
# VRP でない PDU は、そのままの行で残す (期待と合わなくなり、FAIL の材料に出る)
body_vrps() {
    sed '1d;$d' "$1" | awk '{ if ($1 == 4 || $1 == 6) print $3, $4, $5, $6; else print }' | LC_ALL=C sort > "$2"
}

# ファイル $1 (届いたもの) と $2 (期待) が同じでなければ、両方を出して FAIL にする。$3 は FAIL の文
same_or_fail() {
    if ! cmp -s "$1" "$2"; then
        info "   届いたもの:"
        sed 's/^/     /' "$1"
        info "   期待:"
        sed 's/^/     /' "$2"
        fail_with_log "$3"
    fi
}

# RTR の問い合わせ。結果は 1 行 1 件でファイル $1 に書く。$2 から後ろは python のコマンドと引数
rtr_query() {
    local out="$1"
    shift
    if ! python3 "${CLIENT}" "$@" > "${out}" 2> "${out}.err"; then
        tail -n 1 "${out}.err" | sed 's/^/   /'
        fail_with_log "RTR の問い合わせに失敗しました（$*）"
    fi
}

# /json-delta (引数があれば ?session=…&serial=… を付ける) を取り、DELTA_LINES に 1 行 1 件で書く。取れなければ空になる
fetch_delta() {
    rm -f "${DELTA_FILE}"
    curl -s --max-time 10 -o "${DELTA_FILE}" "http://127.0.0.1:${HTTP_PORT}/json-delta${1:-}" 2>/dev/null || true
    python3 "${CLIENT}" json-delta "${DELTA_FILE}" > "${DELTA_LINES}" 2>/dev/null || true
}

# 例外ファイルをデータ $1 に書き換え、/json-delta の serial が「最初 + $2」になるまで待つ
change_data() {
    local name="$1" want=$(( SERIAL0 + $2 )) waited=0 now
    write_exceptions "${name}"
    while :; do
        fetch_delta
        now=$(sed -n 's/^serial //p' "${DELTA_LINES}")
        if [ "${now}" = "${want}" ]; then
            break
        fi
        if [ "${waited}" -ge "${SERIAL_WAIT}" ]; then
            fail_with_log "データ ${name} に書き換えて ${SERIAL_WAIT} 秒待っても serial が ${want} になりません（今: '${now}'）"
        fi
        sleep 1
        waited=$(( waited + 1 ))
    done
    info "   データ ${name} に書き換えました（serial=${want}、${waited}秒）"
}

# Serial Query (serial が「最初 + $1」から) に、差分 $2 と End of Data (serial が「最初 + $3」) が返るか
check_delta() {
    local from=$(( SERIAL0 + $1 )) spec="$2" to=$(( SERIAL0 + $3 ))
    local pdus="${WORK_DIR}/pdus-delta.txt" got="${WORK_DIR}/got.txt" want="${WORK_DIR}/want.txt"
    local f_type f_session l_type l_serial
    rtr_query "${pdus}" query-serial "${RTR_PORT}" "${SESSION}" "${from}"
    # 形: 1 行目が Cache Response「3 1 session」、最後の行が End of Data「7 1 session serial」
    read -r f_type _ f_session < <(sed -n '1p' "${pdus}") || true
    read -r l_type _ _ l_serial < <(sed -n '$p' "${pdus}") || true
    if [ "${f_type}" != 3 ] || [ "${l_type}" != 7 ] || [ "${f_session}" != "${SESSION}" ]; then
        info "   届いた PDU (最初の 10 行):"
        sed -n '1,10p' "${pdus}" | sed 's/^/     /'
        fail_with_log "serial=${from} からの Serial Query に、差分 (Cache Response … End of Data、session=${SESSION}) が返りません"
    fi
    body_vrps "${pdus}" "${got}"
    expect_change "${spec}" "${want}"
    same_or_fail "${got}" "${want}" "serial=${from} からの差分が期待と違います"
    if [ "${l_serial}" != "${to}" ]; then
        fail_with_log "差分の End of Data の serial=${l_serial} が ${to} ではありません"
    fi
    local what="空"
    if [ -n "${spec}" ]; then
        what=$(echo "${spec}" | sed 's/+/announce /g; s/-/withdraw /g')
    fi
    pass "serial=${from} からの Serial Query に差分（${what}）と End of Data（serial=${to}）が返りました"
}

# session が「最初 + $2」(65536 で割った余り)、serial が「最初 + $1」の Serial Query に、Cache Reset だけが返るか。$3 は場合の説明
check_cache_reset() {
    local frm=$(( SERIAL0 + $1 )) session=$(( (SESSION + $2) % 65536 )) why="$3"
    local pdus="${WORK_DIR}/pdus-reset.txt"
    rtr_query "${pdus}" query-serial "${RTR_PORT}" "${session}" "${frm}"
    # 期待: 1 行だけで、Cache Reset「8 1」
    if [ "$(wc -l < "${pdus}")" -ne 1 ] || [ "$(sed -n '1p' "${pdus}")" != "8 1" ]; then
        info "   届いた PDU (最初の 10 行):"
        sed -n '1,10p' "${pdus}" | sed 's/^/     /'
        fail_with_log "${why}（session=${session} serial=${frm}）の Serial Query に Cache Reset が返りません"
    fi
    pass "${why}（session=${session} serial=${frm}）の Serial Query に Cache Reset が返りました"
}

# ===== サーバ起動 (データ A) =====
write_exceptions A
info "サーバを起動します（RTR ${RTR_PORT}、HTTP ${HTTP_PORT}、空のリポジトリ + 例外ファイル）"
"${ROUTINATOR_BIN}" --repository-dir "${REPO_DIR}" --disable-rrdp --disable-rsync --exceptions "${EXCEPTIONS}" \
    server --rtr "127.0.0.1:${RTR_PORT}" --http "127.0.0.1:${HTTP_PORT}" --rtr-client-metrics \
    --refresh 10 --history 3 \
    > "${SERVER_LOG}" 2>&1 &
STARTED_PID=$!

WAITED=0
while :; do
    fetch_delta
    if grep -q '^serial ' "${DELTA_LINES}"; then
        break
    fi
    if [ "${WAITED}" -ge "${SERVER_WAIT}" ] || ! kill -0 "${STARTED_PID}" 2>/dev/null; then
        fail_with_log "${SERVER_WAIT} 秒以内に初回の検証が終わりませんでした"
    fi
    sleep 1
    WAITED=$(( WAITED + 1 ))
done

#  1) 全件 (データ A)
info "1) Reset Query に、データ A (P1・P2) の全件が返るかを確認します"
PDUS="${WORK_DIR}/pdus-full.txt"
rtr_query "${PDUS}" query-reset "${RTR_PORT}"
read -r F_TYPE _ < <(sed -n '1p' "${PDUS}") || true
read -r L_TYPE _ L_SESSION L_SERIAL < <(sed -n '$p' "${PDUS}") || true
if [ "${F_TYPE}" != 3 ] || [ "${L_TYPE}" != 7 ]; then
    info "   届いた PDU (最初の 10 行):"
    sed -n '1,10p' "${PDUS}" | sed 's/^/     /'
    fail_with_log "Reset Query に Cache Response と End of Data が返りません"
fi
body_vrps "${PDUS}" "${WORK_DIR}/got.txt"
expect_change "+P1 +P2" "${WORK_DIR}/want.txt"
same_or_fail "${WORK_DIR}/got.txt" "${WORK_DIR}/want.txt" "データ A の全件が期待と違います"
HTTP_SERIAL=$(sed -n 's/^serial //p' "${DELTA_LINES}")
if [ "${L_SERIAL}" != "${HTTP_SERIAL}" ]; then
    fail_with_log "End of Data の serial=${L_SERIAL} と /json-delta の serial=${HTTP_SERIAL} が違います"
fi
# 以降の問い合わせは、この session と serial を基準にする
SESSION="${L_SESSION}"
SERIAL0="${L_SERIAL}"
HTTP_SESSION=$(sed -n 's/^session //p' "${DELTA_LINES}")
pass "データ A の全件（VRP 2 件）を受け取りました（session=${SESSION} serial=${SERIAL0}）"

#  2) Serial Notify (A → B)
info "2) データを A → B に変えたとき (P2 を消して P3 を足す)、接続したままのクライアントに Serial Notify が届くかを確認します"
python3 "${CLIENT}" wait-notify "${RTR_PORT}" "${NOTIFY_READY}" "$(( SERIAL_WAIT + 10 ))" > "${NOTIFY_OUT}" 2>&1 &
NOTIFY_PID=$!
WAITED=0
until [ -e "${NOTIFY_READY}" ]; do
    if [ "${WAITED}" -ge 30 ]; then
        cat "${NOTIFY_OUT}"
        fail "Serial Notify を待つクライアントが接続できませんでした"
    fi
    sleep 1
    WAITED=$(( WAITED + 1 ))
done
change_data B 1
wait "${NOTIFY_PID}" || true
NOTIFY_PID=""
# 期待する最後の行: Serial Notify「0 1 session serial」
WANT_NOTIFY="0 1 ${SESSION} $(( SERIAL0 + 1 ))"
if [ "$(sed -n '$p' "${NOTIFY_OUT}")" != "${WANT_NOTIFY}" ]; then
    info "   届いたもの:"
    sed 's/^/     /' "${NOTIFY_OUT}"
    fail_with_log "Serial Notify（session=${SESSION} serial=$(( SERIAL0 + 1 ))）が届きません"
fi
pass "接続中のクライアントに Serial Notify（serial=$(( SERIAL0 + 1 ))）が届きました"

#  3〜5) 差分
info "3) A からの Serial Query に、A → B の差分が返るかを確認します"
check_delta 0 "-P2 +P3" 1
info "4) 最新の serial からの Serial Query に、空の差分が返るかを確認します"
check_delta 1 "" 1
info "5) /json-delta にも、A からの差分が RTR と同じ形で出るかを確認します"
fetch_delta "?session=${HTTP_SESSION}&serial=${SERIAL0}"
# 期待: 「reset false」「serial 最初+1」と、RTR と同じ差分
grep -E '^(announce|withdraw) ' "${DELTA_LINES}" | LC_ALL=C sort > "${WORK_DIR}/got.txt" || true
expect_change "-P2 +P3" "${WORK_DIR}/want.txt"
HTTP_RESET=$(sed -n 's/^reset //p' "${DELTA_LINES}")
HTTP_SERIAL=$(sed -n 's/^serial //p' "${DELTA_LINES}")
if [ "${HTTP_RESET}" != false ] || [ "${HTTP_SERIAL}" != "$(( SERIAL0 + 1 ))" ]; then
    fail_with_log "/json-delta の差分が RTR と合いません（reset=${HTTP_RESET} serial=${HTTP_SERIAL}。reset=false serial=$(( SERIAL0 + 1 )) のはず）"
fi
same_or_fail "${WORK_DIR}/got.txt" "${WORK_DIR}/want.txt" "/json-delta の差分が RTR と合いません"
pass "/json-delta の差分も RTR と同じでした（reset=false）"

#  6〜8) 複数の差分のまとめと Cache Reset
# 差分は 3 つまで保持 (--history 3)。4 回目の書き換えで A → B の差分が落ちる。
# 0.16.1 は「相手の serial で終わる差分」が残っていないと Cache Reset にするので、
# まとめは C から、Cache Reset は A から確かめる (どちらも保持の数え方に左右されない)
info "6) さらに 3 回書き換えます（B → C: P4 を足す、C → D: P1 を消す、D → E: P2 を足す）"
change_data C 2
change_data D 3
change_data E 4
info "7) C からの Serial Query に、2 つの差分 (C → D → E) をまとめた差分が返るかを確認します"
check_delta 2 "-P1 +P2" 4
info "8) 差分を返せない Serial Query (差分が残っていない A から / 違う session) に、Cache Reset が返るかを確認します"
check_cache_reset 0 0 "差分が残っていない serial から"
check_cache_reset 4 1 "違う session"

# サーバ側の記録 (--rtr-client-metrics)。判定には使わない
STATUS_FILE="${WORK_DIR}/status.json"
if curl -s --max-time 10 -o "${STATUS_FILE}" "http://127.0.0.1:${HTTP_PORT}/api/v1/status"; then
    # /api/v1/status の rtr.clients の 127.0.0.1 の記録を 1 行にする
    METRICS=$(python3 - "${STATUS_FILE}" 2>&1 <<'PY' || true
import json
import sys

# /api/v1/status の形: {"rtr": {"clients": {"127.0.0.1": {"resetQueries": 3, "serialQueries": 5, "serial": 4, ...}}}, ...}
with open(sys.argv[1]) as f:
    status = json.load(f)
clients = status["rtr"]["clients"]
if "127.0.0.1" in clients:
    client = clients["127.0.0.1"]
    print(f"resetQueries={client['resetQueries']} serialQueries={client['serialQueries']} serial={client['serial']}")
else:
    print("記録なし")
PY
)
    info "サーバ側の記録 (127.0.0.1): ${METRICS}"
fi

pass "テスト完了（4.2 RTRプロトコル動作）"
