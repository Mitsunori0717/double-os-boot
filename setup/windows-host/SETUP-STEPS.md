# 構成B セットアップ手順書 (①〜⑪)

一括導入は `setup\setup-all.cmd`、番号別の導入は `setup` フォルダー内の各バッチを使います。途中の状態を判定し、不足した設定だけを行います。
失敗した番号の再実行方法とログは [初期設定](../README.md)を参照してください。以下は従来の手動操作です。コマンドは `setup\windows-host` フォルダーで実行します。

**復旧フォルダーから移行する場合**は、[初期設定の移行手順](../README.md)に従ってください。手順 04 で止め、EdgeBox を起動せず、SSD をオフラインにしたまま復旧を進めます。

対象環境: Windows 11 Pro (ディスク1=SanDisk) / EdgeBox (ディスク0=KIOXIA) /
LAN ポート5つ / 工作機械との接続は Ethernet。
ディスク番号は現行機での表示例です。番号は変わることがあるため、`Get-Disk` の型番とシリアル番号で確認します。
新しい PC の Windows 11 のインストールとディスクの準備は [../../dev/docs/FRESH-INSTALL.md](../../dev/docs/FRESH-INSTALL.md) を参照してください。

| 手順 | 内容 | 完了確認 |
|---|---|---|
| ① | 後片付け: `wsl --unmount \\.\PHYSICALDRIVE0` | `Get-Disk` で両ディスクが見える |
| ② | リポジトリ ZIP を `C:\double-os-boot` に配置 | `setup\windows-host\01-create-field-vm.ps1` がある |
| ③ | `setup` の手順 03 で EdgeBox の動作環境を有効にする。再起動待ちの場合は Windows を再起動して手順 03 を再実行 | `..\00-check-all.cmd` で手順 03 が「設定済み」 |
| ④ | ライン側 LAN ポートを決めてケーブル接続、`Get-NetAdapter` で **Name** をメモ (IP からも逆引き可: `Get-NetIPAddress -AddressFamily IPv4 \| Select IPAddress,InterfaceAlias`) | Status: Up の Name を控えた |
| ⑤ | EdgeBox 作成: `.\01-create-field-vm.ps1 -DiskNumber 0 -NetAdapterName "<Name>"` (0 は現行機での KIOXIA の番号。`Get-Disk` で KIOXIA の番号を確かめて指定し、確認プロンプトで KIOXIA を確認して y)。**既に外部スイッチがある環境では `-SwitchName "<Get-VMSwitch の名前>"` を使う** | `..\00-check-all.cmd` で手順 04 が「設定済み」 |
| ⑥ | 初回起動: `..\..\console\windows-host\02-start-field-vm.ps1`。起動中 **Ctrl 長押し厳禁** (工場出荷リセット) | コンソールに EdgeBox の画面 |
| ⑦ | IP 確認: `Get-VMNetworkAdapter -VMName EdgeBox`。ブラウザで管理画面を開く | 管理画面が開き収集再開 |
| ⑧ | Windows 側 EdgeBox アプリの接続先に ⑦ の IP を設定 | アプリからデータが見える |
| ⑨ | 起動時の自動表示 + EdgeBox 自動起動: `..\..\console\windows-host\03-field-display-kiosk.ps1 -Install` (登録名が EdgeBox でなくても自動で見つける) | 電源ONだけで収集開始・左に EdgeBox 全画面・右は通常のデスクトップ |
| ⑩ | CPU の完全分離: `..\07-cpu-partition.cmd` → 『CPU割り当て』で [この内容で適用] → 再起動 | 管理者 PowerShell で `cpu-partition.ps1 -Verify` の実効配置を確認 |
| ⑪ | 予行: F8 からネイティブ起動できることを確認。撤退手順 (`Remove-VM` + `Set-Disk -IsOffline $false`) を把握 | ネイティブ起動を1回確認 |

## 登録と起動をまとめて行う (⑤〜⑥)

`field-start.cmd` をダブルクリックするだけで (外部スイッチがまだ無い新規 PC の初回だけは上の `-NetAdapterName` 付きで)、既存の登録とディスクの使用状況を確認 →
(必要なら) EdgeBox 作成 → 起動 まで自動で進む。日常の起動もこれ 1 つで済む。

```powershell
.\00-field-launcher.ps1 -NetAdapterName "<Get-NetAdapter の Name>"   # 新規 PC の初回 (外部スイッチがまだ無い)
.\00-field-launcher.ps1 -Status   # 何が使われるかだけ確認 (変更しない)
.\00-field-launcher.ps1 -Setup    # デスクトップに『Edge Box 起動』アイコンを作成
```

## 運用ルール

1. EdgeBox の起動画面で **Ctrl キーを押しっぱなしにしない** (Factory reset が選択される)
2. EdgeBox の運用中は専用ディスク (現行機では KIOXIA) を手動でオンラインに戻さない (同時アクセスによる破損防止)。ディスク番号は変わることがあるため、番号ではなく型番とシリアル番号で見分ける

## 日常運用

- 朝: PC 電源 ON → 30秒後に EdgeBox 自動起動 → 収集開始
- 夕: `..\..\console\windows-host\02-start-field-vm.ps1 -Stop` → Windows をシャットダウン
- 切り分け: 問題発生時は F8 → KIOXIA を選択して EdgeBox をネイティブ起動し、再現比較

## 不具合時の切り分け

不具合に応じて次の方法で比較します。再起動の前には作業を保存し、EdgeBox を正常終了してください。

| スイッチ | 操作 | 意味 |
|---|---|---|
| ① EdgeBox ネイティブ起動 | 再起動 → F8 → KIOXIA を選択 | 同じディスクから EdgeBox を単独で起動し、Windows と同時に使う場合と比較する |
| ② Windows 単独起動 | `bcdedit /set hypervisorlaunchtype off` → 再起動 (復帰は `bcdedit /set hypervisorlaunchtype auto` → 再起動) | EdgeBox の実行機能が停止した状態で Windows を確認する |
| ③ 管理画面直接アクセス | ブラウザで EdgeBox の IP | アプリを介さない到達確認 |

- 収集が止まった場合は①で確認します。単独起動でも再現した場合はメーカーに相談し、同時起動でのみ再現した場合は CPU の割り当てと LAN の設定を確認します。
- アプリがつながらない場合は③で確認します。管理画面が開けばアプリの接続設定を、開かなければ LAN の接続と EdgeBox の起動状態を確認します。
- Windows が不調な場合は②で確認します。単独起動でも再現した場合は Windows やアプリを調べます。確認後は起動設定を元に戻します。

## CPU の完全分離 (別口ツール)

[CPU 分割ツール](../../console/windows-cpu-partition/README.md) で、Windows と EdgeBox が使う論理 CPU を分ける。例として、28 論理 CPU のうち先頭 20 本を Windows、末尾の E コア 8 本を EdgeBox とする。確認には実機の計画を使用する。

```powershell
..\07-cpu-partition.cmd
# 適用と必要な再起動の後、管理者 PowerShell で実行
..\..\console\windows-cpu-partition\cpu-partition.ps1 -Verify -Seconds 30
```

「実効配置は計画と一致しました」と表示されることを確認します。「未確認」の場合は、続けて表示される理由を確認してください。

### MONITOR の読み方

枠の色は割り当て計画、棒の色は直前の更新間隔における負荷の推定値です。

- **緑**は EdgeBox の実行と内部処理の合計です。どの CPU でも内部処理を緑に含めます。
- **青**は Windows の実行です。
- **赤い下線**は、Windows 用 CPU で EdgeBox の実行が 1% を超えたとき、または EdgeBox 用 CPU で Windows の実行が 1% を超えたときに表示されます。内部処理はこの判定から除きます。

画面上部の Windows 平均は Windows 用 CPU の青い部分の平均、EdgeBox 平均は EdgeBox 用 CPU の緑の部分の平均です。例えば、Windows 用 CPU で内部処理だけが 3% あった場合、緑が 3% 表示され、赤い下線は出ません。実際の配置は上記の `-Verify` で確認してください。

> 旧手順の `Set-VMProcessor -VMName EdgeBox -Reserve 100` は、クライアント版 Windows の既定構成で CPU の専有を保証できないため撤回しました。手順 ⑩ で CPU を割り当ててください。

## 便利機能 (手順⑨〜⑩の補足)

### サブモニターへの EdgeBox 全画面自動表示 (03-field-display-kiosk.ps1)

```powershell
..\..\console\windows-host\03-field-display-kiosk.ps1            # 動作確認 (今すぐ表示)
..\..\console\windows-host\03-field-display-kiosk.ps1 -Install   # ログオン時の自動表示を登録 (EdgeBox の自動起動も設定)
```

既定は **左 = EdgeBox のコンソール (全画面) / 右 = 通常の Windows デスクトップ**。
起動中はサインインと同時に左画面だけを「Edge Box 起動中」で覆い、コンソールが全画面になってから消える (右画面は覆わない。途中の窓は見せない)。
右画面に管理画面のブラウザを出したい場合は『設定』の[画面表示]タブで URL を入れる (再登録は不要)。
登録名が EdgeBox でなくても (旧名称のままでも)、接続されたディスクを使って対象の登録を自動で見つける。

電源 ON → ログオンだけで「左 = EdgeBox 全画面 / 右 = Windows」になる
(CPU 分割が full のときは、起動タスクが EdgeBox を固定してから起動する。表示側はそれを待つ)。

コンソール表示は **閉じずに残る** (既定)。閉じてほしい場合だけ『設定』の[画面表示]で
「自動で閉じる」をオンにできる (閉じても EdgeBox は動き続ける)。
全画面時に上部へ出る接続バー (「localhost 上の EdgeBox」の帯) は常に消す。
左画面は**見張り役が固定**する: 全画面が外れたら (最小化も含む) 約 1 秒で戻し、
左に出てきた他の窓は右画面へ移し、コンソール窓が閉じられたら立ち上げ直す。
自分で解除するには ESC を 1 秒長押しか Alt+F11 (Windows 側を操作しているときに効く。コンソール内にフォーカスがあるとキーは EdgeBox に渡る)。
自分で解除したときは自動で戻さない。再固定は Alt+F11。
左画面を一時的に Windows で使うときは Ctrl+Alt+K を 1 秒長押しでコンソールを収納 (窓を閉じる。EdgeBox は動き続ける)、もう一度長押しで全画面に戻す。
戻している間は左画面を「画面表示を戻しています」の黒い画面で覆うため、組み立て中の小さい窓は見えず、覆いが外れた時点で全画面になっている (数秒かかる。右画面はそのまま使える)。
電源 ON のときの覆いは「Edge Box 起動中」。どちらの文字も同じ仕組み (覆い) で、EdgeBox 自体は動いたまま。
Windows の「メイン ディスプレイ」は右のモニターにしておく。

### ワンクリックで EdgeBox 単独起動 (04-reboot-to-field-native.ps1)

```powershell
..\..\console\windows-host\04-reboot-to-field-native.ps1 -Setup   # 初回のみ: UEFI 起動エントリを選択・デスクトップにショートカット作成
```

以後はデスクトップの『Edge Box 単独起動』をダブルクリック → EdgeBox を安全停止 →
再起動して EdgeBox がネイティブ単独起動する (F8 連打は不要)。
UEFI の「次回のみ起動先指定 (bootsequence)」を使うため 1 回で消費され、
**EdgeBox 利用後に次へ電源を入れると自動的に Windows に戻る** (戻し操作なし)。

### サインイン画面の省略 = 電源 ON で直接デスクトップへ (06-auto-logon.ps1)

```powershell
.\06-auto-logon.ps1 -Setup   # デスクトップに『自動サインイン設定』アイコンを作成
.\06-auto-logon.ps1          # PowerShell 上で対話設定する場合
```

ロック画面とパスワード入力を省略し、電源 ON から一気にデスクトップまで進む。
これで「電源を入れるだけ」で **EdgeBox 自動起動 → 自動サインイン → 左右モニターへの自動表示 (03)**
まで人の操作なしにそろう。スリープ・スクリーンセーバー復帰時のパスワード要求も外れる。

アカウント名とパスワードは、デスクトップの『自動サインイン設定』アイコンから
いつでも変更できる (Windows のパスワードを変えたときはここで設定し直す)。
チェックを外して保存すれば元のサインイン画面ありに戻る (`-Disable` でも同じ)。

パスワードは Windows の LSA 秘密領域に保存する (Sysinternals Autologon と同じ方式)。
レジストリへの平文保存は行わない。

> ⚠️ 電源を入れた人は誰でも Windows を操作できる状態になる。PC の設置場所が
> 管理されていることが前提。Win+L による手動ロックは今までどおり使える。

### 統合設定コンソール (08-settings-console.ps1) ← おすすめ

```powershell
.\08-settings-console.ps1 -Setup   # デスクトップに『設定』アイコンを作成
```

タブ切り替えで全設定を 1 画面にまとめたもの:
[画面表示] [自動サインイン] [起動と見た目]。
以後の設定変更はデスクトップの『設定』アイコンだけで完結する
(旧『Edge Box表示設定』『自動サインイン設定』アイコンは自動で置き換え)。

### 起動時の見た目を黒でそろえる (07-boot-appearance.ps1)

```powershell
.\07-boot-appearance.ps1            # 設定 (-Disable で全部元に戻る)
```

ロック画面を飛ばし、サインイン画面を無地の暗色 + アカウント名非表示にし、
デスクトップの壁紙を黒一色にする。起動中スプラッシュ (03 の -Install で自動登録)
と合わせると、電源 ON から EdgeBox の画面が出るまでほぼ黒い画面でつながる。

> 注意: アカウント名を隠すため、手動サインイン時は名前も自分で入力することになる。

### 起動時「別のプロセスが使用中」(0x80070020) で失敗するとき

物理ディスクを開くには、Windows 側でオフラインにし、接続先を対象の EdgeBox だけにする必要があります。

```powershell
..\..\console\windows-host\02-start-field-vm.ps1 -Repair     # 二重接続の削除・オフライン化を自動で行い、原因を表示
wsl --unmount \\.\PHYSICALDRIVE0    # WSL が掴んでいる場合 (その後 wsl --shutdown)
```

同じディスクを別の登録先が使用している場合は、旧構成の登録が残っていないか確認します。対象と接続先を特定できるまで、接続の解除や登録の削除は行わないでください。

### ワンクリックで再起動 / 左画面に表示 (10-restart-edgebox.ps1)

```powershell
..\..\console\windows-host\10-restart-edgebox.ps1 -Setup   # 『Edge Box 再起動』『Edge Box 画面』のアイコンを作成
```

アイコン用のタスクは「時間制限なし・多重起動可」で登録する (表示処理が見張り役などの常駐プロセスを残すため、
タスクは「実行中」のままになる。旧設定のままだと 1 時間後に常駐プロセスごと止められ、
「実行中」の間はアイコンを押しても何も起きない)。旧版で作ったアイコンは `-Setup` を一度やり直すか、
表示処理が動いたときに設定だけ自動で直る。

『Edge Box 再起動』は正常シャットダウン → (full なら CPU グループに固定) → 起動 → 画面表示 (強制電源断はしない)。
『Edge Box 画面』は左画面にコンソールを全画面で出し、自動では閉じない。
コンソール窓は既定では閉じない (閉じる設定にした場合も EdgeBox は動き続ける)。

### 画面が黒いまま操作できないとき (99-fix-black-screen.ps1)

```
..\..\console\windows-host\fix-black-screen.cmd をダブルクリック   ※管理者にしないこと
```

起動中スプラッシュ・黒背景の残骸を閉じ、デスクトップ (explorer.exe) が止まっていれば
起動し直す。EdgeBox や CPU 割り当てには触れないため、いつ実行しても安全。

### 勧誘画面・右下の通知・スリープを止める (13-quiet-windows.ps1)

```powershell
.\13-quiet-windows.ps1            # 止める (サインアウト → サインインで反映)
.\13-quiet-windows.ps1 -Status    # 今の状態
.\13-quiet-windows.ps1 -Disable   # 元に戻す
```

サインイン直後や更新のあとに全画面で出る「PC のセットアップを完了しましょう」、更新後の「ようこそ」、
「ヒントと提案」、機能更新後の「プライバシー設定」画面を止める。あわせて右下の通知 (トースト) を、
アプリ・Windows セキュリティ・Windows Update の再起動の予告まで含めてすべて止め、通知センターも無効にする。
いまのアカウントと、この PC に読み込まれている全アカウントに入れる。
あわせて電源プラン「Edge Box 常時稼働」を作って切り替え、スリープ・休止状態に入らないようにし、休止状態そのものを無効化、
電源ボタン/スリープボタンを「何もしない」にする (4 秒以上の長押しによる強制電源断だけは残る)。
再起動そのもの (Windows Update の自動再起動) は 12-windows-update.ps1 が止める。
両方を実行すると「どんな理由でも勝手に再起動・シャットダウン・スリープしない」状態になる。
PC を止めるときは『全部シャットダウン』を使う。

### Windows Update とホストの自動再起動を抑止する

```powershell
.\12-windows-update.ps1            # 手順12を適用
.\12-windows-update.ps1 -Status    # 未適用・競合・再起動待ちを確認
.\12-windows-update.ps1 -UpdateNow # Microsoft Update カタログを開く
.\12-windows-update.ps1 -UpdateNow -PackagePath "C:\Updates\update.msu"
.\12-windows-update.ps1 -Restore   # バージョン固定・先送りだけ解除
```

手順12は Windows Update の自動更新を無効にし、更新サービスと、検出した更新オーケストレーターの再起動タスクを停止・無効化します。SYSTEM の維持タスクが Windows 起動時と、毎日 12:00 から 1 時間ごとに再確認します。

手順12が止める自動再起動の経路:

| 経路 | 対策 |
| --- | --- |
| Windows Update の自動インストール → 再起動 | 自動更新を無効 (`NoAutoUpdate`)、更新サービス `wuauserv` を停止・無効、サインイン中は自動再起動しない、予約時刻の強制再起動をしない |
| 更新オーケストレーターの予約タスク | `Reboot_AC` / `Reboot_Battery` / `USO_UxBroker` / `Schedule Wake To Work` などを無効化。管理者では変更できないタスクは SYSTEM の維持タスクで無効化 |
| 更新の修復機能が更新サービスを戻す | 修復サービス `uhssvc` / `sedsvc` があれば停止・無効。戻されても 1 時間以内に維持タスクが再適用 |
| 夜間の自動メンテナンス・更新のためのスリープ解除 | 自動メンテナンスのスリープ解除・更新の電源管理・ウェイクタイマーをポリシーで禁止 (電源プランより優先) |
| ドライバー更新 | 品質更新でのドライバー配信を停止 |
| それでも更新が入った場合 | アクティブ時間を 6:00〜24:00 に固定 (Windows の上限 18 時間) |
| システム障害 (ブルースクリーン) | 自動再起動しない (`AutoReboot=0`)。画面は止まったまま残る |
| サービス障害時の回復動作・shutdown /r の予約タスク | 「コンピューターを再起動」を「サービスを再起動」に置き換え、自動トリガーを停止 |

確認方法:

```powershell
.\12-windows-update.ps1 -Status      # すべて適用済みなら「…を確認しました。」で終了コード 0
..\..\console\windows-host\shutdown-diagnostics.ps1 -Days 30  # 再起動・終了を要求したプロセスと異常終了の記録
```

`shutdown-diagnostics.ps1` は、再起動のたびに要求元のプロセスを表示します。Windows Update 関連のプロセスには ★ が付きます。★ の行が出たら `-Status` の結果と一緒に知らせてください。

止められないもの: 停電・電源ケーブルの抜け・電源ボタン 4 秒長押し、ハードウェア障害による瞬断、組織の GPO・MDM が設定した更新期限 (手順12が報告)、管理者が手動で実行した再起動、管理者権限で動くほかのソフト (メーカー製の更新ツールなど) が直接要求する再起動。最後のものは `shutdown-diagnostics.ps1` で要求元が分かります。権限で拒否された設定、組織の更新期限、既に保留中の再起動はログで確認してください。

維持タスクは `Program Files\EdgeBox-WindowsUpdate-Lock` の版別フォルダーから動作します。パッケージ更新後は手順12を再実行して、管理者が保護された配置先と維持タスクを更新してください。定期処理が一般サービス・予約タスクを再修復するのは、手順12で変更・確認済みの対象が以前と同じ設定に戻った場合です。新たに見つかった対象や確認できない設定はログに記録します。

組織が設定した更新期限に達すると、Windows はアクティブ時間や自動更新設定に優先して再起動を実施する場合があります。手順12が期限を報告したときは、管理元の GPO・MDM で期限を解除して再確認してください。[Microsoft の更新期限の説明](https://learn.microsoft.com/en-us/windows/deployment/update/wufb-compliancedeadlines)

手動更新には対象の Windows 11 に対応する単一の `.msu` を指定します。保護を確認してから `Add-WindowsPackage -NoRestart -PreventPending` で適用します。終了コード `3010` は手動再起動待ちです。[Microsoft の Add-WindowsPackage リファレンス](https://learn.microsoft.com/en-us/powershell/module/dism/add-windowspackage)

### BIOS の Fast Boot について

起動をさらに速くしたくなっても、**ASUS BIOS の Fast Boot は有効にしない**こと。
起動時のキー入力受付が省略され、切り分けに使う **F8 (起動デバイス選択) や BIOS 設定に
入れなくなる**ため、上記の切り分けフロー①が使えなくなる。
