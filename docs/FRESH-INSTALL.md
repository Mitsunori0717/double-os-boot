# 新しい PC への導入

完成版 ZIP を展開し、Windows の一括導入には同梱の `EdgeBox-Setup-2026.11.19.2.exe` を開きます。EXE は管理者権限でファイルを配置してセットアップを開始します。手動で導入するときは、内側の `EdgeBox-Recovery-2026.11.19.2-source.zip` を展開して次の手順に進みます。

## Windows 11 とディスクの準備

Windows 11 と Edge Box は別々の物理ディスクに置きます。どちらのディスクかは、Windows のディスク番号ではなく、型番・取り付け位置・シリアル番号で決めます。ディスク番号は起動時に見つかった順に振られるため、ディスクの追加、取り付け位置の変更、BIOS の更新で入れ替わることがあります。セットアップも番号ではなく、ディスクの一意 ID・容量・シリアル番号で Edge Box のディスクを追跡します。

手順書のディスク番号は現行機の表示例です (Edge Box = ディスク 0、Windows 11 = ディスク 1)。新しい PC で番号が異なっても、型番とシリアル番号が記録と一致していれば問題ありません。

1. Edge Box 導入済みのディスクはそのまま使い、Windows 11 用に別の SSD を用意します。
2. Windows 11 用の SSD は、Edge Box のディスクと型番の違うものを選びます。F8 の起動メニューや `Get-Disk` には型番が表示されるため、名前で見分けられます (現行機は Edge Box が KIOXIA、Windows 11 が SanDisk)。
3. どの取り付け位置にどちらのディスクを付けたかを、型番・シリアル番号と一緒に記録します。
4. Windows 11 のインストール中は、Edge Box のディスクを取り外します。BIOS で取り付け位置ごと無効にできる機種では、無効化でもかまいません。
   2 台つないだまま入れると、Windows の起動用ファイル (EFI システムパーティション) が Edge Box のディスクに書き込まれることがあります。Edge Box のディスクが先に認識される構成では特に起きやすくなります。書き込まれると、無改造で使う前提の Edge Box のディスクが変更され、Windows はそのディスクなしでは起動できなくなります。セットアップもそのディスクを Windows のシステム用ディスクと判定し、Edge Box として使いません。
5. インストール後に Edge Box のディスクを戻し、BIOS の起動順の先頭を Windows Boot Manager にします。F8 の起動メニューで Edge Box を単独起動できるように、Fast Boot は有効にしません。
6. 管理者として開いた Windows PowerShell で次を実行します。Windows 11 のディスクだけ `IsBoot` と `IsSystem` が True で、Edge Box のディスクは両方とも False であることを確認します。シリアル番号は手順 3 の記録と照合します。

   ```powershell
   Get-Disk | Format-Table Number, FriendlyName, SerialNumber, @{n='SizeGB';e={[int]($_.Size/1GB)}}, IsBoot, IsSystem
   ```

   Edge Box のディスクが True の場合はセットアップに進みません。Edge Box のディスクを外して Windows 11 を入れ直します。Edge Box のディスクに書き込まれたファイルは手作業で削除せず、扱いをメーカーに確認します。

## セットアップ

1. [ルート README](../README.md) の必要環境と [セットアップ詳細](../setup/README.md) を確認します。上の「Windows 11 とディスクの準備」を済ませた Edge Box 導入済みディスク、対象 LAN、正常終了できる保守時間を用意します。
2. ソース ZIP 全体をローカルディスクの新しいフォルダーへ展開します。`setup`、`windows-host`、`windows-cpu-partition` を分離しません。別 PC の `settings.json` をコピーしません。
3. `setup/check-status.cmd` で状態を確認します。「確認不能」の場合は管理者として確認します。
4. `setup-all.cmd` を実行します。必要ファイルの不足や保存機器 ID の不一致は設定変更前に解消します。既存 VM を再利用する場合は [明示選択の手順](../setup/README.md) に従います。
5. 一括・番号別のどちらも、要再起動で待機します。保守時間に収集を終了してから手動で再起動します。VM が正常終了できないときは作業を止め、強制終了しません。
6. `setup/logs` の最新 `summary.txt`・`results.json` と、再起動後の状態確認を見ます。CPU 完全分離が非対応の環境で「設定済み」と読み替えません。
7. [実機受入手順](HARDWARE-ACCEPTANCE.md) に沿って、表示、正常停止、自動起動、Edge Box の動作と認証を確認します。

ソース一式の再配置では端末固有設定を維持します。実機の設定解除は個別機能の文書にある解除コマンドを使い、ディスクや VM の自動削除で代用しません。
