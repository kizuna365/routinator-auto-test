#!/usr/bin/env bash
# 22_4_check_manifest_validation.sh
#
# 2. データ取得と検証機能 → 2.2 データ検証 → マニフェストの確認
#   Routinator のキャッシュ (stored/ の .mft) には、マニフェスト・CRL と、マニフェストに載っている
#   オブジェクト (ROA・CA 証明書など) が 1 ファイルにまとめて入っている (Routinator 独自の形式。
#   https://github.com/NLnetLabs/routinator/blob/main/src/store.rs)。
#   無作為に選んだ .mft にマニフェストが入っていることを、マニフェストの OID (1.2.840.113549.1.9.16.1.26) で確かめる。
#   署名そのものは検証しない。
#

set -euo pipefail

# ===== 環境変数 =====
: "${EXISTING_CACHE_DIR:=./routinator-rsync-cache}"

# ===== 定数 =====
EXPECTED_VERSION=2
# MFT OID: 1.2.840.113549.1.9.16.1.26 (DERエンコード)
# 1a = 26 in hex (MFT)
MFT_OID_HEX="060b2a864886f70d010910011a"

# ===== 表示用ヘルパ =====
pass() { printf '\e[32m[PASS]\e[0m %s\n' "$*"; }
fail() { printf '\e[31m[FAIL]\e[0m %s\n' "$*"; exit 1; }
info() { printf '\e[36m[INFO]\e[0m %s\n' "$*"; }

# ===== メイン処理 =====

info "テスト開始（2.2 データ検証）: キャッシュ（stored/）の.mftのうち、取得に成功したことのあるものを無作為に1つ選び、キャッシュの形式の版が2で、マニフェストが入っているか"


# キャッシュディレクトリ確認


STORED_DIR="${EXISTING_CACHE_DIR}/stored"
if [ ! -d "${STORED_DIR}" ]; then
    fail "stored/ ディレクトリが見つかりません: ${STORED_DIR}"
fi

# サンプルファイル取得（取得に成功したことのある .mft から、ランダムに1つ選択）
# .mft の先頭の形 (Routinator 独自。数値はビッグエンディアン):
#   u8 形式の版、u32 長さ + マニフェストの URI、u32 長さ + rpkiNotify の URI (無いときは長さ 0)、
#   u8 状態 (0 = 取得に成功したことがある、1 = まだ一度も無い)
# 状態が 1 の .mft は先頭の部分と時刻だけで、マニフェストも CRL も入っていないので選ばない
# 例 (先頭を 0 バイト目として数える):
#   0 バイト目         02           形式の版
#   1〜4 バイト目      00 00 00 7f  マニフェストの URI の長さ (127)。続く 127 バイトが rsync://…/xxx.mft
#   132〜135 バイト目  00 00 00 29  rpkiNotify の URI の長さ (41)。続く 41 バイトが https://…/notification.xml
#   177 バイト目       00           状態 (= 9 + 127 + 41)
MFT_SEEN=0
SAMPLE_MFT=""
while IFS= read -r mft; do
    MFT_SEEN=$((MFT_SEEN + 1))
    # 先頭の部分より短いファイルでは od が失敗し、値が空になる。空は 0 と見なして先へ進むが、
    # 状態の位置もファイルの終わりより後ろになって状態が空になるので、その .mft は選ばれない
    URI_LENGTH=$(od -An -tu4 --endian=big -j 1 -N 4 "${mft}" 2>/dev/null | tr -d ' ') || true
    NOTIFY_LENGTH=$(od -An -tu4 --endian=big -j $((5 + ${URI_LENGTH:-0})) -N 4 "${mft}" 2>/dev/null | tr -d ' ') || true
    STATUS=$(od -An -tu1 -j $((9 + ${URI_LENGTH:-0} + ${NOTIFY_LENGTH:-0})) -N 1 "${mft}" 2>/dev/null | tr -d ' ') || true
    if [ "${STATUS}" = "0" ]; then
        SAMPLE_MFT="${mft}"
        break
    fi
done < <(find "${STORED_DIR}" -name "*.mft" -type f 2>/dev/null | shuf)
if [ "${MFT_SEEN}" -eq 0 ]; then
    fail "stored/ 内に .mft ファイルが見つかりません"
fi
if [ -z "${SAMPLE_MFT}" ]; then
    fail "stored/ 内の .mft ${MFT_SEEN} 個が、どれも取得に一度も成功していないものです（キャッシュの形式が変わった可能性もあります）"
fi

info "解析対象: ${SAMPLE_MFT}"

# 1) ヘッダバージョンチェック
info "1) キャッシュの形式の版 (StoredPointHeader の先頭の 1 バイト) が 2 か"

VERSION_BYTE=$(od -An -tu1 -N1 "${SAMPLE_MFT}" 2>/dev/null | tr -d ' ')
info "  検出バージョン: ${VERSION_BYTE}"

if [ "${VERSION_BYTE}" = "${EXPECTED_VERSION}" ]; then
    pass "StoredPointHeader VERSION = ${VERSION_BYTE} (期待値: ${EXPECTED_VERSION})"
else
    fail "StoredPointHeader VERSION = ${VERSION_BYTE} (期待値: ${EXPECTED_VERSION}) - Routinatorのキャッシュ形式が変更された可能性があります"
fi

# 2) MFT OID存在確認
info "2) マニフェストが入っているか (マニフェストの OID 1.2.840.113549.1.9.16.1.26 があるか)"

HEX_CONTENT=$(xxd -p "${SAMPLE_MFT}" 2>/dev/null | tr -d '\n')
# 見つからないと grep が 1 で終わり pipefail で止まるので、grep だけ || true で受ける
MFT_COUNT=$({ echo "${HEX_CONTENT}" | grep -o "${MFT_OID_HEX}" || true; } | wc -l)

info "  MFT OID検出数: ${MFT_COUNT} (CMS構造上、通常2個)"

if [ "${MFT_COUNT}" -gt 0 ]; then
    pass "MFT OID が ${MFT_COUNT} 個検出されました - マニフェスト検証可能"
else
    fail "MFT OID が見つかりません - キャッシュ構造が想定と異なります"
fi


pass "テスト完了（2.2 データ検証）"

