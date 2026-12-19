# コンソール (CORE SPLIT) — お客様 PC に残すフォルダー

初期設定が終わったお客様 PC には、このフォルダーだけを残します。ふだんはデスクトップのアイコンを使い、アイコンが無いときや動かないときはここのバッチをダブルクリックします。

| クリック | すること | デスクトップのアイコン |
|---|---|---|
| `01-core-split.cmd` | CORE SPLIT (CPU割り当て) のコンソールを開く | 『CPU割り当て』 |
| `02-edgebox-show.cmd` | Edge Box の画面を表示する (全画面は ESC で解除) | 『Edge Box 画面』(Ctrl+Alt+E) |
| `03-edgebox-hide.cmd` | Edge Box の画面を閉じる (Edge Box は動いたまま) | 『Edge Box 非表示』(Ctrl+Alt+H) |
| `04-edgebox-restart.cmd` | Edge Box を正常に再起動する | 『Edge Box 再起動』 |
| `05-shutdown-all.cmd` | Edge Box を正常終了してから Windows を終了・再起動する | 『全部シャットダウン』 |
| `06-edgebox-monitor.cmd` | Edge Box 監視 (コアごとの負荷) を開く | 『Edge Box 監視』 |
| `07-edgebox-native-boot.cmd` | 次の 1 回だけ Edge Box を単独で起動する (その次は Windows に戻る) | |
| `08-fix-black-screen.cmd` | 画面が黒いまま操作できないときに復旧する | |
| `09-edgebox-backup.cmd` | [Edge Box のバックアップ・復元](backup/README.md) を開く | CORE SPLIT の **BACKUP** または **Ctrl+B** |
| `10-fsbp.cmd` | Edge Box (FsBP) の管理画面を開く・接続先 IP を変更する | |

- アイコンを消してしまったら、`01-core-split.cmd` → SETTING →「ショートカットを作り直す」で作り直せます (初期設定フォルダーを消したあとでも使えます)。
- Windows の終了に時間がかかった理由は `windows-host\shutdown-diagnostics.ps1` で確認できます。
- 自動再起動の禁止は `C:\Program Files\EdgeBox-WindowsUpdate-Lock\` に入っていて、このフォルダーとは別に動き続けます。状態は `C:\Program Files\EdgeBox-WindowsUpdate-Lock\<版>\12-windows-update.ps1 -Status` で確認できます。

## FsBP の管理画面

`10-fsbp.cmd` の初期値は `192.168.0.205` です。別の IP を使う場合は、FsBP 本体で設定した IPv4 を入力して **保存** します。**既定値に戻す** で初期値を保存できます。設定は Windows ユーザーごとに `%LOCALAPPDATA%\EdgeBox\fsbp-ip.txt` に保存します。右画面の表示設定、FsBP 本体の IP、EdgeBox の LAN 設定は変更しません。

**管理画面を開く** を押して Windows の管理者確認に応じると、EdgeBox が起動中か、LAN に接続済みか、報告された IP が保存した接続先と一致するかを確認し、既定のブラウザーで HTTPS 接続します。未接続の隔離起動中は開けません。同じ IP の別の機器に接続しないよう、通常運用前にアドレスの重複がないことを確認してください。

## 中身

- `windows-cpu-partition\` — CORE SPLIT コンソール本体、監視画面、起動ごとの CPU 固定 (タスク `CpuPartition-Boot`)、アプリのコア固定。PC ごとの設定 (`cpu-partition.json` など) と `tools\CpuGroups.exe` もここに置かれます。
- `windows-host\` — Edge Box の起動・表示・非表示・再起動・シャットダウン (サインイン時の裏起動タスク `EdgeBox-Display-Kiosk` など)。PC ごとの表示設定 (`display-config.json`) もここに置かれます。
- FsBP がまだインストールされていない (Edge Box のストレージが空の) あいだは自動起動を保留し、インストールされると自動で起動します。
