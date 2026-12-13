# お客様用 と 初期設定用 の分け方

このリポジトリのファイルは、次の 3 種類に分けて一覧にしています。どのファイルも必ずどれか 1 つだけに入ります (`tests/test_deploy_lists.py` で確認)。

| 一覧 | 中身 | お客様 PC |
|---|---|---|
| [customer-files.txt](customer-files.txt) | **CPU割り当て コンソール (CNCSCREEN CORE SPLIT)** と、Edge Box (FsBP) を動かすのに必要な部品 | **残す** |
| [initial-setup-files.txt](initial-setup-files.txt) | システムの設定を変える部分 (一括セットアップ、Hyper-V・VM 作成、自動サインイン、自動再起動の禁止、通知抑止、更新ツールなど) | 初期設定で使い、**すぐ消す** |
| [dev-files.txt](dev-files.txt) | 説明書、テスト、配布ツール、復旧ツール、UI プレビューなど | **置かない** (GitHub にだけ置く) |

フォルダーの場所は変えていません。各スクリプトはお互いを同じ相対位置で探し、登録済みのタスクやアイコンも今のパスを指しているため、場所を動かすと既存の PC と `update.ps1` が壊れるからです。

## お客様 PC での手順

1. 一式をそのまま **最終的な置き場所** (例: `C:\double-os-boot`) に展開します。
   タスクとアイコンは「セットアップを実行した場所」を指して登録されるので、別の場所で実行してから移動してはいけません。
2. `setup\00-check-all.cmd` (全体診断) の指示どおりに `setup\01-…cmd`〜`08-…cmd` をクリックし、「すべての手順が終わっています」と出るまで進めます (FsBP は未インストールでも構いません)。
3. 管理者の PowerShell で、消す予定を確認します。何も変更しません。
   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File C:\double-os-boot\deploy\remove-setup-files.ps1
   ```
4. 一覧に問題がなければ `-Execute` を付けて実行します。
   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File C:\double-os-boot\deploy\remove-setup-files.ps1 -Execute
   ```
   - 消すのは `initial-setup-files.txt` と `dev-files.txt` に載っているものと、更新用トークン `update-token.txt` だけです。
   - PC ごとに作られた設定・ログ (`cpu-partition.json`、`display-config.json`、`tools\CpuGroups.exe` など) は残ります。
   - 消すファイルを実行先にしているタスクと、それを指すデスクトップのアイコン (『設定』『Edge Box 起動』) も外します。
   - お客様用のファイルが 1 つでも足りないとき、または一括セットアップが途中のときは、何も消さずに止まります。
   - 最後に `deploy` フォルダー自体も消えます。

残るもの: `windows-cpu-partition\` (コンソール本体) と `windows-host\` の一部 (Edge Box の起動・表示・非表示・再起動・シャットダウン)。

## 消したあとに動かなくなるもの (注意)

| 機能 | 理由 | 対処 |
|---|---|---|
| `update.cmd` による更新 | 更新すると消したファイルが全部戻るため、更新ツール自体を消します | 更新するときは初期設定と同じ流れ (一式を上書き → 必要な手順 → 削除) で行う |
| 『設定』『Edge Box 起動』アイコン | 自動サインイン変更・VM 作成を含むため初期設定用に分類。削除時にアイコンとタスクも外します。コンソールの「ショートカットを作り直す」でも作られません | 必要なら初期設定用一式を一時的に戻す |
| `12-windows-update.ps1 -Status` / `-UpdateNow` | スクリプト自体は消えます | `C:\Program Files\EdgeBox-WindowsUpdate-Lock\<版>\12-windows-update.ps1 -Status` で同じ確認ができます |

### 消しても動き続けるもの

- **自動再起動の禁止 (毎時の維持タスク `EdgeBox-WindowsUpdate-Lock`)**: 手順 01 (01-windows-update-lock.cmd) の実行時に必要なファイルを `C:\Program Files\EdgeBox-WindowsUpdate-Lock\` へコピーし、タスクはそちらを実行します。リポジトリ側を消しても止まりません。
- **起動ごとの CPU 固定 (`CpuPartition-Boot` / `CpuPartition-Watch`)**、**サインイン時の Edge Box 裏起動 (`EdgeBox-Display-Kiosk`)**、『Edge Box 画面』『Edge Box 非表示』『Edge Box 再起動』『全部シャットダウン』『CPU割り当て』『Edge Box 監視』: どれもお客様用のファイルだけで動きます。
- **コンソールの「ショートカットを作り直す」** (SETTING): setup を通さず、残っているスクリプトから『Edge Box 画面』『Edge Box 非表示』『Edge Box 再起動』『全部シャットダウン』『CPU割り当て』『Edge Box 監視』のアイコンとタスクを作り直します。
- Hyper-V、VM、自動サインイン、通知・スリープ抑止などの Windows 側の設定はそのまま残ります (スクリプトを消しても設定は戻りません)。

## 一覧を変えるとき

新しいファイルを追加したら、3 つの一覧のどれかに 1 行足します。お客様用のスクリプトが初期設定用のスクリプトを読み込むようにすると、テストが失敗して知らせます。
