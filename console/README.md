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

- アイコンを消してしまったら、`01-core-split.cmd` → SETTING →「ショートカットを作り直す」で作り直せます (初期設定フォルダーを消したあとでも使えます)。
- Windows の終了に時間がかかった理由は `windows-host\shutdown-diagnostics.ps1` で確認できます。
- 自動再起動の禁止は `C:\Program Files\EdgeBox-WindowsUpdate-Lock\` に入っていて、このフォルダーとは別に動き続けます。状態は `C:\Program Files\EdgeBox-WindowsUpdate-Lock\<版>\12-windows-update.ps1 -Status` で確認できます。

## 中身

- `windows-cpu-partition\` — CORE SPLIT コンソール本体、監視画面、起動ごとの CPU 固定 (タスク `CpuPartition-Boot`)、アプリのコア固定。PC ごとの設定 (`cpu-partition.json` など) と `tools\CpuGroups.exe` もここに置かれます。
- `windows-host\` — Edge Box の起動・表示・非表示・再起動・シャットダウン (サインイン時の裏起動タスク `EdgeBox-Display-Kiosk` など)。PC ごとの表示設定 (`display-config.json`) もここに置かれます。
- FsBP がまだインストールされていない (Edge Box のストレージが空の) あいだは自動起動を保留し、インストールされると自動で起動します。
