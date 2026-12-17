# 各テストが確かめていること

テストごとに、何を見てPASSにしているかをまとめた一覧です。ここに書いた条件のどれかを満たさないときはFAILになります。WARNは判定に使わず、気づいてほしいことを出すだけです。

Routinatorを実行して出力やログを見るテストは、その実行の終了コードが0でなければFAILにします（21_4だけはWARN）。22_2〜22_5、31_*、32_*と、42_1、42_3は、21_1（rsync）か21_2（RRDP）で取ったキャッシュを使います。

## 1.1 インストール確認

| スクリプト | 確かめていること |
|---|---|
| `11_1_pkg_install_check.sh` | `routinator`の実行ファイルがあるか。dpkgのある環境では、パッケージの状態も表示する（判定には使わない） |
| `11_2_version_check.sh` | `routinator -V`が終了コード0で、`routinator <版>`の形の文字列を出すか<br>`EXPECTED_ROUTINATOR_VERSION`を指定したときは、その文字列が版に含まれるか（部分一致） |
| `11_3_dependency_check.sh` | `ldd`で見て、共有ライブラリに見つからないものが無いか。rsyncもopenrsyncも無いときはWARNだけ |

## 1.2 設定ファイル

| スクリプト | 確かめていること |
|---|---|
| `12_1_default_check.sh` | 設定ファイルを渡さずに`routinator config`を実行して、終了コード0で終わるか |
| `12_2_default_where.sh` | パッケージの既定の場所（`/etc/routinator/routinator.conf`）に設定ファイルがあるか。無いときと読めないときはWARNだけ |
| `12_3_custom_check.sh` | HTTPのポートを8323にした設定ファイルを`-c`で渡して、`routinator config`が終了コード0で終わるか。そのあと`-c`を付けずに実行した設定に8323が出ないか |

## 2.1 RPKIデータの取得

| スクリプト | 確かめていること |
|---|---|
| `21_1_fetch_rsync.sh` | rsyncだけ（`--disable-rrdp`）で取得して、取得に成功したモジュールが1つ以上あり、VRPが1件以上出るか<br>成功したモジュールは、rsyncを起動したモジュールから、失敗したモジュールと時間切れのモジュールを引いて数える<br>時間切れのモジュールはWARNでも出す |
| `21_2_fetch_rrdp.sh` | RRDPだけ（`--disable-rsync`）で取得して、更新を終えたリポジトリ（ログに`snapshot update completed.`か`Delta update completed.`が出たもの）が1つ以上あり、VRPが1件以上出るか |
| `21_3_check_all_rir.sh` | 21_1と21_2の出力のそれぞれに、5つのRIR（AFRINIC、APNIC、ARIN、LACNIC、RIPE NCC）のTAからのVRPがあるか。出力が無いときと読めないときもFAIL |
| `21_4_timeout_test.sh` | `--rrdp-timeout`と`--rsync-timeout`を短くして取得すると、RRDP（`operation timed out`）とrsync（`rsync process reached time out`）の両方で、時間切れがログに出るか。終了コードが0でないときはWARNだけ |

## 2.2 データ検証

| スクリプト | 確かめていること |
|---|---|
| `22_1_check_cert_chain_validation.sh` | 5つのRIRのTAの取得先を`/etc/hosts`で127.0.0.1に向けて実行すると、ログに`No valid trust anchor for`が出るか |
| `22_2_check_roa_signature_validation.sh` | キャッシュ（`stored/`の.mft）に、.roaが入っている.mftが1つ以上あるか。そのうち無作為に選んだ1つの.mftの.roaが、どれもROAの形式（eContentTypeが1.2.840.113549.1.9.16.1.24）か |
| `22_3_check_crl_validation.sh` | 取得に成功したことのある.mftを無作為に1つ選び、キャッシュの形式の版が2で、CRL（CRL Numberの拡張のOID）が入っているか |
| `22_4_check_manifest_validation.sh` | 取得に成功したことのある.mftを無作為に1つ選び、キャッシュの形式の版が2で、マニフェスト（OID 1.2.840.113549.1.9.16.1.26）が入っているか |
| `22_5_check_invalid_data_rejection.sh` | キャッシュの.mftを5個壊してから実行し直すと、壊した.mftがすべて`no valid manifest`としてログに出るか。壊した.mftは終わったら元に戻す |

## 3.1 VRP出力形式

| スクリプト | 確かめていること |
|---|---|
| `31_1_output_csv.sh` | CSVで出力でき、ファイルが空でなく、1行目にカンマがあるか |
| `31_2_output_json.sh` | JSONで出力でき、ファイルが空でなく、1行目が`{`で始まるか |
| `31_3_output_openbgpd.sh` | OpenBGPDの形式で出力でき、`roa-set`にROAの行があるか（`roa-set`が無いときは、`aspa-set`に`provider-as`の行があるか） |
| `31_4_output_aspa.sh` | json、jsonext、slurm2の3形式で、次のとおりにASPAが出るか<br>・例外ファイルで足した目印のASPAが、その値で出る<br>・3形式でASPAの中身が一致する（実行の合間に期限が来たcustomerは比べない）<br>・実データのASPAが1件以上ある<br>・`aspaFilters`で外したcustomerが消える<br>・`aspaAssertions`で足したproviderが、元の組と合わさる<br>・`--disable-aspa`を付けると、3形式とも0件になる<br>0.15系は`--enable-aspa`を付けて、3形式の一致と1件以上だけを見る |

## 3.2 VRPデータの正確性

| スクリプト | 確かめていること |
|---|---|
| `32_1_check_prefix.sh` | 出力に出てきたROAごとに、出力のprefixとmaxLengthが、ROAファイルに書かれた値と過不足なく一致するか。照合した行に、IPv6の行と、maxLengthがprefix長より長い行が含まれるか |
| `32_2_check_AS.sh` | 出力の各行のAS番号が、元のROAファイルのAS番号と一致するか。照合した行にAS0の行が含まれるか |

## 4.1 RTRサーバ起動

| スクリプト | 確かめていること |
|---|---|
| `41_1_rtr_server_running.sh` | Routinatorのプロセスがserverモードで動いていて、ログに致命的なエラー（`fatal`、`panicked`、`error listening`、`abort`）が無いか。動いていなければ、このスクリプトが起動する |
| `41_2_rtr_port_listen.sh` | RTRのアドレスとポート（既定は127.0.0.1:3323）で待ち受けがあり、待ち受けているのがRoutinatorか |

## 4.2 RTRプロトコル動作

| スクリプト | 確かめていること |
|---|---|
| `42_1_rtr_reset_query.sh` | Reset Queryに、検証済みのデータを全件、RTRの版（v0、v1、v2）ごとに正しい形で送るか<br>・最初の検証が終わる前は、Error Report（No Data Available）が返る<br>・件数が`/json-delta`と一致する<br>・例外ファイルで足した目印（VRP、router key、ASPA）と、実データのVRP（v2ではASPAも）が届く<br>・v0にはrouter keyとASPAを、v1にはASPAを送らない<br>・End of Dataの時間の値（refresh、retry、expire）が合う<br>・未対応の版（v3）には、Error Report（Unsupported Protocol Version）が返る |
| `42_2_rtr_serial_query.sh` | 例外ファイルを書き換えてデータを変えたときに、次のとおりに送るか<br>・接続中のクライアントに、Serial Notifyが届く<br>・Serial Queryに、差分とEnd of Dataが返る。最新のserialからは、空の差分が返る<br>・`/json-delta`の差分が、RTRと同じ<br>・2回分の変更が、1つの差分にまとまる<br>・差分を返せないSerial Query（差分が残っていない古いserial、違うsession）には、Cache Resetが返る |
| `42_3_rtr_aspa.sh` | ASPAを有効にしたサーバで、実データのASPAがRTR（v2）で1件以上届き、`--disable-aspa`を付けたサーバでは1件も届かないか。0.15系は`--enable-aspa`の有無で見る |

## 確かめていないこと

- 署名の検証の正しさ。22_*は、キャッシュに中身が入っているか、壊したマニフェストが捨てられるかを見るだけで、署名の検証そのものはRoutinatorに任せています
