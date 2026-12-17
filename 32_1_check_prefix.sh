#!/usr/bin/env bash
# 32_1_check_prefix.sh
#
# 3. VRP出力形式 → 3.2 VRPデータの正確性 → プレフィックス情報の正確性確認
#   キャッシュだけで VRP を出力し (csvext。行ごとに元の ROA の URI が付く)、
#   出力の prefix と maxLength が、元の ROA ファイルに書かれた値と過不足なく一致するかを検証する。
#   正解は rsync で取った生の ROA ファイルから読む。Routinator 独自の形式 (stored/) は版で変わりうるので読まない。
#

set -euo pipefail

# ===== 環境変数 =====
: "${ROUTINATOR_BIN:=routinator}"
: "${EXISTING_CACHE_DIR:=./routinator-rsync-cache}"
: "${RPKI_LOG_FILE:=./32_1_check_prefix.log}"
: "${VRP_FILE:=./32_1_vrps.csv}"

# ===== 表示用ヘルパ =====
pass() { printf '\e[32m[PASS]\e[0m %s\n' "$*"; }
fail() { printf '\e[31m[FAIL]\e[0m %s\n' "$*"; exit 1; }
info() { printf '\e[36m[INFO]\e[0m %s\n' "$*"; }

# ===== クリーンアップ =====
WORK_DIR=$(mktemp -d)
trap 'rm -rf "${WORK_DIR}"' EXIT

info "テスト開始（3.2 VRPデータの正確性）: 出力に出てきたROAごとに、出力のprefixとmaxLengthが、そのROAに書かれた値と過不足なく一致するか（照合した行に、IPv6の行と、maxLengthがprefix長より長い行が含まれるか）"

command -v "${ROUTINATOR_BIN}" >/dev/null 2>&1 || fail "Routinator の実行ファイルが見つかりません（ROUTINATOR_BIN='${ROUTINATOR_BIN}'）"
command -v python3 >/dev/null 2>&1 || fail "python3 が見つかりません"
[ -d "${EXISTING_CACHE_DIR}/rsync" ] || fail "キャッシュが見つかりません: ${EXISTING_CACHE_DIR}/rsync"

info "1) キャッシュだけで VRP を出力します（csvext。行ごとに元の ROA の URI が付く）"
set +e
"${ROUTINATOR_BIN}" \
    --repository-dir "${EXISTING_CACHE_DIR}" \
    --disable-rrdp \
    --disable-rsync \
    vrps \
    --format csvext \
    --output "${VRP_FILE}" \
    > "${RPKI_LOG_FILE}" 2>&1
RC=$?
set -e
if [ "${RC}" -ne 0 ]; then
    sed 's/^/   /' "${RPKI_LOG_FILE}"
    fail "Routinator の実行が失敗しました（RC=${RC}）"
fi

# csvext の形 (1 行目は見出し):
#   URI,ASN,IP Prefix,Max Length,Not Before,Not After
#   rsync://rpki.example.net/repo/a.roa,AS13335,1.1.1.0/24,24,2026-11-01 00:00:00,2026-12-01 00:00:00
HEADER=$(sed -n '1p' "${VRP_FILE}")
case "${HEADER}" in
    "URI,ASN,IP Prefix,Max Length,"*) ;;
    *) fail "csvext の見出しが想定と違います: ${HEADER}" ;;
esac

# 出力の各行を「URI AS番号 prefix maxLength」の形にする (AS番号の AS は外す)。例:
#   rsync://rpki.example.net/repo/a.roa 13335 1.1.1.0/24 24
OUT_ROWS="${WORK_DIR}/out-rows.txt"
awk -F, 'NR > 1 { sub(/^AS/, "", $2); print $1, $2, $3, $4 }' "${VRP_FILE}" > "${OUT_ROWS}"
ROW_COUNT=$(wc -l < "${OUT_ROWS}")
if [ "${ROW_COUNT}" -eq 0 ]; then
    fail "VRP が 1 行も出力されていません"
fi

# 元の ROA の URI が rsync:// でない行があれば、照合する ROA ファイルが無い
NOT_RSYNC="${WORK_DIR}/not-rsync.txt"
grep -v '^rsync://' "${OUT_ROWS}" > "${NOT_RSYNC}" || true
if [ -s "${NOT_RSYNC}" ]; then
    sed -n '1,5p' "${NOT_RSYNC}" | sed 's/^/   元の ROA の URI が rsync:\/\/ でない行: /'
    fail "元の ROA の URI が rsync:// でない行が $(wc -l < "${NOT_RSYNC}") 行あります"
fi

# 手元は ja_JP.UTF-8、CI は C で動く。ロケールで sort の並びが変わり、comm に渡す 2 つのファイルの並べ方が
# 食い違うと comm が誤った差を返すので、sort と comm は LC_ALL=C で動かす
URIS="${WORK_DIR}/uris.txt"
cut -d ' ' -f 1 "${OUT_ROWS}" | LC_ALL=C sort -u > "${URIS}"
ROA_COUNT=$(wc -l < "${URIS}")

info "2) 出力に出てきた ROA ${ROA_COUNT} 個が、キャッシュの ROA ファイルとして読めるか"
# 下の python は、URI の一覧の ROA ファイルを読み、ROA に書かれた VRP を 1 行 1 件で出す。
# 出す行の形 (出力の各行と同じ並び):
#   rsync://rpki.example.net/repo/a.roa 13335 1.1.1.0/24 24
# ROA ファイルが無い・読めないときは、その ROA について 1 行だけ「URI 読めない 理由」を出す
ROA_ROWS="${WORK_DIR}/roa-rows.txt"
if ! python3 - "${URIS}" "${EXISTING_CACHE_DIR}/rsync" > "${ROA_ROWS}" 2> "${WORK_DIR}/python.err" <<'PY'
import ipaddress
import sys

uri_list_path = sys.argv[1]
rsync_dir = sys.argv[2]

# ROA の eContentType (1.2.840.113549.1.9.16.1.24) を DER にしたバイト列
ROA_OID = bytes.fromhex("2a864886f70d0109100118")
TAG_SEQUENCE = 0x30
TAG_CONTEXT_0 = 0xa0


def read_tlv(data, pos):
    """data の pos の位置から DER の TLV を 1 つ読み、(タグ, 値のバイト列, 次の TLV の位置) を返す"""
    tag = data[pos]
    length = data[pos + 1]
    pos = pos + 2
    # 長さの 1 バイト目の最上位ビットが立っていたら、下の 7 ビットが「長さを表すバイト数」
    if length & 0x80:
        length_bytes = length & 0x7f
        length = int.from_bytes(data[pos:pos + length_bytes], "big")
        pos = pos + length_bytes
    value = data[pos:pos + length]
    return tag, value, pos + length


def read_children(value):
    """SEQUENCE などの値を、中に並んだ TLV の (タグ, 値) のリストにする"""
    children = []
    pos = 0
    while pos < len(value):
        tag, child, pos = read_tlv(value, pos)
        children.append((tag, child))
    return children


def child_value(value, index):
    """SEQUENCE などの値の、index 番目 (0 始まり) の TLV の値を返す"""
    children = read_children(value)
    return children[index][1]


# ROA ファイルの形は RFC 6488 (署名付きオブジェクト) と RFC 6482 (ROA):
#   ContentInfo ::= SEQUENCE { contentType, content [0] SignedData }
#   SignedData ::= SEQUENCE { version, digestAlgorithms, encapContentInfo, certificates [0], signerInfos }
#   EncapsulatedContentInfo ::= SEQUENCE { eContentType, eContent [0] OCTET STRING }
#   OCTET STRING の中身が RouteOriginAttestation ::= SEQUENCE { version [0] (省略可), asID, ipAddrBlocks }
#   ipAddrBlocks ::= SEQUENCE OF { addressFamily (0001 = IPv4、0002 = IPv6), addresses SEQUENCE OF ROAIPAddress }
#   ROAIPAddress ::= SEQUENCE { address BIT STRING, maxLength (省略可。省略時は prefix 長) }
with open(uri_list_path) as f:
    uris = f.read().split()
for uri in uris:
    path = rsync_dir + "/" + uri[len("rsync://"):]
    # その ROA に書かれた VRP の行。読み終えてから出す (途中で読めなくなったら「読めない」の 1 行だけにするため)
    lines = []
    try:
        with open(path, "rb") as f:
            der = f.read()
        _, content_info, _ = read_tlv(der, 0)
        content = child_value(content_info, 1)
        signed_data = child_value(content, 0)

        # SignedData の中で SEQUENCE なのは encapContentInfo だけ
        encap = None
        for tag, value in read_children(signed_data):
            if tag == TAG_SEQUENCE:
                encap = value
                break
        if encap is None:
            raise ValueError("encapContentInfo がありません")
        if child_value(encap, 0) != ROA_OID:
            raise ValueError("eContentType が ROA ではありません")
        econtent = child_value(encap, 1)
        octet_string = child_value(econtent, 0)
        roa = child_value(octet_string, 0)

        fields = read_children(roa)
        if fields[0][0] == TAG_CONTEXT_0:
            fields = fields[1:]
        asn = int.from_bytes(fields[0][1], "big")

        for _, family in read_children(fields[1][1]):
            afi = child_value(family, 0)
            addresses = child_value(family, 1)
            if afi[:2] == b"\x00\x01":
                address_bytes = 4
            else:
                address_bytes = 16
            for _, entry in read_children(addresses):
                parts = read_children(entry)
                # BIT STRING の 1 バイト目は、最後のバイトの使わないビット数
                bit_string = parts[0][1]
                prefix_len = (len(bit_string) - 1) * 8 - bit_string[0]
                address = int.from_bytes(bit_string[1:].ljust(address_bytes, b"\0"), "big")
                prefix = str(ipaddress.ip_network((address, prefix_len)))
                if len(parts) > 1:
                    max_len = int.from_bytes(parts[1][1], "big")
                else:
                    max_len = prefix_len
                lines.append(f"{uri} {asn} {prefix} {max_len}")
    except Exception as e:
        print(f"{uri} 読めない {type(e).__name__}: {e}")
        continue
    for line in lines:
        print(line)
PY
then
    tail -n 1 "${WORK_DIR}/python.err" | sed 's/^/   /'
    fail "ROA ファイルを読む途中で python が止まりました"
fi

UNREADABLE="${WORK_DIR}/unreadable.txt"
grep ' 読めない ' "${ROA_ROWS}" > "${UNREADABLE}" || true
if [ -s "${UNREADABLE}" ]; then
    sed -n '1,5p' "${UNREADABLE}" | sed 's/^/   /'
    fail "読めない ROA ファイルが $(wc -l < "${UNREADABLE}") 個あります（出力に出てきた ROA ${ROA_COUNT} 個のうち）"
fi

info "3) 出力の prefix と maxLength が、ROA の値と過不足なく一致するか"
# 出力にあって ROA に無いもの: 「URI prefix maxLength」で比べる (その行の元の ROA に、その prefix と maxLength が書かれているか)
awk '{ print $1, $3, $4 }' "${OUT_ROWS}" | LC_ALL=C sort -u > "${WORK_DIR}/out-upm.txt"
awk '{ print $1, $3, $4 }' "${ROA_ROWS}" | LC_ALL=C sort -u > "${WORK_DIR}/roa-upm.txt"
EXTRA="${WORK_DIR}/extra.txt"
LC_ALL=C comm -23 "${WORK_DIR}/out-upm.txt" "${WORK_DIR}/roa-upm.txt" > "${EXTRA}"

# ROA にあって出力に無いもの: 「AS番号 prefix maxLength」で、出力の全体と比べる。
# 同じ VRP が複数の ROA から来ると、csvext は URI を 1 つしか出さないので、URI ごとには比べない。
# AS 番号も含めて比べるので、prefix と maxLength が合っていて AS 番号だけが違う行も、ここで欠けとして出る
# (AS 番号そのものの照合は 32_2 で行う)
awk '{ print $2, $3, $4 }' "${OUT_ROWS}" | LC_ALL=C sort -u > "${WORK_DIR}/out-apm.txt"
awk '{ print $2, $3, $4 }' "${ROA_ROWS}" | LC_ALL=C sort -u > "${WORK_DIR}/roa-apm.txt"
MISSING="${WORK_DIR}/missing.txt"
LC_ALL=C comm -13 "${WORK_DIR}/out-apm.txt" "${WORK_DIR}/roa-apm.txt" > "${MISSING}"

if [ -s "${EXTRA}" ] || [ -s "${MISSING}" ]; then
    if [ -s "${EXTRA}" ]; then
        info "   元の ROA に無い出力 (URI prefix maxLength) が $(wc -l < "${EXTRA}") 件。最初の 10 件:"
        sed -n '1,10p' "${EXTRA}" | sed 's/^/     /'
    fi
    if [ -s "${MISSING}" ]; then
        info "   出力に無い ROA の値 (AS番号 prefix maxLength) が $(wc -l < "${MISSING}") 件。最初の 10 件:"
        sed -n '1,10p' "${MISSING}" | sed 's/^/     /'
    fi
    fail "出力の VRP が、元の ROA の値と過不足なく一致しません"
fi

# 照合した行に、次のものが含まれているか (無ければ、その処理を照合できていない)
#   IPv6 の行 (prefix に : が入る)、maxLength が prefix 長より大きい行
V6_ROW=$(awk '$3 ~ /:/ { print; exit }' "${OUT_ROWS}")
LONGER_ROW=$(awk '{ split($3, p, "/"); if ($4 > p[2]) { print; exit } }' "${OUT_ROWS}")
if [ -z "${V6_ROW}" ]; then
    fail "照合した行に IPv6 の行がありません（IPv6 の処理を照合できていない）"
fi
if [ -z "${LONGER_ROW}" ]; then
    fail "照合した行に、maxLength が prefix 長より大きい行がありません（その処理を照合できていない）"
fi

pass "出力に出てきた ROA ${ROA_COUNT} 個すべてで、prefix と maxLength が ROA の値と過不足なく一致しました（VRP ${ROW_COUNT} 行）"
# 根拠のサンプル (よく知られた prefix と、IPv6・maxLength が長い行を 1 行ずつ)。形は「prefix-maxLength  ← URI」
{
    grep -m 1 -F ' 1.1.1.0/24 ' "${OUT_ROWS}" || true
    grep -m 1 -F ' 8.8.8.0/24 ' "${OUT_ROWS}" || true
    printf '%s\n%s\n' "${V6_ROW}" "${LONGER_ROW}"
} | awk '{ print "   " $3 "-" $4 "  ← " $1 }'

pass "テスト完了（3.2 VRPデータの正確性）"
