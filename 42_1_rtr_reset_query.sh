#!/usr/bin/env bash
# 42_1_rtr_reset_query.sh
#
# 4. RTRプロトコル機能 → 4.2 RTRプロトコル動作 → 4.2.1 全件の送信 (Reset Query)
#   Reset Query に対して、検証済みのデータを全件、RTR の版 (v0・v1・v2) ごとに正しい形で送るかを検証する。
#   rsync のキャッシュ (実データ) に、ローカル例外ファイル (--exceptions) で値の分かっている目印を足し、
#   目印がその値で届くか、件数が /json-delta と一致するか、版ごとに送ってよいものだけを送るかを見る。
#   あわせて、目印のほかに実データ (VRP、v2 では ASPA) が 1 件以上届くかを見る
#   (サーバで実データが載らず目印だけが届く壊れ方を、件数の一致では見分けられないため)。
#
#   サーバは必ず本スクリプトが起動する (常駐のデーモンではデータを制御できないため)。
#   REPOSITORY_DIR に rsync のキャッシュ (21_1 の成果物) を渡す。
#

set -euo pipefail

# ===== 環境変数 =====
: "${ROUTINATOR_BIN:=routinator}"
: "${REPOSITORY_DIR:=}"
: "${RTR_PORT:=3330}"
: "${HTTP_PORT:=8330}"
: "${SERVER_WAIT:=60}"
: "${DATA_WAIT:=180}"
# End of Data で送られるかを見るため、retry と expire は既定 (600 / 7200) と違う値にする
: "${RTR_RETRY:=900}"
: "${RTR_EXPIRE:=5400}"

# ===== 表示用ヘルパ =====
pass() { printf '\e[32m[PASS]\e[0m %s\n' "$*"; }
fail() { printf '\e[31m[FAIL]\e[0m %s\n' "$*"; exit 1; }
info() { printf '\e[36m[INFO]\e[0m %s\n' "$*"; }

# ===== クリーンアップ =====
WORK_DIR=$(mktemp -d)
EXCEPTIONS="${WORK_DIR}/exceptions.json"
DELTA_FILE="${WORK_DIR}/json-delta.json"
DELTA_LINES="${WORK_DIR}/json-delta.txt"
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

# サーバログ (末尾 10 行) を出してから FAIL にする
fail_with_log() {
    info "サーバログ (末尾10行):"
    tail -n 10 "${SERVER_LOG}" | awk '{print "   [LOG] " $0}'
    fail "$@"
}

info "テスト開始（4.2 RTRプロトコル動作）: Reset Queryに、検証済みのデータを全件、RTRの版（v0、v1、v2）ごとに正しい形で送るか（件数、例外ファイルで足した目印、版ごとに送らない種類、End of Dataの時間の値、最初の検証の前と未対応の版へのError Report）"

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

# ===== RTR で問い合わせ、届いた PDU や /json-delta を 1 行 1 件のテキストに変える (python3) =====
# 出すテキストの形:
#   query (その版の Reset Query を送る): 届いた PDU を 1 行 1 件。1 列目が種類、2 列目が版。例:
#     3 1 61234                                  … Cache Response (session)
#     4 1 announce 192.0.2.0/24 24 64496         … IPv4 の VRP (announce か withdraw、prefix、maxLength、AS 番号)
#     6 1 announce 2001:db8::/32 48 64496        … IPv6 の VRP
#     9 1 announce 3D7C...508E 64496             … router key (SKI、AS 番号)
#     11 2 announce 64496 64497,64498            … ASPA (customer、provider)
#     7 1 61234 0 24 3600 900 5400               … End of Data (session、serial、PDU の長さ、v1 以降は refresh・retry・expire)
#     10 1 2                                     … Error Report (エラーの番号)
#     途中で接続が切れたら、最後に「closed」
#   json-delta: /json-delta の serial と、announced の 1 件ごとの種類。読めなければ何も出さない。例:
#     serial 0
#     announced routeOrigin
#     announced routerKey
#     announced aspa
cat > "${CLIENT}" <<'PY'
import ipaddress
import json
import socket
import sys

# RTR の PDU の形 (RFC 8210、版 2 は draft-ietf-sidrops-8210bis)。先頭 8 バイトはどの種類でも同じ
#   1 バイト目     版 (0・1・2)
#   2 バイト目     種類 (3 = Cache Response、4 = IPv4 の VRP、6 = IPv6 の VRP、7 = End of Data、
#                        8 = Cache Reset、9 = router key、10 = Error Report、11 = ASPA)
#   3〜4 バイト目  種類ごとの値 (Cache Response と End of Data なら session、Error Report ならエラーの番号、
#                  router key と ASPA なら 3 バイト目が flags)
#   5〜8 バイト目  PDU 全体の長さ (バイト)
# 種類ごとの残り:
#   IPv4 の VRP   9 バイト目 flags、10 バイト目 prefix 長、11 バイト目 maxLength、13〜16 バイト目 アドレス、17〜20 バイト目 AS 番号
#   IPv6 の VRP   9〜11 バイト目は IPv4 と同じ、13〜28 バイト目 アドレス、29〜32 バイト目 AS 番号
#   router key    9〜28 バイト目 SKI、29〜32 バイト目 AS 番号
#   ASPA          9〜12 バイト目 customer の AS 番号、13 バイト目から後ろが 4 バイトずつ provider の AS 番号
#   End of Data   9〜12 バイト目 serial。v1 以降は続けて refresh・retry・expire (4 バイトずつ)
# flags の最下位ビットが 1 なら announce、0 なら withdraw
TYPE_CACHE_RESPONSE = 3
TYPE_IPV4 = 4
TYPE_IPV6 = 6
TYPE_END_OF_DATA = 7
TYPE_CACHE_RESET = 8
TYPE_ROUTER_KEY = 9
TYPE_ERROR_REPORT = 10
TYPE_ASPA = 11


def number(raw, start, end):
    """raw の start から end の手前までのバイトを、符号なしの整数として読む"""
    return int.from_bytes(raw[start:end], "big")


def flag_word(flags):
    if flags & 1:
        return "announce"
    return "withdraw"


def cmd_query(port, version):
    """Reset Query を送り、応答の終わり (End of Data / Cache Reset / Error Report) までの PDU を 1 行ずつ出す。
       終わりの PDU が来る前にサーバが接続を閉じたら、最後に「closed」と出す"""
    # Reset Query: 版、種類 2、値 0、長さ 8
    reset_query = bytes([version, 2, 0, 0, 0, 0, 0, 8])
    sock = socket.create_connection(("127.0.0.1", port), timeout=30)
    # 全件の応答は数十 MB になる。makefile で受け取りを溜めておき、PDU ごとに必要なバイト数だけ読む
    reader = sock.makefile("rb")
    try:
        sock.sendall(reset_query)
        while True:
            header = reader.read(8)
            if len(header) < 8:
                print("closed")
                return
            length = number(header, 4, 8)
            raw = header + reader.read(length - 8)

            # PDU 1 つを 1 行のテキストにする (形はヒアドキュメントの直前のコメント)
            version = raw[0]
            pdu_type = raw[1]
            header_value = number(raw, 2, 4)
            if pdu_type == TYPE_CACHE_RESPONSE:
                line = f"{pdu_type} {version} {header_value}"
            elif pdu_type == TYPE_IPV4:
                address = ipaddress.IPv4Address(raw[12:16])
                line = f"{pdu_type} {version} {flag_word(raw[8])} {address}/{raw[9]} {raw[10]} {number(raw, 16, 20)}"
            elif pdu_type == TYPE_IPV6:
                address = ipaddress.IPv6Address(raw[12:28])
                line = f"{pdu_type} {version} {flag_word(raw[8])} {address}/{raw[9]} {raw[10]} {number(raw, 28, 32)}"
            elif pdu_type == TYPE_ROUTER_KEY:
                ski = raw[8:28].hex().upper()
                line = f"{pdu_type} {version} {flag_word(raw[2])} {ski} {number(raw, 28, 32)}"
            elif pdu_type == TYPE_ASPA:
                providers = []
                for i in range(12, len(raw), 4):
                    providers.append(str(number(raw, i, i + 4)))
                line = f"{pdu_type} {version} {flag_word(raw[2])} {number(raw, 8, 12)} {','.join(providers)}"
            elif pdu_type == TYPE_END_OF_DATA:
                line = f"{pdu_type} {version} {header_value} {number(raw, 8, 12)} {len(raw)}"
                if len(raw) >= 24:
                    line = line + f" {number(raw, 12, 16)} {number(raw, 16, 20)} {number(raw, 20, 24)}"
            elif pdu_type == TYPE_ERROR_REPORT:
                line = f"{pdu_type} {version} {header_value}"
            else:
                line = f"{pdu_type} {version}"
            print(line)

            if pdu_type in (TYPE_END_OF_DATA, TYPE_CACHE_RESET, TYPE_ERROR_REPORT):
                return
    finally:
        reader.close()
        sock.close()


def cmd_json_delta(path):
    """/json-delta の serial と、announced の 1 件ごとの種類を出す。読めないときは何も出さない
       /json-delta の形: {"reset": true, "session": "1795951748", "serial": 0,
                          "announced": [{"type": "routeOrigin", "asn": "AS13335", "prefix": "1.0.0.0/24", "maxLength": 24},
                                        {"type": "routerKey", ...}, {"type": "aspa", ...}],
                          "withdrawn": []}"""
    try:
        with open(path) as f:
            delta = json.load(f)
    except Exception:
        return
    print(f"serial {delta['serial']}")
    for item in delta["announced"]:
        print(f"announced {item['type']}")


# 1 つ目の引数で、するコマンドを選ぶ (query か json-delta)
command = sys.argv[1]
if command == "query":
    cmd_query(int(sys.argv[2]), int(sys.argv[3]))
elif command == "json-delta":
    cmd_json_delta(sys.argv[2])
else:
    print(f"知らないコマンドです: {command}")
    sys.exit(1)
PY

# 版 $1 の Reset Query を送り、届いた PDU を 1 行 1 件でファイル $2 に書く (形は python の直前のコメント)
rtr_query() {
    local ver="$1" out="$2"
    if ! python3 "${CLIENT}" query "${RTR_PORT}" "${ver}" > "${out}" 2> "${out}.err"; then
        tail -n 1 "${out}.err" | sed 's/^/   /'
        fail_with_log "v${ver} の Reset Query に失敗しました"
    fi
}

# ファイル $1 の最初の 5 行を字下げして出す (FAIL の材料)
show_head() {
    sed -n '1,5p' "$1" | sed 's/^/     /'
}

# ===== 版による違い =====
# 0.15 系は ASPA と BGPsec が既定で無効で、例外ファイルで ASPA を足せない (SLURM の版 2 の読み込みは 0.16 から)
ROUTINATOR_HELP="$("${ROUTINATOR_BIN}" --help 2>&1 || true)"
case "${ROUTINATOR_HELP}" in
    *--enable-aspa*)
        GLOBAL_OPTS=(--enable-aspa --enable-bgpsec)
        SLURM_ASPA=no
        ;;
    *)
        GLOBAL_OPTS=()
        SLURM_ASPA=yes
        ;;
esac

# ===== ローカル例外ファイル (目印) =====
# 目印の値。下の例外ファイルと、届いた PDU の行 (python の出す形) の両方で使う
MARK_ASN=64496
MARK_V4_PREFIX="192.0.2.0/24"
MARK_V4_MAXLEN=24
MARK_V6_PREFIX="2001:db8::/32"
MARK_V6_MAXLEN=48
# router key の SKI。例外ファイルには base64url (PXwfTLC2lvU-REATzHC0myozUI4) で書き、RTR では 20 バイトの 16 進で届く
MARK_RK_SKI_B64="PXwfTLC2lvU-REATzHC0myozUI4"
MARK_RK_SKI_HEX="3D7C1F4CB0B696F53E444013CC70B49B2A33508E"
MARK_ASPA_PROVIDERS="64497,64498"

if [ "${SLURM_ASPA}" = yes ]; then
    SLURM_HEAD='"slurmVersion": 2'
    ASPA_FILTERS=', "aspaFilters": []'
    ASPA_ASSERTIONS=", \"aspaAssertions\": [{\"customerAsn\": ${MARK_ASN}, \"providerAsns\": [${MARK_ASPA_PROVIDERS}]}]"
else
    SLURM_HEAD='"slurmVersion": 1'
    ASPA_FILTERS=''
    ASPA_ASSERTIONS=''
    info "この版は例外ファイルで ASPA を足せないため、ASPA は件数の一致と、実データの ASPA が届くことだけを見ます"
fi
cat > "${EXCEPTIONS}" <<EOF
{
  ${SLURM_HEAD},
  "validationOutputFilters": {"prefixFilters": [], "bgpsecFilters": []${ASPA_FILTERS}},
  "locallyAddedAssertions": {
    "prefixAssertions": [
      {"asn": ${MARK_ASN}, "prefix": "${MARK_V4_PREFIX}", "maxPrefixLength": ${MARK_V4_MAXLEN}},
      {"asn": ${MARK_ASN}, "prefix": "${MARK_V6_PREFIX}", "maxPrefixLength": ${MARK_V6_MAXLEN}}
    ],
    "bgpsecAssertions": [
      {"asn": ${MARK_ASN}, "SKI": "${MARK_RK_SKI_B64}",
       "routerPublicKey": "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEyg-2HFG_tdYF1fsdp6LZRDsB2LgY8-0aA0ZkWa8zDYNjoaDVL5vGZvomvf0fhndq1RFk6FcEIBfPwHHeHgfVyQ"}
    ]${ASPA_ASSERTIONS}
  }
}
EOF

# ===== 版ごとの全件の判定 =====
# 版 $1 の Reset Query を送り、/json-delta (DELTA_LINES) と比べる
check_full() {
    local ver="$1"
    local pdus="${WORK_DIR}/pdus-v${ver}.txt" body="${WORK_DIR}/body-v${ver}.txt" bad="${WORK_DIR}/bad-v${ver}.txt"
    rtr_query "${ver}" "${pdus}"

    # 形: 1 行目が Cache Response「3 版 session」、最後の行が End of Data「7 版 session serial 長さ [refresh retry expire]」
    local f_type f_session l_type l_session l_serial l_len l_refresh l_retry l_expire
    read -r f_type _ f_session < <(sed -n '1p' "${pdus}") || true
    read -r l_type _ l_session l_serial l_len l_refresh l_retry l_expire < <(sed -n '$p' "${pdus}") || true
    if [ "${f_type}" != 3 ] || [ "${l_type}" != 7 ]; then
        info "   応答の最初の行: $(sed -n '1p' "${pdus}") / 最後の行: $(sed -n '$p' "${pdus}")"
        fail_with_log "v${ver}: Cache Response で始まり End of Data で終わる形になっていません"
    fi
    if [ "${f_session}" != "${l_session}" ]; then
        fail_with_log "v${ver}: session が Cache Response (${f_session}) と End of Data (${l_session}) で違います"
    fi

    # どの PDU も、問い合わせた版で返っているか (2 列目が版)
    awk -v ver="${ver}" '$2 != ver' "${pdus}" > "${bad}"
    if [ -s "${bad}" ]; then
        show_head "${bad}"
        fail_with_log "v${ver}: 版が ${ver} でない PDU が $(wc -l < "${bad}") 個あります"
    fi

    # 最初と最後の行を除いた中身。その版で送ってよい種類だけか (v0 は VRP、v1 は router key も、v2 は ASPA も)
    sed '1d;$d' "${pdus}" > "${body}"
    local allowed
    case "${ver}" in
        0) allowed='4|6' ;;
        1) allowed='4|6|9' ;;
        *) allowed='4|6|9|11' ;;
    esac
    grep -v -E "^(${allowed}) " "${body}" > "${bad}" || true
    if [ -s "${bad}" ]; then
        show_head "${bad}"
        fail_with_log "v${ver}: v${ver} で送ってはいけない種類の PDU が $(wc -l < "${bad}") 個あります"
    fi
    # 全件の応答は announce だけのはず (3 列目)
    awk '$3 != "announce"' "${body}" > "${bad}"
    if [ -s "${bad}" ]; then
        show_head "${bad}"
        fail_with_log "v${ver}: 全件の応答に announce でない PDU が $(wc -l < "${bad}") 個あります"
    fi

    # 件数が /json-delta と合うか。v0 は router key を、v0・v1 は ASPA を送らないので、期待は 0 件
    local got_vrp got_rk got_aspa want_vrp want_rk want_aspa expect_rk expect_aspa delta_serial
    got_vrp=$(grep -c -E '^(4|6) ' "${body}" || true)
    got_rk=$(grep -c '^9 ' "${body}" || true)
    got_aspa=$(grep -c '^11 ' "${body}" || true)
    want_vrp=$(grep -c -x 'announced routeOrigin' "${DELTA_LINES}" || true)
    want_rk=$(grep -c -x 'announced routerKey' "${DELTA_LINES}" || true)
    want_aspa=$(grep -c -x 'announced aspa' "${DELTA_LINES}" || true)
    expect_rk="${want_rk}"
    expect_aspa="${want_aspa}"
    if [ "${ver}" -lt 1 ]; then
        expect_rk=0
    fi
    if [ "${ver}" -lt 2 ]; then
        expect_aspa=0
    fi
    if [ "${got_vrp}" -ne "${want_vrp}" ] || [ "${got_rk}" -ne "${expect_rk}" ] || [ "${got_aspa}" -ne "${expect_aspa}" ]; then
        info "   RTR で届いた件数: VRP ${got_vrp}・router key ${got_rk}・ASPA ${got_aspa}"
        info "   期待する件数    : VRP ${want_vrp}・router key ${expect_rk}・ASPA ${expect_aspa}（/json-delta は router key ${want_rk}・ASPA ${want_aspa}）"
        fail_with_log "v${ver}: 件数が /json-delta と合いません"
    fi

    delta_serial=$(sed -n 's/^serial //p' "${DELTA_LINES}")
    if [ "${l_serial}" != "${delta_serial}" ]; then
        fail_with_log "v${ver}: End of Data の serial=${l_serial} が /json-delta の serial=${delta_serial} と違います"
    fi

    # End of Data の長さと時間値。v0 は serial だけの 12 バイト、v1 以降は時間値の付いた 24 バイト
    local timing=""
    if [ "${ver}" -eq 0 ]; then
        if [ "${l_len}" != 12 ]; then
            fail_with_log "v0: End of Data の長さが ${l_len} バイトです（v0 は 12 バイト）"
        fi
    else
        if [ "${l_len}" != 24 ]; then
            fail_with_log "v${ver}: End of Data の長さが ${l_len} バイトです（v1 以降は 24 バイト）"
        fi
        # refresh は次のデータが出そうな時刻の目安で、設定値を超えることがある。RFC 8210 の範囲だけを見る
        if [ "${l_refresh}" -lt 1 ] || [ "${l_refresh}" -gt 86400 ] || [ "${l_retry}" != "${RTR_RETRY}" ] || [ "${l_expire}" != "${RTR_EXPIRE}" ]; then
            info "   refresh=${l_refresh} は 1〜86400、retry=${l_retry} は ${RTR_RETRY}、expire=${l_expire} は ${RTR_EXPIRE} のはず"
            fail_with_log "v${ver}: End of Data の時間値が合いません"
        fi
        timing=" refresh=${l_refresh} retry=${l_retry} expire=${l_expire}"
    fi

    # 目印が、例外ファイルに書いた値で届いているか (届いた PDU の行と 1 行まるごと一致する行があるか)
    local marks="VRP"
    if ! grep -q -x -F "4 ${ver} announce ${MARK_V4_PREFIX} ${MARK_V4_MAXLEN} ${MARK_ASN}" "${body}"; then
        fail_with_log "v${ver}: 目印の VRP（${MARK_V4_PREFIX} maxLength ${MARK_V4_MAXLEN} AS${MARK_ASN}）が届いていません"
    fi
    if ! grep -q -x -F "6 ${ver} announce ${MARK_V6_PREFIX} ${MARK_V6_MAXLEN} ${MARK_ASN}" "${body}"; then
        fail_with_log "v${ver}: 目印の VRP（${MARK_V6_PREFIX} maxLength ${MARK_V6_MAXLEN} AS${MARK_ASN}）が届いていません"
    fi
    if [ "${ver}" -ge 1 ]; then
        if ! grep -q -x -F "9 ${ver} announce ${MARK_RK_SKI_HEX} ${MARK_ASN}" "${body}"; then
            fail_with_log "v${ver}: 目印の router key（AS${MARK_ASN}、SKI ${MARK_RK_SKI_HEX}）が届いていません"
        fi
        marks="${marks}・router key"
    fi
    if [ "${ver}" -ge 2 ] && [ "${SLURM_ASPA}" = yes ]; then
        # 目印の customer の ASPA の provider (5 列目) を、小さい順に並べ直してから比べる (届く順は判定に入れない)
        local got_providers
        got_providers=$(awk -v ver="${ver}" -v asn="${MARK_ASN}" '$1 == 11 && $2 == ver && $3 == "announce" && $4 == asn { print $5 }' "${body}" \
            | tr ',' '\n' | LC_ALL=C sort -n | paste -sd ',' -)
        if [ "${got_providers}" != "${MARK_ASPA_PROVIDERS}" ]; then
            grep "^11 ${ver} [a-z]* ${MARK_ASN} " "${body}" > "${bad}" || true
            show_head "${bad}"
            fail_with_log "v2: 目印の ASPA（AS${MARK_ASN} → ${MARK_ASPA_PROVIDERS}）が届いていません"
        fi
        marks="${marks}・ASPA"
    fi

    # 実データが届いているか。件数の一致と目印だけでは、サーバで実データが載らない壊れ方 (目印だけが届く) でも通るため、
    # 目印のほかに実データが 1 件以上あることを見る。目印の数: VRP は 2 件 (IPv4・IPv6)、ASPA は例外ファイルで足せる版だけ 1 件。
    # router key は見ない。実データが数件しかなく、0 件の日もありうるため
    local real_vrp=$(( got_vrp - 2 ))
    if [ "${real_vrp}" -lt 1 ]; then
        fail_with_log "v${ver}: 実データの VRP が届いていません（VRP ${got_vrp} 件のうち、目印の 2 件を除くと ${real_vrp} 件）"
    fi
    if [ "${ver}" -ge 2 ]; then
        local mark_aspa=0
        if [ "${SLURM_ASPA}" = yes ]; then
            mark_aspa=1
        fi
        local real_aspa=$(( got_aspa - mark_aspa ))
        if [ "${real_aspa}" -lt 1 ]; then
            fail_with_log "v2: 実データの ASPA が届いていません（ASPA ${got_aspa} 件のうち、目印の ${mark_aspa} 件を除くと ${real_aspa} 件）"
        fi
    fi

    local counts="VRP ${got_vrp} 件"
    if [ "${ver}" -ge 1 ]; then
        counts="${counts}・router key ${got_rk} 件"
    fi
    if [ "${ver}" -ge 2 ]; then
        counts="${counts}・ASPA ${got_aspa} 件"
    fi
    pass "v${ver}: ${counts}が /json-delta と一致、目印（${marks}）あり、End of Data serial=${l_serial}${timing}（${l_len} バイト）"
}

# ===== サーバ起動 =====
info "サーバを起動します（RTR ${RTR_PORT}、HTTP ${HTTP_PORT}、キャッシュ ${REPOSITORY_DIR}）"
"${ROUTINATOR_BIN}" ${GLOBAL_OPTS[@]+"${GLOBAL_OPTS[@]}"} \
    --repository-dir "${REPOSITORY_DIR}" --disable-rrdp --disable-rsync --exceptions "${EXCEPTIONS}" \
    server --rtr "127.0.0.1:${RTR_PORT}" --http "127.0.0.1:${HTTP_PORT}" --rtr-client-metrics \
    --retry "${RTR_RETRY}" --expire "${RTR_EXPIRE}" \
    > "${SERVER_LOG}" 2>&1 &
STARTED_PID=$!

WAITED=0
until ss -tln 2>/dev/null | grep -q ":${RTR_PORT} "; do
    if [ "${WAITED}" -ge "${SERVER_WAIT}" ] || ! kill -0 "${STARTED_PID}" 2>/dev/null; then
        fail_with_log "RTR ポート ${RTR_PORT} が開きませんでした"
    fi
    sleep 1
    WAITED=$(( WAITED + 1 ))
done

#  1) 初回の検証の前
info "1) 初回の検証の前の Reset Query に、Error Report (No Data Available) が返るか"
NODATA="${WORK_DIR}/pdus-nodata.txt"
rtr_query 1 "${NODATA}"
# 期待する 1 行目: Error Report「10 版 2」(エラーの番号 2 = No Data Available)
read -r N_TYPE _ N_CODE < <(sed -n '1p' "${NODATA}") || true
if [ "${N_TYPE}" != 10 ] || [ "${N_CODE:-}" != 2 ]; then
    show_head "${NODATA}"
    fail_with_log "初回の検証の前なのに Error Report (No Data Available) が返りません"
fi
pass "初回の検証の前は Error Report (No Data Available) が返りました"

# ── データが利用可能になるまで待つ ──
info "データが利用可能になるまで待機します（最大 ${DATA_WAIT} 秒）"
WAITED=0
while :; do
    # 前に取ったファイルを先に消す。消さないと、取れなかったときに前の内容を読んでしまう
    rm -f "${DELTA_FILE}"
    curl -s --max-time 30 -o "${DELTA_FILE}" "http://127.0.0.1:${HTTP_PORT}/json-delta" 2>/dev/null || true
    python3 "${CLIENT}" json-delta "${DELTA_FILE}" > "${DELTA_LINES}" 2>/dev/null || true
    if grep -q '^announced ' "${DELTA_LINES}"; then
        break
    fi
    if [ "${WAITED}" -ge "${DATA_WAIT}" ]; then
        fail_with_log "${DATA_WAIT} 秒待っても /json-delta の announced が空のままです"
    fi
    sleep 5
    WAITED=$(( WAITED + 5 ))
done
info "   データが利用可能になりました（${WAITED}秒）"

#  2〜4) 版ごとの全件
info "2) v1 の Reset Query に、全件が v1 の形で届くか"
check_full 1
info "3) v0 の Reset Query に、全件が v0 の形で届くか（router key と ASPA は送らない）"
check_full 0
info "4) v2 の Reset Query に、全件が v2 の形で届くか（ASPA も送る）"
check_full 2

#  5) 未対応の版
info "5) 未対応の版 (v3) の Reset Query に、Error Report (Unsupported Protocol Version) が返るか"
BADVER="${WORK_DIR}/pdus-badver.txt"
rtr_query 3 "${BADVER}"
# 期待する 1 行目: Error Report「10 版 4」(エラーの番号 4 = Unsupported Protocol Version。版はサーバが選ぶ)
read -r B_TYPE B_VER B_CODE < <(sed -n '1p' "${BADVER}") || true
if [ "${B_TYPE}" != 10 ] || [ "${B_CODE:-}" != 4 ]; then
    show_head "${BADVER}"
    fail_with_log "未対応の版 (v3) に Error Report (Unsupported Protocol Version) が返りません"
fi
pass "未対応の版 (v3) には Error Report (Unsupported Protocol Version) が v${B_VER} で返りました"

# サーバ側の記録 (--rtr-client-metrics)。判定には使わない
STATUS_FILE="${WORK_DIR}/status.json"
if curl -s --max-time 10 -o "${STATUS_FILE}" "http://127.0.0.1:${HTTP_PORT}/api/v1/status"; then
    # /api/v1/status の rtr.clients の 127.0.0.1 の記録を 1 行にする
    METRICS=$(python3 - "${STATUS_FILE}" 2>&1 <<'PY' || true
import json
import sys

# /api/v1/status の形: {"rtr": {"clients": {"127.0.0.1": {"resetQueries": 4, "serialQueries": 0, "written": 123, ...}}}, ...}
with open(sys.argv[1]) as f:
    status = json.load(f)
clients = status["rtr"]["clients"]
if "127.0.0.1" in clients:
    client = clients["127.0.0.1"]
    print(f"resetQueries={client['resetQueries']} serialQueries={client['serialQueries']} written={client['written']} bytes")
else:
    print("記録なし")
PY
)
    info "サーバ側の記録 (127.0.0.1): ${METRICS}"
fi

pass "テスト完了（4.2 RTRプロトコル動作）"
