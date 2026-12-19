# windows-cpu-partition — Windows 用 CPU コア分割ツール (別口・独立)

Windows と EdgeBox の間で **CPU コアを分割し、両者の処理が混ざらないように固定**する
独立ツールです。GUI の設定コンソール (`cpu-console.ps1`)、リアルタイム監視 (`cpu-monitor.ps1`)、
その実体 (`cpu-partition.ps1` / `cpu-apps.ps1`) の構成です。
2 つの画面の見た目 (配色・部品) は `cpu-ui-theme.ps1` にまとめています (設定や割り当ての処理は持ちません)。
**Windows 側のアプリを特定のコアに固定する機能**も同じ画面から設定できます。

CPU の計画と状態はこのフォルダに保存します。EdgeBox の登録名は `-VMName` で指定します (既定は `EdgeBox`)。
完全分離を適用すると、`windows-host/` の起動処理が EdgeBox の所属グループと論理 CPU の割り当てを確認します。
設定画面からの PC 再起動とメモリ変更時の EdgeBox 正常終了には `console/windows-host/vm-shutdown.psm1` を使います。

## 分離の範囲と確認方法

i7-14700 で P コア 8 個が LP 0～15、E コア 12 個が LP 16～27 の場合、Windows に先頭 16 LP、Edge Box に末尾 12 LP を割り当てる例があります。物理コアの対応は実機で確認してください。設定画面では Edge Box に末尾の E コアを 8 個以上選びます。

| 項目 | full | runtime |
|---|---|---|
| 仕組み | minroot による Windows 用 CPU と EdgeBox の CPU グループを分ける | 対象 vmwp と vmmem のプロセスアフィニティを設定し読み戻す |
| Windows クライアント | core/classic への変更は Microsoft サポート外 | 既定の root を維持 |
| 適用 | BCD 変更時は正常な再起動が必要 | 既定の起動構成なら再起動なし。割り当て CPU 数の変更には EdgeBox の正常停止が必要 |
| 確認 | 署名済み CpuGroups、物理コア、登録 ID、グループ、割り当て CPU 数 | PID、生成時刻、親子関係、マスク、固定できないプロセス |
| 限界 | 共有 I/O、電力、キャッシュ、ファームウェア等の遅延が残る | 保護プロセス、例外アプリ、割り込み、他の登録先 などが同じコアで動く可能性あり |

どちらの方式でも、割り当ての検査から収集周期や最大遅延の保証は導けません。[TwinBE リアルタイム性能試験仕様書](../../dev/docs/TWINBE-REALTIME-TEST.md) に単独起動との比較方法をまとめています。

### full の適用・起動保留時の確認

1. 既存の BCD、EdgeBox、CPU 設定と起動タスクを控え、復旧方法を確認します。専用機で他の登録先を停止し、Microsoft 署名済みの `CpuGroups.exe` を用意します。例の LP が実機と同じ場合に限り、管理者の Windows PowerShell で `.\cpu-partition.ps1 -Apply -Mode full -HostLps "0-15" -GuestLps "16-27"` を実行します。BCD を変更したら収集を正常に止め、EdgeBox の正常停止を確認して再起動します。
2. `CpuPartition-Boot` は起動時、ログオン時、独立の 5 分タイマーで検査します。EdgeBox の自動起動は `Nothing` にしてタスクに任せます。手動停止済みの EdgeBox は同じ Windows 起動中に繰り返し自動起動しません。タスク・手動適用は共通のロックを使います。
3. `cpu-full-status.json` の `RequestedScheduler`、`Scheduler`、`MinrootOk`、`Bound`、`Message` を確認します。指定と実効が一致する場合も、core 指定で classic 動作の場合も、全 LP を `GetCpuTopology` で確認します。Windows の LP は 0 始まりで同番号の RootVpIndex、ゲストは -1 で同一 PackageId/CoreId の他の LP がないことを要求します。ゲスト内の SMT 兄弟、未割り当て LP を許容しません。
4. `GetGroups` で他グループとの重複を確認し、`GetVmGroup` と `GetGroupVms` で所属を双方向に確認します。他の登録先が Off / Saved 以外のとき、別の登録先が同居しているとき、または表を読めないときは起動を保留します。稼働中の EdgeBox は強制停止しません。再確認の失敗時は記録を確認し、保守時間に原因を取り除いてください。
5. BOX Operator と保存先で、収集データが対象ごとに更新されたことを確認します。解除は `.\cpu-partition.ps1 -Undo` と正常再起動で行い、元の管理者設定や予約率を控えと照合します。

[Microsoft のスケジューラ解説](https://learn.microsoft.com/windows-server/virtualization/hyper-v/manage/manage-hyper-v-scheduler-types) と [CPU グループの仕様](https://learn.microsoft.com/windows-server/virtualization/hyper-v/manage/manage-hyper-v-cpugroups) を参照してください。

### 分離に疑問があるときの読み取り専用検査

監視画面の**旧版では青に内部処理も含まれます**。Edge Box 用の棒の上に青が出た場合、色だけで Windows が動いたとは判断できません。Running は EdgeBox の稼働状態です。

1. 更新前の PC は、診断 ZIP を運用フォルダーの外に新しく展開します。既定の運用先は `C:\double-os-boot\console\windows-cpu-partition` です。Edge Box が動いているときに、展開先の `check-cpu.cmd` を右クリックし「管理者として実行」を選びます。リポジトリ全体から実行するときは [dev/tools/check-cpu.cmd](../../dev/tools/check-cpu.cmd) を使います。
2. 約 30 秒の計測と構成照合の後、起動ファイルの隣に `cpu-check-*.txt` ができます。運用先に対する更新、EdgeBox 操作、タスク登録、BCD 変更、再起動は行いません。運用先が別の場合は、管理者 Windows PowerShell で `.\twinbe_check.ps1 -Directory 'D:\運用\console\windows-cpu-partition'` のように指定します。
3. 例として、Windows が CPU 0–19、Edge Box が CPU 20–27 の full 計画なら、結果の「実効配置」で Windows 可視 20 LP、EdgeBox の割り当て 8 スレッド、専用グループ 20–27 を確認します。照合では、署名済みの `tools\CpuGroups.exe` を使ってEdgeBox 側の RootVpIndex がすべて −1 であり、物理コア共有やグループの重複がないことも検査します。「未確認」の場合は続く理由を確認します。権限不足やツールの欠落でも未確認になります。
4. 「Edge Box 用 CPU の平均」で Windows の値を確認します。たとえば Windows 0%、内部処理 4% なら、その 4% は新しい監視画面では緑に含まれます。収集周期への影響は別途測定してください。`monitor-cpu.cmd` では配布先を上書きせずに新しいグラフを開けます。古い監査記録のままでは「分離未確認」と表示されるため、今回の実効配置は診断結果を参照します。

### 既存 full を停止せずに再検査し、起動タスクを更新する

更新済みの **運用フォルダー** で実行します。管理者 Windows PowerShell 5.1 で、台帳の Windows ホスト名と IPv4 候補を指定します。次の名前とアドレスは記入例です。

```powershell
.\cpu-partition.ps1 -RefreshFull -ExpectedComputerName 'LAB-PC' -AllowedIPv4 '192.0.2.1','192.0.2.2'
```

実機名が一致し、候補のうち 1 件だけが有効で、既存の full 計画と実行中の EdgeBox が一致する場合に照合します。分離と監査の記録を確認した後で `CpuPartition-Boot` を登録します。再起動、EdgeBox の開始・停止、BCD 変更、コア再配分は行いません。コマンド実行後は 5 分経過時の再検査ログも確認します。初期構築や配分変更は通常の適用手順を使ってください。

### 保守 PC で #131・#132・#135・#134 の CPU ファイルをオフライン更新する

既存の full 機を対象に、[保守ツール](../../dev/tools/twinbe_refresh.ps1)と同梱の CPU ファイルを使います。信頼できる配布 ZIP を対象 Windows のローカルディスクに新規展開します。既存の C:\double-os-boot への上書き展開はしないでください。保守中はコンソールを閉じて、設定変更・サインイン・別の更新を同時に行わないでください。管理者 Windows PowerShell で展開先のルートから次のように実行します。PC 名とアドレスは例です。

~~~powershell
.\dev\tools\twinbe_refresh.ps1 -ExpectedComputerName 'LAB-PC' -AllowedIPv4 '192.0.2.1','192.0.2.2'
~~~

- 固定の配置先は C:\double-os-boot\console\windows-cpu-partition です。ホスト名と稼働中の IPv4 のうち候補 1 件、既存計画、対象 EdgeBox の単独稼働、同梱済みの Microsoft 署名付き tools\CpuGroups.exe、待機中の既存起動タスクを照合します。PC 名と IP の照合後、同フォルダーの cpu-maintenance-日時-識別子 に result.jsonl を作成します。ホスト照合以前のエラーは画面で確認します。
- `cpu-partition.ps1`、`cpu-tool.psm1`、`cpu-monitor.ps1` の SHA-256 を照合します。#131・#132・#135・#134 の構成で、変更のあるファイルだけを更新します。#131・#132 の監視だけを #135・#134・今回の版に更新した構成と、#134 の監視だけを今回の版に更新した構成にも対応します。変更前にタスク XML・計画・既存の状態を退避し、ファイルの更新時には 3 ファイルすべての旧版を保存します。すべて最新版なら再検査に進みます。セットアップや他のツールは更新しません。改行変換、独自変更、その他の組み合わせは拒否します。
- 置換中の例外では変更済みファイルの復元を試みます。電源断や復元失敗時は自動復元を前提とせず、保守時間に退避分とハッシュを確認してから復旧します。置換完了後は上記の -RefreshFull を実行します。再検査やタスク登録の失敗時も更新済みファイルは残ります。再起動前に原因、タスクと控えの差異、現行の CPU 計画を確認してください。復旧時は同じ機体の控えのみを使用し、現在の計画に後続の変更がないことを確認します。
- 作業結果が registered でも、5 分後の同一起動・同じ EdgeBox の監査記録と収集の継続を別々に確認してください。端末名・IP・タスク・監査記録は社内で保管し、GitHub に登録しないでください。

### runtime

既定の root で、例えば `.\cpu-partition.ps1 -Apply -Mode runtime -HostLps "0-15" -GuestLps "16-27"` を実行します。full の後は先に解除・再起動が必要です。登録 ID、親子関係、生成日時を確認できない場合は対象プロセスへの設定を保留します。単独の vmmem でも推定では選びません。

`CpuPartition-Watch` は対象プロセスを約 10 秒ごと、変更可能な Windows プロセスを約 3 秒ごとに確認します。`-NoContain` 指定時は常駐を無効にします。結果 `ok` は対象の読み戻し成功を表し、`HostSweep` は Windows 側の検査結果です。`partial` は未固定あり、`not_checked` は未検査です。

### 監査ログを後から確認する

日ごとの `cpu-audit-YYYYMMDD.jsonl` は UTC、UTF-8、1 行 1 イベントです。起動 ID と 登録 ID で対象を絞れます。最新状態と履歴は別ファイルです。直近の full 成功が 7 分より古い、起動が変わった、計画が変わった場合は「未確認」として扱います。

```powershell
Get-ChildItem .\cpu-audit-*.jsonl | Sort-Object Name -Descending | Select-Object -First 2 |
    Sort-Object Name | Get-Content -Encoding UTF8 | ForEach-Object { $_ | ConvertFrom-Json } |
    Select-Object -Last 20 AtUtc,Mode,Source,Scheduler,Bound,Result,Message | Format-List
```

`Topology`、`GroupTable`、`VmGroupTable`、`MemberTable` が各回の照合資料です。失敗した段階によっては全て揃いません。記録できない場合は `AuditError`、テキストログ、タスクの終了コードを確認します。日別ファイルは自動削除しません。端末情報を含むため、閲覧制限のある保存先に定期退避し、容量を管理してください。使用率は推定値で、短い干渉は測定間隔や丸めで見えなくなることがあります。

## 設定コンソール (GUI) — 『CPU割り当て』

[01-core-split.cmd](../01-core-split.cmd) から開きます。初期設定で [08-shortcuts.cmd](../../setup/08-shortcuts.cmd) を実行するとデスクトップからも開けます。

```
 左メニュー   CORE SPLIT (アプリ名)
              HOME / SETTING / MONITOR (『Edge Box 監視』を開く)
 HOME
   P コア (性能重視)  8 コア / 16 スレッド
     [P0 WINDOWS 0 1] [P1 WINDOWS 2 3] ... [P7 WINDOWS 14 15]
   E コア (効率重視)  12 コア / 12 スレッド
     [E0 WINDOWS 16] ... [E3 WINDOWS 19] [E4 EDGE BOX 20] ... [E11 EDGE BOX 27]
   検査結果                 適用できます
 操作バー     [● 適用できます] [● 適用済みの内容と同じです]     [分割を解除] | [この内容で適用] [閉じる]
```

| 画面 (左メニュー) | 内容 |
|---|---|
| **HOME** (開いたときの画面) | コアのタイル (1 物理コア = 1 枚)、検査結果 |
| **SETTING** | 登録名と Edge Box の状態、メモリの割り当て、アプリの割り当て |
| **MONITOR** | 『Edge Box 監視』を別ウィンドウで開く (画面は切り替わらない) |

各コアの動きは『Edge Box 監視』([MONITOR]) で確認できます。記録は `cpu-partition-log.txt` / `cpu-apps-log.txt` に残ります。
アプリ名は `cpu-ui-theme.ps1` の `$UiAppName` で変えられます。アプリ名の字体は、Eurostile がその PC に入っていれば Eurostile、無ければ同梱の Michroma (Eurostile 系の字体。`fonts\` に同梱、SIL Open Font License 1.1。全文は `fonts\OFL.txt`) です。アプリのアイコン (アプリ名の横・タイトルバー・タスクバー・デスクトップとスタートメニューの『CPU割り当て』) は `images\app-icon.png` / `images\app-icon.ico` です。

- 下の操作バー ([分割を解除] [この内容で適用] [閉じる]、必要なときだけ [完全分離用に並べ直す]) はどの画面からでも使えます。Esc でも閉じます。[分割を解除] は「Edge Box が起動しなくなります」という注意を出し、[はい] のときだけ解除します
- 画面の切り替えは左メニューのほか Ctrl+1 (HOME) / Ctrl+2 (SETTING) でもできます。ウィンドウの大きさは自由に変えられ、狭いときはタイルが折り返します
- 色の意味はどの画面でも同じです: 青 = Windows、緑 = Edge Box、ミントグリーン (青み寄りの緑) = 正常・適用できる、赤 = エラー・適用できない
- P コア / E コアの区別は CPU 自身が申告する効率クラスから取得します (型番の決め打ちではありません)
- コアは Windows 用か Edge Box 用のどちらかです (未割当はありません)。並びの先頭側が Windows 用、末尾側が Edge Box 用で、境目は 1 か所です (完全分離の条件と同じ形)
- **タイルをクリック**して切り替えられるのは境目の両側の 2 枚だけです (Windows 用の末尾 → Edge Box 用 / Edge Box 用の先頭 → Windows 用)。境目から離れたタイルや P コア (Windows 専用) を押しても何も変わりません。Edge Box 用が 0 コア・Windows 用が 2 コア未満になる切り替えもしません
- 保存済みの割り当てが境目 1 か所の形でない場合 (旧版の未割当など) は、Edge Box 用の数を保ったまま末尾へ寄せて表示します
- 既定の割り当て (E コアすべて = Edge Box / P コアすべて = Windows) は開いた時点で入っています
- 設定画面は full を適用します。初回適用後は正常再起動し、監査ログで実効配置を確認します。runtime はコマンドで指定してください。

### 動かない設定・矛盾した設定は適用できません (安全装置)

| 検査 | 適用を止める条件 |
|---|---|
| Edge Box のコア | P コアが含まれている / E コアが最低数 (既定 **8**) 未満 / Edge Box 用の E コアが末尾に続けて並んでいない |
| Windows の最低コア数 | Windows 側が 2 コア未満 (Edge Box の I/O 処理も Windows 側で動くため。4 未満は注意表示) |
| 方式の前提 | runtime なのにスケジューラが root でない / full 用の設定が書き込み済みで矛盾している / minroot 中の runtime |
| full の連番規則 | Windows 側が CPU 0 からの続き番号でない (minroot の仕様)。[full 用に並べ直す] で自動修正 |
| 登録名・環境 | 対象の登録名が空 / EdgeBox の管理機能が無効 |

### Edge Box がまだ無くても設定できます

対象の Edge Box がまだ作られていない場合 (名前は直接入力できます)、割り当てだけを保存し、
その Edge Box を作成して起動した時点で自動タスクが適用します。

### アプリの割り当て — Windows 側のアプリを決めたコアで動かす

SETTING の「アプリの割り当て」にある **[編集]** から、アプリ単位でコアを指定できます
([インストール済みから追加...] / [実行中から追加...] / [ファイルから追加...])。

- コアの選択肢は **Windows 用のコアだけ** (Edge Box 用は表示されず、古い登録に含まれていても適用時に外されます)
- 優先度は 通常 / 高 / 低
- 登録すると起動のたびに自動で固定し直します (タスク `CpuPartition-Apps` が 1 分ごとに確認)

```powershell
.\cpu-apps.ps1 -Show        # 登録内容と現在の固定状況
.\cpu-apps.ps1 -Apply       # 今すぐ適用
.\cpu-apps.ps1 -Uninstall   # 自動適用をやめ、固定も解除 (登録内容は残る)
```

## リアルタイム監視 (『Edge Box 監視』)

各スレッド (論理 CPU) の負荷を毎秒表示する別ウィンドウです。デスクトップの『Edge Box 監視』か、
設定コンソールの [MONITOR] から開きます。最小化中は測定を休みます。

**棒の色は負荷の推定、枠は割り当て計画です。** 青は Windows、緑は EdgeBox です。どの CPU でも内部処理の時間は緑にまとめます。Windows 用の棒に少し緑があっても、内部処理だけなら赤い下線は出ません。実際の分離状況は上部の検査結果と監査記録で確認します。

上部の Windows の平均は Windows 用 CPU の青い部分、EdgeBox の平均は EdgeBox 用 CPU の緑の部分から求めます。例えば EdgeBox の実行が 24%、内部処理が 3% なら、緑は 27% です。読み取り時刻のずれで説明できる差は EdgeBox の実行に数えません。負荷を他の CPU に振り分けることもありません。測定できない項目があるときは取得できた分だけを描き、合計を `--` と表示します。

「直近の分離検査 OK」は直近 7 分以内の稼働中の full 検査結果と、現在の起動・計画・対象 EdgeBox・カウンターを照合できた場合に表示します。旧版の起動タスクや監査機能のない版で監視画面だけを更新した場合は「未確認」になることがあります。未確認のときは [分離の範囲と確認方法](#分離の範囲と確認方法) と監査記録を参照してください。

```
 Windows : 平均 6%   (割り当て CPU 0-15 / 16 スレッド)
 Edge Box : 平均 5%   (割り当て CPU 16-27 / 12 スレッド)   状態: Running

 Windows 用 (CPU 0-15 / 16 スレッド)        ← 番号順。上に CPU 番号と P0/E3 の印、下に使用率
  CPU 0  CPU 1 ... CPU 15
 Edge Box 用 (CPU 16-27 / 12 スレッド)       ← Windows 用と同じ幅・高さの縦長の棒
  CPU 16 ... CPU 27
```

| 要素 | 意味 |
|---|---|
| **この画面自身の負荷** | 上部の状態行に出る、監視画面そのものが使っている CPU (Windows が使える CPU 全体に対する %)。監視は読むだけで、閉じても分離には影響しない。測定時には監視自体の負荷も記録する |
| **区画** | Windows 用 / Edge Box 用に分けて、それぞれ CPU 番号の順。どの区画も同じ大きさの棒で並べる |
| **CPU の下の使用率** | 青と緑の合計使用率。内部処理を除いて、区画に合わない側の推定負荷が 1% を超えると赤い数字と下線で表示。計測できないときは `--` |
| 棒の色 | 緑 = EdgeBox (内部処理を含む) / 青 = Windows |
| **P0 / E3 の印** | その CPU が属するコア (明るい灰 = P コア / 暗い灰 = E コア) |

```powershell
.\cpu-monitor.ps1                    # コマンドで開く場合
.\cpu-monitor.ps1 -IntervalMs 2000   # 2 秒ごと
```

## メモリの割り当て

設定コンソールの「メモリの割り当て」で、PC 全体のメモリを Windows と Edge Box に分けられます。
実メモリを超える指定や Windows 側が足りなくなる指定 (最低 8 GB) は適用できません。固定メモリで設定します。
メモリは Edge Box の停止中にしか変更できないため、実行中は「停止 → 設定 → 起動」を行うか確認が出ます
(正常シャットダウンだけを試み、強制電源断は行いません)。

```powershell
.\cpu-partition.ps1 -MemoryGB 12              # Edge Box 停止中なら即反映。実行中なら案内だけ
.\cpu-partition.ps1 -MemoryGB 12 -RestartVM   # 実行中でも 停止→設定→起動 で今すぐ反映
```

## コマンドで操作する場合

```powershell
.\cpu-partition.ps1                                                   # 現状の確認 (何も変更しない)
.\cpu-partition.ps1 -Apply -Mode full -HostLps "0-15" -GuestLps "16-27"   # full を適用 → 再起動
.\cpu-partition.ps1 -Apply -Mode runtime -HostLps "0-15" -GuestLps "16-27" # runtime を適用 (再起動なし)
.\cpu-partition.ps1 -Verify -Seconds 30                               # 負荷を推定。full の実効配置も読み取り専用で照合
.\cpu-partition.ps1 -SelfTest                                         # 撤退手順の予行 (収集は止まらない)
.\cpu-partition.ps1 -Undo                                             # 全解除 (full だった場合はその後 1 回再起動)
```

- 混成 CPU では `-HostCores` (コア数指定) は曖昧になるため、論理 CPU 番号での明示指定 (`-HostLps` / `-GuestLps`) を求めます
- full の minroot は「先頭から N 個」方式のため、Windows 側は必ず論理 0 始まりの連番です
- 監視と -Verify はそれぞれの計測区間で各 CPU の内訳を推定します。論理 CPU の Guest には Windows 自身も含まれます。同番号の Windows 用 CPU の実行時間を引き、残りを単独稼働中の Edge Box の推定値とします。内部処理の時間は、監視画面では専用カウンターを優先し、取得できない場合は Total と Guest の差を使います。[Microsoft の性能カウンターの説明](https://learn.microsoft.com/en-us/windows-server/administration/performance-tuning/role/hyper-v-server/configuration)も参照してください。
- 別々に読み取るカウンターには時刻の差があるため、短い測定では割り当て外に見えることがあります。双方の割り当て外の負荷は相殺しません。他の登録先やカウンターの欠落がある場合は帰属の判断を保留します。
- 終了コード 0 は、full では採取と実効配置の照合成功、runtime では負荷の採取成功を表します。1 は未確認またはエラーです。稼働中の全期間の専有や収集性能を保証するものではありません。

## 自動タスク・常駐の一覧

| 名前 | いつ動くか | 役割 |
|---|---|---|
| `CpuPartition-Boot` | 起動時 + 5 分ごと (full) | minroot の反映確認 → CPU グループを作成して Edge Box を固定 → Edge Box を起動。状態を `cpu-full-status.json` に記録 |
| `CpuPartition-Watch` | 常駐 (runtime) | 約 3 秒ごとに変更可能な Windows 側プロセスを Windows 用コアへ固定。状態を `cpu-contain-status.json` に記録 |
| `CpuPartition-Pin` | Edge Box 起動時 + 2 分ごと (runtime) | vmmem / vmwp の固定を再適用。常駐が止まっていれば起こす |
| `CpuPartition-Apps` | 1 分ごと | 『アプリの割り当て』の固定を再適用 |
| `CpuPartition-Console` / `-Monitor` | アイコンから | 『CPU割り当て』『Edge Box 監視』を UAC なしで開く |

## トラブルシューティング

### 最初につまずく点: 「デジタル署名されていません」で実行できない

配布元とファイルを確認し、管理者が承認した実行ポリシーに従ってください。

### その他

| 症状 | 対処 |
|---|---|
| `.\cpu-partition.ps1` の現状表示が「準分割 (Edge Box の固定が効いていません …)」と出る (full) | 記録 (`cpu-partition-log.txt`) を見る。「登録 '...' が見つかりません」なら登録名の不一致。設定コンソールで対象を確認し、正しい登録名で計画を設定し直す。「割り当てられません: 0x80048007」は Edge Box 実行中に固定しようとしたもの → 『Edge Box 再起動』で停止中に固定される。それでも駄目なら CpuGroups.exe が使えない環境: [分割を解除] → 再起動 → runtime で適用 |
| 『Edge Box 監視』で区画に合わない色・赤い使用率が出続ける | 内部処理だけで警告は出ません。上記の読み取り専用検査で実効配置を確認します。上部の検査結果と `cpu-full-status.json` の時刻・`MinrootOk`・`Bound`・`Message` を確認します。表示だけで再適用や解除を決めず、full では実際の物理コアと CPU グループの所属を照合してください。 |
| full 適用後に「反映されていません」 | 再起動したか確認。再起動済みなら、その PC では minroot が効かないため `-Undo` して runtime へ |
| Edge Box の動きが悪くなった | Windows 側を細くしすぎていないか (Edge Box のディスク/ネットワーク処理は Windows 側コアで動く)。実際の負荷を記録し、配分を見直す |
| 元に全部戻したい | `.\cpu-partition.ps1 -Undo` → 再起動 |
| 「タスク XML に、書式設定が正しくない値…」 | 自動タスクの登録形式が環境に合わないケース。full では起動時と 5 分周期の両方を検証できるまで適用を保留する |

## 設定・記録ファイル (すべてこのフォルダ内、Git 管理外)

| ファイル | 内容 |
|---|---|
| `cpu-partition.json` | 適用済みの分割計画 (自動タスクが参照。対象の登録名も含む) |
| `cpu-topology.json` | 検出したコア構成の控え (minroot でコアが見えなくなったとき表示に使う) |
| `cpu-partition-log.txt` | 適用・起動タスク・常駐の記録 (最大 400 行。超過時は末尾 200 行に整理) |
| `cpu-audit-YYYYMMDD.jsonl` | UTC 日別の監査履歴。起動、再確認、失敗の理由と取得できた表を記録 |
| `cpu-full-status.json` | full モードの成立状態 (起動タスクが書く。監視画面が読む) |
| `cpu-contain-status.json` | runtime の締め出し (常駐) の状態 |
| `cpu-apps.json` / `cpu-apps-log.txt` | アプリのコア割り当てと記録 |
| `tools\CpuGroups.exe` | full モード用の Microsoft 公式ツール (適用時に自動取得) |

削除して元に戻す場合は、先に `.\cpu-partition.ps1 -Undo` を実行してから
フォルダごと削除してください (自動タスクと bcdedit 設定が残らないように)。
