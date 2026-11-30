#!/usr/bin/env bash

set -euo pipefail 



# ===== 環境変数 =====

: "${ROUTINATOR_BIN:=routinator}" # バイナリの位置
: "${RPKI_CACHE_DIR:=./routinator-rsync-cache}" # キャッシュディレクトリ
: "${RPKI_OUT_DIR:=./routinator-rsync-out}"     # 出力ディレクトリ
: "${RPKI_LOG_FILE:=./21_1_fetch_rsync.log}"

# ===== 表示用ヘルパ =====

pass() { printf '\e[32m[PASS]\e[0m %s\n' "$*"; }
fail() { printf '\e[31m[FAIL]\e[0m %s\n' "$*"; exit 1; }
info() { printf '\e[36m[INFO]\e[0m %s\n' "$*"; }
warn() { printf '\e[33m[WARN]\e[0m %s\n' "$*"; }

info "テスト開始（2.1 RPKIデータの取得）: rsync だけで (--disable-rrdp) 取得して、取得に成功したモジュールがあり、取ったデータから VRP が出るか"



if command -v "${ROUTINATOR_BIN}" >/dev/null 2>&1; then
  BIN_PATH="$(command -v "${ROUTINATOR_BIN}")"
  pass "Routinator の実行ファイルを確認しました: ${BIN_PATH}"
else
  fail "Routinator の実行ファイルが見つかりません（ROUTINATOR_BIN='${ROUTINATOR_BIN}'）"
fi

info "1) rsync 実装の確認"
if command -v openrsync >/dev/null 2>&1; then
  RSYNC_BIN="$(command -v openrsync)"
  pass "Openrsync の存在を確認しました: ${RSYNC_BIN}"
elif command -v rsync >/dev/null 2>&1; then
  RSYNC_BIN="$(command -v rsync)"
  pass "rsync の存在を確認しました: ${RSYNC_BIN}"
else
  warn "openrsync / rsync が見つかりません。Routinator は rsync 切り替えに失敗する可能性があります。"
fi

info "2) ディレクトリの準備"
mkdir -p "${RPKI_OUT_DIR}"

if [ -d "${RPKI_CACHE_DIR}" ]; then
    info "既存のキャッシュをクリアします: ${RPKI_CACHE_DIR}"
    rm -rf "${RPKI_CACHE_DIR}"
fi
rm -f "${RPKI_LOG_FILE}"

info "キャッシュディレクトリ: ${RPKI_CACHE_DIR}"
info "出力ディレクトリ      : ${RPKI_OUT_DIR}"
info "ログファイル          : ${RPKI_LOG_FILE}"

# 4) rsync のみで取得（--disable-rrdp 指定）して検証

# オプション解説:
# --base-dir / --repository-dir : キャッシュの保存先
# --disable-rrdp : RRDP (HTTPS) を無効化し、rsync を強制する
# --rsync-timeout : rsync 1 回 (モジュール 1 つ) の時間切れの秒数 (既定は 300 秒)
# vv : ログにプロトコル詳細を出させるため debug に設定
# --log-repository-issues : リポジトリ取得の問題ログを通常ログに出させる (0.15 系。0.16 系は下の設定ファイル)
#   0.15.0 以降、取得系のログはデフォルトでは server モードの HTTP ステータス
#   エンドポイントにしか出ない。vrps はワンショット実行なので参照手段が無く、
#   このオプションを付けない限りモジュール単位の取得記録がどこにも残らない。
#   グローバルオプションなので vrps より前に置く必要がある。
# vrps : VRPリストを出力するコマンド (同期処理も含む)
# --format json : 出力形式
# --output ... : 結果の保存先

info "3) Routinator を rsync 強制モード (--disable-rrdp) で実行します"

# 0.16.0 で --log-repository-issues が無くなり、同じログは設定ファイルの repository-log でしか出せない。
# 0.15 系はこの設定ファイルを拒否するので、ヘルプにオプションがあるかで分ける。
# 設定ファイルには repository-dir が必須。rsync の起動行は debug でないと出ない。
REPO_LOG_CONF=""
ROUTINATOR_HELP="$("${ROUTINATOR_BIN}" --help 2>&1 || true)"
case "${ROUTINATOR_HELP}" in
  *--log-repository-issues*)
    REPO_LOG_OPT=(--log-repository-issues)
    ;;
  *)
    REPO_LOG_CONF="$(mktemp)"
    printf 'repository-dir = "%s"\nrepository-log = "stderr"\nrepository-log-level = "debug"\n' \
      "$(realpath -m "${RPKI_CACHE_DIR}")" > "${REPO_LOG_CONF}"
    REPO_LOG_OPT=(--config "${REPO_LOG_CONF}")
    ;;
esac
info "リポジトリのログの指定: ${REPO_LOG_OPT[0]}"

RSYNC_TIMEOUT=600
set +e
"${ROUTINATOR_BIN}" \
  --repository-dir "${RPKI_CACHE_DIR}" \
  --disable-rrdp \
  --rsync-timeout "${RSYNC_TIMEOUT}" \
  -vv \
  "${REPO_LOG_OPT[@]}" \
  vrps \
  --format json \
  --output "${RPKI_OUT_DIR}/vrps.json" \
  > "${RPKI_LOG_FILE}" 2>&1
RC=$?
set -e
if [ -n "${REPO_LOG_CONF}" ]; then
  rm -f "${REPO_LOG_CONF}"
fi

if [ "${RC}" -ne 0 ]; then
  warn "コマンド出力 (末尾5行):"
  tail -n 5 "${RPKI_LOG_FILE}"
  fail "Routinator の実行が失敗しました（終了コード=${RC}）。ログを確認してください: ${RPKI_LOG_FILE}"
fi
pass "Routinator の実行が正常に完了しました"

info "4) rsync が時間切れで打ち切られたモジュールが無いかを確認します"

# 時間切れの行 (0.16 系は [WARN]、0.15 系は [INFO]):
#   [WARN] rsync rsync://rpki.afrinic.net/repository/: rsync process reached time out
# 時間切れのモジュールは途中までに取れたファイルだけで検証される。ほかに取れたモジュールがあれば
# このテストは FAIL せず、欠けは後の 21_3 などで現れるので、原因を stdout で見分けられるように、ここで WARN として出す
TIMED_OUT="$(sed -nE 's/^\[[A-Z]+\] rsync (rsync:\/\/[^ ]+): rsync process reached time out.*/\1/p' "${RPKI_LOG_FILE}" | LC_ALL=C sort -u)"
if [ -n "${TIMED_OUT}" ]; then
  warn "rsync が時間切れ (--rsync-timeout ${RSYNC_TIMEOUT} 秒) で打ち切られたモジュールがあります。途中までしか取れていません ($(printf '%s\n' "${TIMED_OUT}" | wc -l) 個。最大 10 個を表示):"
  printf '%s\n' "${TIMED_OUT}" | awk 'NR<=10 {print "   " $0}'
else
  info "時間切れで打ち切られたモジュールはありません"
fi

info "5) rsync によるモジュール取得が成立したか確認"



# リポジトリのログに出るモジュール単位の行 (0.15 系・0.16 系で同じ形):
#   [DEBUG] rsync <module>: running command Command { ... }   … rsync を起動した
#   [WARN]  rsync <module>: rsync error: ...                  … rsync が失敗した
#   [ERROR] rsync <module>: ...                               … 取得を諦めた
#   [INFO]  rsync <module>: rsync process reached time out    … 時間切れ (0.15 系。0.16 系は [WARN] で上の形)
# rsync は成功時に何も出さない (成功完了ログが upstream に実装されていない)。
info "成功したモジュール = rsync を起動したモジュール - 失敗したモジュール で判定します"

# grep は0件マッチで exit 1 を返し pipefail に引っかかるので sed で抜く
# 手元は ja_JP.UTF-8、CI は C で動く。ロケールで sort の並びが変わり、comm に渡す 2 つの一覧と comm 自身とで
# 並べ方が食い違うと comm が誤った差を返すので、sort と comm はどちらも LC_ALL=C で動かす
modules_started() {
  sed -nE 's/^\[[A-Z]+\] rsync (rsync:\/\/[^ ]+): running command.*/\1/p' "${RPKI_LOG_FILE}" | LC_ALL=C sort -u
}
# 時間切れは版によらず失敗に数えるため、[INFO] の時間切れの行も拾う
modules_failed() {
  sed -nE \
    -e 's/^\[(WARN|ERROR)\] rsync (rsync:\/\/[^ ]+): .*/\2/p' \
    -e 's/^\[INFO\] rsync (rsync:\/\/[^ ]+): rsync process reached time out.*/\1/p' \
    "${RPKI_LOG_FILE}" | LC_ALL=C sort -u
}

if [ -z "$(LC_ALL=C comm -23 <(modules_started) <(modules_failed))" ]; then
  # Docker 実行ではログファイルが残らないので、FAIL の材料はここに出す
  warn "起動したモジュール (先頭5件):"
  modules_started | awk 'NR<=5 {print "   " $0}'
  warn "失敗したモジュール (先頭5件):"
  modules_failed | awk 'NR<=5 {print "   " $0}'
  fail "rsync による取得に成功したモジュールがありません"
fi
pass "rsync による取得に成功したモジュールを確認しました"

info "6) 取得したデータが検証を通ったか確認"

VRP_COUNT="$(grep -c '"prefix"' "${RPKI_OUT_DIR}/vrps.json" || true)"
if [ "${VRP_COUNT}" -eq 0 ]; then
  fail "VRPが1件も出力されていません。rsync で取得したデータが検証を通っていません"
fi
pass "rsync で取得したデータから VRP が出力されました (${VRP_COUNT}件)"

pass "テスト完了（2.1 RPKIデータの取得）"