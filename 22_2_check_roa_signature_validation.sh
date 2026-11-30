#!/usr/bin/env bash
# 22_2_check_roa_signature_validation.sh
#
# 2. データ取得と検証機能 → 2.2 データ検証 → ROA の確認
#   Routinator のキャッシュ (stored/ の .mft) には、マニフェスト・CRL と、マニフェストに載っている
#   オブジェクト (ROA・CA 証明書など) が 1 ファイルにまとめて入っている (Routinator 独自の形式。
#   https://github.com/NLnetLabs/routinator/blob/main/src/store.rs)。
#   キャッシュに ROA (.roa) が入っていること、無作為に選んだ .mft の .roa がどれも
#   ROA の署名付きオブジェクト (eContentType が ROA の OID) であることを確かめる。署名そのものは検証しない。
#

set -euo pipefail

# ===== 環境変数 =====
: "${EXISTING_CACHE_DIR:=./routinator-rsync-cache}"

# ===== 定数 =====
# ROA の eContentType (1.2.840.113549.1.9.16.1.24) を DER にした値 (タグ 06 と長さ 0b を除いた 11 バイト)
ROA_OID_HEX="2a864886f70d0109100118"

# ===== 表示用ヘルパ =====
pass() { printf '\e[32m[PASS]\e[0m %s\n' "$*"; }
fail() { printf '\e[31m[FAIL]\e[0m %s\n' "$*"; exit 1; }
info() { printf '\e[36m[INFO]\e[0m %s\n' "$*"; }

# ===== クリーンアップ =====
WORK_DIR=$(mktemp -d)
trap 'rm -rf "${WORK_DIR}"' EXIT

info "テスト開始（2.2 データ検証）: キャッシュ (stored/ の .mft) に ROA (.roa) が入っていて、無作為に選んだ .mft の .roa がどれも ROA の署名付きオブジェクト (eContentType が 1.2.840.113549.1.9.16.1.24) か"

command -v python3 >/dev/null 2>&1 || fail "python3 が見つかりません"
STORED_DIR="${EXISTING_CACHE_DIR}/stored"
[ -d "${STORED_DIR}" ] || fail "stored/ ディレクトリが見つかりません: ${STORED_DIR}"

info "1) キャッシュの .mft に ROA (.roa) が入っているか"
# 下の python は、stored/ の .mft をすべて読み、中に入っている .roa を 1 行 1 件で出す。
# 出す行の形は「.mft のパス  .roa の URI  eContentType を 16 進にしたもの」:
#   ./routinator-rsync-cache/stored/rsync/rpki.example.net/repo/a.mft rsync://rpki.example.net/repo/b.roa 2a864886f70d0109100118
# .roa の中身を DER として読めないときは、3 列目を「読めない」にする。
# 取得に一度も成功していない point の .mft (中身が無い) は飛ばす
ROA_ROWS="${WORK_DIR}/roa-rows.txt"
if ! python3 - "${STORED_DIR}" > "${ROA_ROWS}" 2> "${WORK_DIR}/python.err" <<'PY'
import os
import sys

stored_dir = sys.argv[1]

# stored/ の .mft の形 (Routinator 独自。数値はビッグエンディアン):
#   u8 形式の版 (2)
#   u32 長さ + マニフェストの URI、u32 長さ + rpkiNotify の URI (無いときは長さ 0)
#   u8 状態 (0 = 取得に成功したことがある、1 = まだ一度も無い)、i64 時刻
#   ここから下は状態が 0 のときだけ続く:
#   i64 有効期限、20 バイトのマニフェスト番号、i64 thisUpdate、u32 長さ + caRepository の URI
#   u64 長さ + マニフェストの DER、u32 長さ + CRL の URI、u64 長さ + CRL の DER
#   ファイルの終わりまで、格納オブジェクトの繰り返し:
#     u32 長さ + URI、u8 ハッシュの種類 (0 = 無し、1 = 32 バイトの SHA-256 が続く)、u64 長さ + 中身
FORMAT_VERSION = 2
STATUS_SUCCESS = 0

# 署名付きオブジェクトの形 (RFC 6488):
#   ContentInfo ::= SEQUENCE { contentType, content [0] SignedData }
#   SignedData ::= SEQUENCE { version, digestAlgorithms, encapContentInfo, certificates [0], signerInfos }
#   EncapsulatedContentInfo ::= SEQUENCE { eContentType, eContent [0] }
TAG_SEQUENCE = 0x30


def read_exact(f, size):
    data = f.read(size)
    if len(data) != size:
        raise ValueError(f.name + ": ファイルが途中で終わっています")
    return data


def read_number(f, size):
    """size バイトのビッグエンディアンの整数を読む"""
    return int.from_bytes(read_exact(f, size), "big")


def skip_field(f, length_size):
    """「length_size バイトの長さ + 中身」の欄を読み飛ばす"""
    length = read_number(f, length_size)
    read_exact(f, length)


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


paths = []
for directory, _, names in os.walk(stored_dir):
    for name in names:
        if name.endswith(".mft"):
            paths.append(os.path.join(directory, name))

for path in paths:
    with open(path, "rb") as f:
        version = read_number(f, 1)
        if version != FORMAT_VERSION:
            raise ValueError(path + ": 形式の版が " + str(version) + " です (想定は " + str(FORMAT_VERSION) + ")")
        skip_field(f, 4)  # マニフェストの URI
        skip_field(f, 4)  # rpkiNotify の URI
        status = read_number(f, 1)
        read_exact(f, 8)  # 時刻
        if status != STATUS_SUCCESS:
            continue
        read_exact(f, 8 + 20 + 8)  # 有効期限、マニフェスト番号、thisUpdate
        skip_field(f, 4)  # caRepository の URI
        skip_field(f, 8)  # マニフェストの DER
        skip_field(f, 4)  # CRL の URI
        skip_field(f, 8)  # CRL の DER

        while True:
            uri_length_bytes = f.read(4)
            if uri_length_bytes == b"":
                break
            if len(uri_length_bytes) != 4:
                raise ValueError(path + ": ファイルが途中で終わっています")
            uri_length = int.from_bytes(uri_length_bytes, "big")
            uri = read_exact(f, uri_length).decode("ascii")
            hash_type = read_number(f, 1)
            if hash_type == 1:
                read_exact(f, 32)
            elif hash_type != 0:
                raise ValueError(path + ": 想定外のハッシュの種類 " + str(hash_type))
            content_length = read_number(f, 8)
            if not uri.endswith(".roa"):
                f.seek(content_length, 1)
                continue
            content = read_exact(f, content_length)

            econtent_type = "読めない"
            try:
                _, content_info, _ = read_tlv(content, 0)
                # ContentInfo の 2 つ目の要素が content [0]。その中身 (1 つ目の要素) が SignedData
                content_info_fields = read_children(content_info)
                _, content_wrapper = content_info_fields[1]
                _, signed_data = read_children(content_wrapper)[0]
                # SignedData の中で SEQUENCE なのは encapContentInfo だけ
                for tag, value in read_children(signed_data):
                    if tag == TAG_SEQUENCE:
                        # encapContentInfo の 1 つ目の要素が eContentType (OID)
                        _, oid = read_children(value)[0]
                        econtent_type = oid.hex()
                        break
            except (IndexError, ValueError):
                pass
            print(path, uri, econtent_type)
PY
then
    tail -n 1 "${WORK_DIR}/python.err" | sed 's/^/   /'
    fail "キャッシュの .mft を読む途中で python が止まりました（形式の版が変わった場合は、上の行に版が出ます）"
fi

# 手元は ja_JP.UTF-8、CI は C で動く。ロケールで sort -u の並びと重複の扱いが変わらないよう、LC_ALL=C で動かす
MFT_LIST="${WORK_DIR}/mft-with-roa.txt"
cut -d ' ' -f 1 "${ROA_ROWS}" | LC_ALL=C sort -u > "${MFT_LIST}"
MFT_COUNT=$(wc -l < "${MFT_LIST}")
if [ "${MFT_COUNT}" -eq 0 ]; then
    fail "ROA (.roa) が入っている .mft が 1 つもありません（${STORED_DIR}）"
fi
pass "ROA (.roa) が入っている .mft が ${MFT_COUNT} 個あります"

info "2) 無作為に選んだ .mft の .roa が、どれも ROA の署名付きオブジェクトか"
SAMPLE_MFT=$(shuf -n 1 "${MFT_LIST}")
info "   解析対象: ${SAMPLE_MFT}"
SAMPLE_ROWS="${WORK_DIR}/sample-rows.txt"
awk -v mft="${SAMPLE_MFT}" '$1 == mft' "${ROA_ROWS}" > "${SAMPLE_ROWS}"
SAMPLE_COUNT=$(wc -l < "${SAMPLE_ROWS}")

NOT_ROA="${WORK_DIR}/not-roa.txt"
awk -v oid="${ROA_OID_HEX}" '$3 != oid { print $2, $3 }' "${SAMPLE_ROWS}" > "${NOT_ROA}"
if [ -s "${NOT_ROA}" ]; then
    info "   eContentType が ROA でない .roa (URI eContentType の 16 進。最初の 10 件):"
    sed -n '1,10p' "${NOT_ROA}" | sed 's/^/     /'
    fail ".roa ${SAMPLE_COUNT} 個のうち $(wc -l < "${NOT_ROA}") 個が、ROA の署名付きオブジェクトではありません（期待する eContentType: ${ROA_OID_HEX}）"
fi

pass ".roa ${SAMPLE_COUNT} 個が、どれも ROA の署名付きオブジェクトでした（eContentType: ${ROA_OID_HEX}）"
# 根拠のサンプル (最初の 3 個の URI)
sed -n '1,3p' "${SAMPLE_ROWS}" | awk '{ print "   " $2 }'

pass "テスト完了（2.2 データ検証）"
