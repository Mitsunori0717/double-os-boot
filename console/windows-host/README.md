# 構成B: Windows + Edge Box の同時起動

Linux 側が **Edge Box** (メーカー製の専用機システム。署名検証付きの
改造不可イメージ) である構成です。Edge Box は土台 (ホスト) 役にできないため、
主構成 (`baremetal/`) とは役割を反転し、**Windows を土台にして EdgeBox を同時起動**します。

```
Windows 11 Pro (ネイティブ動作 = メイン業務はフルスピード)
 ├─ 左モニター : Edge Box のコンソールを全画面で固定表示 (見張り役が常に維持)
 ├─ 右モニター : 通常の Windows デスクトップ (メイン業務・Edge Box 専用アプリ)
 ├─ CPU        : P コア 8 = Windows / E コア 12 = Edge Box に完全分離 (既定) (windows-cpu-partition)
 └─ EdgeBox
      ├─ Edge Box の物理ディスクを無改造のまま起動 (コピー・変換なし)
      └─ 外部スイッチ経由で工場ラインの機械と通信
```

## 完成形 (電源 ON からの流れ)

1. 電源 ON → 自動サインイン (省略可)
2. CPU 分割の起動タスクが Edge Box を E コアに固定してから Edge Box を起動
3. サインイン後は Windows のデスクトップを表示し、Edge Box (FsBP) は裏で起動する (`03-field-display-kiosk.ps1 -Background`)。
   接続画面をタスクバーに最小化しておく設定も選べる
4. 画面を見たいときはデスクトップの **Edge Box 画面** または **Ctrl+Alt+E** を使う。既定では左画面に全画面で表示する
5. 全画面のコンソールが前面のときに **ESC** を押すと全画面を解除する (その ESC は Edge Box には渡さない)。
   自分で解除したときは自動で戻さない (戻すには『Edge Box 画面』か Alt+F11)
6. 画面を閉じるときは **Edge Box 非表示** (キー: **Ctrl+Alt+H**)。Edge Box は動いたまま
7. アイコンを消してしまったら、『CPU割り当て』(CORE SPLIT) の SETTING →「ショートカットを作り直す」 か `setup\08-shortcuts.cmd` で
   デスクトップにまとめて作り直せる

旧版の登録 (サインイン時に起動中画面と全画面表示を出す) は、更新後の最初のサインイン時か、
『Edge Box 画面』を一度押したときに、自動で裏起動の登録へ切り替わります。

### FsBP の接続画面を最小化しておく場合

「Edge Box 表示設定」の「操作」で「サインイン時に接続画面を最小化し、Ctrl+Alt+E で通常のウィンドウに戻す」をオンにして保存します。
この設定は PC ごとの `display-config.json` の `ConsoleStartMinimized` に保存します。既定はオフです。

オンにすると、サインイン後に Edge Box の稼働を確認して、接続画面を最小化します。
**Edge Box 画面** または **Ctrl+Alt+E** で同じ接続を復元します。窓を閉じていた場合は、新しい接続窓を開きます。
この操作では全画面固定と黒い背景を使わず、ほかの接続先のウィンドウには触れません。
表示の確認に使うのは「Edge Box 画面」です。「Edge Box 再起動」は EdgeBox 自体を再起動します。

### アイコンで操作できても Ctrl+Alt+E または Ctrl+Alt+H が効かない場合

エクスプローラーのキー割り当てが効かない PC では、表示・非表示用のタスクの登録後、通常の Windows PowerShell で
このフォルダーを開いて `.\10-restart-edgebox.ps1 -InstallConsoleHotkey` を実行します。
現在のユーザーのスタートアップに「Edge Box 画面キー」を追加し、アイコンのキー割り当てを解除します。
サインイン中は Windows のホットキー通知を待ち、Ctrl+Alt+E で表示、Ctrl+Alt+H で接続画面を閉じます。Edge Box は動き続けます。
アイコンを作り直してもこの設定は維持されます。旧版の画面キーを使っていた場合は、サインインし直すと両方のキーが有効になります。
この設定を戻すには、スタートアップから「Edge Box 画面キー」を削除してショートカットを作り直し、サインインし直します。

## 主構成との違い

| 観点 | 主構成 (baremetal/) | この構成 (windows-host/) |
|---|---|---|
| 土台 | Linux (Ubuntu) | Windows 11 Pro |
| ネイティブ側 | Linux | **Windows (重い業務側が素で動く)** |
| CPU 分割 | isolcpus + vcpupin | **[../windows-cpu-partition/](../windows-cpu-partition/README.md)** の full モード (minroot + CPU グループ)。同格の完全分離 |
| GPU | 2 系統必要 | **1 系統でよい** (Edge Box は画面をネットワーク経由で提供するため) |
| 切り分け | GRUB でネイティブ比較 | UEFI 起動メニュー (F8) で Edge Box をネイティブ起動して比較 |

## 前提

- Windows 11 **Pro** (EdgeBox に必要な Windows の機能を有効にしておく)
- Edge Box と工作機械の接続が **Ethernet (LAN)** であること (この構成では USB 機器を EdgeBox に直接接続できません)
- モニター 2 枚。Windows の「メイン ディスプレイ」は右のモニターにしておく
- Windows 11 と Edge Box は別の物理ディスク。Windows 11 のインストール中は Edge Box のディスクを外し、
  ディスクは番号ではなく型番とシリアル番号で見分ける ([../../dev/docs/FRESH-INSTALL.md](../../dev/docs/FRESH-INSTALL.md))
- ⚠️ **Windows 上での EdgeBox イメージの動作はメーカーサポート外です。** ライセンスや機器認証が
  ハードウェアに紐付いている場合、起動しても機能しない可能性があります。
  ディスクは無改造なので、その場合はネイティブ起動運用に戻せます (下記)

## 導入

新規 PC への導入は **[../../dev/docs/FRESH-INSTALL.md](../../dev/docs/FRESH-INSTALL.md)** (①から順に) が最短です。
要点だけ:

```powershell
# 1. EdgeBox に必要な Windows の機能を有効化 (未実施の場合。要再起動)
Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V-All

# 2. Edge Box の作成と起動 (おまかせ。外部スイッチがまだ無い新規 PC の初回だけ -NetAdapterName を付ける)
cd C:\double-os-boot\windows-host
.\00-field-launcher.ps1 -NetAdapterName "<Get-NetAdapter の Name>"

# 3. 自動化とアイコンの登録
.\03-field-display-kiosk.ps1 -Install   # ログオン時の自動表示 + Edge Box の自動起動
.\08-settings-console.ps1 -Setup        # 『Edge Box設定』
.\10-restart-edgebox.ps1 -Setup         # 『Edge Box 再起動』『Edge Box 画面』
.\00-field-launcher.ps1 -Setup          # 『Edge Box 起動』
.\05-shutdown-all.ps1 -Setup            # 『全部シャットダウン』
.\06-auto-logon.ps1 -Setup              # 『自動サインイン設定』(任意)
powercfg /h off                         # 高速スタートアップ無効

# 4. CPU の完全分離 (別フォルダ)
..\windows-cpu-partition\setup.cmd      # ダブルクリック → 『CPU割り当て』で [この内容で適用] → 再起動
```

`field-start.cmd` (= `00-field-launcher.ps1`) は、既存 Edge Box の検出 → 競合の片付け →
(無ければ) 作成 → 起動 → コンソール表示 まで自動で進みます。ディスクの中身には一切触れません。
登録名が EdgeBox でなくても、Edge Box のディスクを持つ登録を自動で見つけます。

## 画面表示 (03-field-display-kiosk.ps1)

| 画面 | 既定の動き |
|---|---|
| 左 | Edge Box のコンソール (vmconnect) を**全画面**で表示。上部の接続バー (「localhost 上の Edge Box」の帯) は消す |
| 右 | **通常の Windows デスクトップ** (起動中も覆わない) |
| 起動中 | サインインと同時に左画面だけを「Edge Box 起動中」の黒い画面で覆い、コンソールが全画面になってから消える (途中の窓は見せない) |

右画面に管理画面のブラウザを出したい場合だけ、『Edge Box設定』の [画面表示] タブで URL を入れます (空欄 = デスクトップ)。

**左画面の見張り役** (左がコンソールのとき常に動作):

1. コンソールの全画面が外れたら (最小化も含む) 約 1 秒で左画面の全画面に戻す
   (判定は「枠なしの窓がモニターを覆っているか」。最大化しただけの窓は全画面とみなさない)
2. 上部の接続バーが出てきたら消す
3. 左画面に出てきた他の窓は右画面へ移す (アプリは必ず右画面から起動する)
4. コンソール窓そのものが閉じられたら、Edge Box が動いていれば左画面の表示を立ち上げ直す

自分で全画面を解除するには、**ESC を 1 秒長押し**するか、**Alt+F11** を押します
(Ctrl+Alt+Break を自分で押した場合も同じ扱い)。自分で解除したときは自動で戻しません。
再固定は **Alt+F11** です (キーは設定ファイルの `LeftGuardHotkey` で変更可)。

**コンソールの収納 ⇔ 全画面** (左画面を一時的に Windows で使うとき):
**Ctrl+Alt+K を 1 秒長押し**するとコンソールを収納して左画面を明け渡し、
もう一度長押しすると戻して左画面の全画面に固定し直します (キーは設定ファイルの `StowHotkey` で変更可)。
収納中は見張り役が自動で戻すことはありません (Alt+F11 でも戻せます)。

> 収納はコンソール窓を閉じる方式です (Edge Box は動き続けます)。戻すときは電源 ON 時と同じ流れで
> 表示を立ち上げ直す (保存設定で最初から全画面で開く) ため、左画面に全画面で出るまで数秒かかります。
> 最小化して戻す方式は、全画面のまま最小化すると戻したときに真っ白になり、普通の窓に戻してからでは
> 全画面への切り替えキーが効かないことがあったため、使っていません。

> **更新後に『Edge Box 再起動』『Edge Box 画面』が効かない / Ctrl+Alt+K が効かないとき**:
> 旧版のアイコン用タスクは「1 時間で停止・多重起動不可」の設定で、表示処理が残す見張り役のせいで
> タスクが「実行中」のままになり、アイコンを押しても何も起きませんでした (1 時間後には見張り役ごと止められる)。
> 管理者の PowerShell で `.\10-restart-edgebox.ps1 -Setup` を一度実行するとタスクを作り直します
> (以後は表示処理のたびに設定を自動で直すので、次回からは不要)。見張り役は表示処理を
> 立ち上げ直したときに入れ替わるため、更新直後は『Edge Box 画面』を一度押してください。

ESC 長押しの解除は、キーを離してから切り替えを送り、解除できたかを確かめて最大 4 回繰り返します
(全画面のときは本体の窓ではなく、モニターを覆っている窓を前面にしてから送る)。
それでも解除できない環境では、代わりにコンソール窓を閉じて左画面を明け渡します
(案内が出ます。Edge Box は動き続けます。再表示は Ctrl+Alt+K 長押しか Alt+F11)。

> キーは **Windows 側を操作しているとき** (右画面のアプリやデスクトップにフォーカスがあるとき) に効きます。
> コンソールの中にキー入力が入っている間は、vmconnect がキーを Edge Box へ渡して横取りするため、
> 見張り役からは見えません。その場合は右画面を一度クリックしてから押してください。
> 普通の ESC (短押し) は Windows のアプリでよく使うので、長押しだけを合図にしています。

全画面への切り替えは Ctrl+Alt+Break の送信で行い、送る前に映像の入力窓へキーボードフォーカスを
移します (Edge Box の起動直後はフォーカスが別の場所にあり、効かないことがあったため)。
接続が確立して映像の入力窓が出るまで待ってから送り、効くまで最大 12 回繰り返します。
記録は `display-log.txt`、設定は `display-config.json` (『Edge Box設定』で編集)。

**起動中の覆い (「Edge Box 起動中」の黒い画面)** は、サインインと同時に動くログオンタスク
(`EdgeBox-Display-Kiosk-Splash`、遅延なし) が左画面だけに出します。覆いは「最前面でフォーカスを取らない」窓なので、
コンソールの窓を開く・最大化する・全画面に切り替える途中の様子は覆いの下に隠れ、切り替えキーの邪魔もしません。
表示処理の本体は、覆いが出ているのを確かめてからコンソールを開き、全画面になったのを確かめてから覆いを外します。
旧版で登録したタスク (覆いが無い / 5 秒遅れ) は、表示処理のたびに自動で登録し直します (再登録の操作は不要)。
覆いを手で閉じたいときは ESC を 1 秒長押し。

モニターの大きさや窓の位置は、拡大率 (125% など) に関係なく実ピクセルで扱います。Edge Box の画面の解像度は
既定で「左のモニターに合わせる」で、Edge Box を起動するどの経路 (電源 ON・『Edge Box 再起動』・『Edge Box 画面』・
`02-start-field-vm.ps1`) でも起動の直前に反映します (実行中は変えられないため、次の停止時)。

## CPU の完全分離 (windows-cpu-partition)

CPU の分割は独立フォルダ **[../windows-cpu-partition/](../windows-cpu-partition/README.md)** が担当します
(ファイルも設定も共有しませんが、Edge Box を起動するときだけ順番を譲ります: 下記)。

- 既定は **full モード**: minroot で Windows を CPU 0-19 (P コア 8 + E コア 4) に封じ込め、
  CPU グループで Edge Box を CPU 16-27 (E コア 12、既定) に固定。**両方向とも構造的に混ざりません**
- Edge Box は E コア専用で最低 8 個。P コアは Windows 専用。Windows 側のアプリは 12 コアの中で個別指定可
- CPU グループは再起動で消えるため、起動タスクが起動のたびに作り直し、5 分ごとに確かめます
- **Edge Box を起動する経路 (電源 ON・『Edge Box 再起動』・『Edge Box 画面』・手動起動) はすべて、
  起動前に CPU グループへの固定を先に行います** (実行中は固定できないため)
- 成立したかは `cpu-partition.ps1` の現状表示 (「完全分割 成立」) で、各コアの動きは『Edge Box 監視』の区画ごとの色で確認できます

## ワンクリック操作 (デスクトップのアイコン)

| アイコン | 動き |
|---|---|
| **Edge Box 起動** | おまかせ起動 (field-start.cmd と同じ) |
| **Edge Box 再起動** | 正常シャットダウン → CPU グループに固定 → 起動 → 電源 ON と同じ画面表示。強制電源断はしない |
| **Edge Box 画面** | Ctrl+Alt+E で表示。最小化の設定が有効なら通常の接続窓を復元する。EdgeBox が止まっていれば起動してから表示する |
| **Edge Box 非表示** | Edge Box の画面 (コンソール・表示用ブラウザ) を閉じる。Edge Box は動いたまま。Ctrl+Alt+H |
| **Edge Box設定** | 全設定を 1 画面で: [画面表示] [自動サインイン] [起動と見た目] |
| **全部シャットダウン** | Edge Box だけ終了、Windows をシャットダウン、Windows を再起動、から選択 |
| **自動サインイン設定** | サインイン画面の省略の設定/解除 |
| **Edge Box 単独起動** | Edge Box を安全停止 → 再起動して Edge Box をネイティブ単独起動 (切り分け用。次回は自動で Windows に戻る) |
| **CPU割り当て** / **Edge Box 監視** | windows-cpu-partition の設定コンソール / リアルタイム監視 |

> 左のコンソール窓は**既定では閉じません**。閉じてほしい場合だけ『Edge Box設定』の [画面表示] で
> オンにできます (閉じても Edge Box は動き続けます)。
> 万一コンソール窓が消えても Edge Box は別物です: `Get-VM EdgeBox` が Running なら動いています。

## 更新のしかた

この配布 ZIP は全体を新しいフォルダーへ展開して更新します。自動更新スクリプトは ZIP に含めず、リポジトリ側に残しています。端末固有の設定を移す場合は同じ PC・同じ対象機器であることを確認してください。

## 画面が黒いまま操作できないとき (復旧ツール)

`fix-black-screen.cmd` をダブルクリック (または `.\99-fix-black-screen.ps1`)。
次を順に確認して直します。**管理者にしないでください** (デスクトップを通常権限で起動するため)。

1. 起動中スプラッシュ / 黒背景の残骸を閉じる (必要な場面だけ自動で昇格します)
2. デスクトップ本体 (explorer.exe) が止まっていれば起動し直す
3. Edge Box のコンソール窓の状態を報告 (`-CloseConsole` で閉じる。Edge Box は動いたまま)

| 見え方 | 正体 |
|---|---|
| 全面が黒く、クリックしても何も起きない | 起動中スプラッシュの残骸、または explorer が停止 |
| 黒いがアイコンだけ消えている・窓は前面に出る | コンソール表示用の黒背景の残骸 |
| アイコンもタスクバーも無い | explorer.exe が動いていない |

## ネイティブ起動に戻す (切り分け・撤退手順)

1. Edge Box を停止: `.\02-start-field-vm.ps1 -Stop`
2. 一時的にネイティブ起動したいだけの場合: PC を再起動し **F8** で Edge Box のディスクを選択
   (『Edge Box 単独起動』アイコンなら F8 連打は不要。Edge Box の定義は残したままで共存できます。**同時に両方から起動しないこと**)
3. 完全に元へ戻す場合:
   ```powershell
   ..\windows-cpu-partition\cpu-partition.ps1 -Undo   # CPU 分割を解除 (その後 1 回再起動)
   Remove-VM EdgeBox -Force
   Set-Disk -Number <番号> -IsOffline $false
   ```
   ディスクは無改造のため、これだけで導入前の状態に戻ります。

## スクリプト一覧

| ファイル | 役割 |
|---|---|
| `field-start.cmd` / `00-field-launcher.ps1` | おまかせ起動 (検出 → 片付け → 作成 → 起動 → 表示) |
| `01-create-field-vm.ps1` | Edge Box の作成 (物理ディスク直結・外部スイッチ) |
| `02-start-field-vm.ps1` | 起動 / 停止 / 状態 / 修復 (`-Repair`: 0x80070020 の解消) |
| `03-field-display-kiosk.ps1` | 画面表示の本体 (左の全画面・見張り役・起動中画面・ログオン時の自動表示 `-Install`) |
| `04-reboot-to-field-native.ps1` | 『Edge Box 単独起動』(UEFI の次回のみ起動先指定) |
| `05-shutdown-all.ps1` | 『全部シャットダウン』 |
| `06-auto-logon.ps1` | サインイン画面の省略 (LSA 秘密領域に保存。平文保存はしない) |
| `07-boot-appearance.ps1` | 起動時の見た目を黒でそろえる |
| `08-settings-console.ps1` | 『Edge Box設定』(統合設定コンソール) |
| `09-rename-to-edgebox.ps1` | 旧名称の登録を Edge Box に改名 (CPU 分割の設定も追従) |
| `10-restart-edgebox.ps1` | 『Edge Box 再起動』『Edge Box 画面』 |
| `11-io-passthrough.ps1` | 入出力の素通し: メモリの固定 + LAN の直結 (SR-IOV)。引数なし = 確認のみ / `-Apply` = 適用 |
| `13-quiet-windows.ps1` | 勧誘画面・右下の通知をすべて止め、スリープ/休止/電源ボタンも止める (`-Status` / `-Disable`)。自動再起動は `12-windows-update.ps1` と組で止める |
| `99-fix-black-screen.ps1` / `fix-black-screen.cmd` | 黒画面の復旧 |
| `SETUP-STEPS.md` | 手順書 (①〜⑩・運用ルール・切り分けフロー) |

## 入出力を素通しに近づける (11-io-passthrough.ps1)

CPU は完全分離で Edge Box 専用のコアの上で直接動いています。単独起動との違いは、
メモリの割り当て方と、ディスク・LAN の入出力が Windows 側を経由することです。
このうち **メモリの固定** と **LAN の直結 (SR-IOV)** は次の 1 本で確認・適用できます。

```powershell
.\11-io-passthrough.ps1            # 現状と「あと何が必要か」を表示 (何も変えない)
.\11-io-passthrough.ps1 -Apply     # メモリ固定 + SR-IOV を適用 (Edge Box を正常停止 → 適用 → 起動)
```

- **メモリの固定**: 動的メモリになっていれば、起動時の量で固定にします (`-MemoryGB 8` で量を指定可)。
  いま止めたくなければ `-Apply -AtNextStop` で予約すると、次に Edge Box が止まったとき
  (『全部シャットダウン』『Edge Box 再起動』、電源 ON 直後の起動処理) に停止中のすきまで反映します
- **SR-IOV**: LAN アダプターがハードウェアで持つ分身を Edge Box に直接渡します。有効になると
  Edge Box の通信が Windows 側の CPU を経由しません。条件は 3 つで、確認画面に ○× で出ます:
  1. BIOS で VT-d と SR-IOV が有効 (× のときは理由と BIOS の項目名を表示)
  2. Edge Box 用の LAN ポートのドライバーが SR-IOV 対応 (Intel I350 / X550 / I210 などのカードは対応。
     マザーボード内蔵の I225 / I226 / Realtek は非対応のことが多い)。カードを足したら
     `-Apply -NetAdapterName "<新しいポートの Name>"` でスイッチをそのポートに付け替えます (ケーブルも差し替え)
  3. スイッチが SR-IOV 有効で作られている (`-Apply` が同じ名前・同じ設定で作り直します。
     Windows 側の固定 IP は控えて戻します)
- Edge Box 側に対応ドライバーが無い場合は従来の経路のまま動き続けます (悪化はしません)。
  「Edge Box が実際に直結で通信中」が ○ になれば成功です
- ディスクの直結 (NVMe をまるごと渡す) は Windows Server 専用機能のため、Pro ではできません

## 注意

- Edge Box 稼働中、Edge Box のディスクは Windows からオフライン (不可視) です。オンラインに
  戻すのは Edge Box を削除・停止した後にしてください (同時アクセス防止)
- チェックポイント (スナップショット) は物理ディスクのため使えません
- Edge Box の起動画面で **Ctrl キーを押しっぱなしにしない**こと (機種によっては
  ファクトリーリセットが選択されます)
- **GPU を増設しても Edge Box には直結できません** (GPU 直結 = DDA は Windows Server
  専用機能)。Edge Box は画面をネットワーク越しに提供するため Edge Box 側に GPU は不要です
- BIOS の Fast Boot は有効にしないこと (F8 が使えなくなり、切り分けができなくなる)


## 起動中画面と終了時間

サインイン時の起動中画面は廃止しました。`03-field-display-kiosk.ps1 -Install` はサインイン時に `-Background` で Edge Box を裏で起動するタスクだけを登録し、旧版の起動中画面のタスク (`EdgeBox-Display-Kiosk-Splash`) は削除します。『Edge Box 再起動』と、見張り役がコンソールを立ち上げ直す間の覆いは従来どおりです。

この処理は Windows のサインイン後に表示します。BIOS・Windows 起動ロゴ・サインイン前の画面を覆うものではありません。右画面は覆いません。再起動後の実際の表示開始時間は PC の起動状態・モニター認識に依存します。

「全部シャットダウン」を実行すると、「Edge Box を終了しています」のウィンドウに経過秒数と停止後の動作が表示されます。ウィンドウを閉じても正常終了は続きます。Windows の終了または再起動を選んだ場合は、対象の EdgeBox と、ほかの登録済みシステムがすべて停止したことを再確認してから、選んだ操作を Windows に要求します。Edge Box だけ終了する場合は停止確認後に完了を表示します。

`shutdown-log.txt` に正常終了の要求時刻、EdgeBox 停止までの秒数、Windows の終了要求までの合計秒数を記録します。EdgeBox の正常終了は要求時点から既定 180 秒待ちます。停止を確認できない場合は、理由を表示して Windows の終了を中止します。

次の手動起動後、管理者の PowerShell から `powershell -NoProfile -ExecutionPolicy Bypass -File .\windows-host\shutdown-diagnostics.ps1` を実行すると、直近の終了時間を確認できます。Windows の System イベントで終了要求からカーネル終了、次回起動までを表示します。Diagnostics-Performance が記録したサービス終了やカーネルなどの所要時間と遅延サービス名、Edge Box の停止ログに残った計測値は、それぞれの記録時刻とともに表示します。既定の調査範囲は過去 90 日、各項目は最大 5 件です。

EdgeBox の強制終了は物理機の電源断に相当し、未保存データを失う可能性があります（[Microsoft の強制終了に関する説明](https://learn.microsoft.com/en-us/powershell/module/hyper-v/stop-vm?view=windowsserver2025-ps)）。Edge Box 内部のデータ保存・サービス停止自体は省略しません。
