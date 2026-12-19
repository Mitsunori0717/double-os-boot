# お客様 PC に残すもの・消すもの

リポジトリのファイルは次の 3 つの一覧に分けています。どのファイルも必ずどれか 1 つだけに入ります (`tests/test_deploy_lists.py` で確認)。

| 一覧 | 中身 | お客様 PC |
|---|---|---|
| [customer-files.txt](customer-files.txt) | `console` フォルダー: CORE SPLIT コンソールと Edge Box (FsBP) を動かす部品 | **残す** |
| [initial-setup-files.txt](initial-setup-files.txt) | `setup` フォルダー全体 (システムの設定を変える部分) と更新ツール | 初期設定で使い、**すぐ消す** |
| [dev-files.txt](dev-files.txt) | 説明書、テスト、配布ツール、復旧ツール、UI プレビューなど | **置かない** (GitHub にだけ置く) |

## お客様 PC での手順

1. 一式をそのまま **最終的な置き場所** (例: `C:\double-os-boot`) に展開します。タスクとアイコンは「実行した場所」を指して登録されるので、別の場所で設定してから移動してはいけません。
2. `setup\00-check-all.cmd` の指示どおりに `setup\01`〜`08` をクリックし、「すべての手順が終わっています」と出るまで進めます (FsBP は未インストールでも構いません)。
3. `setup\99-remove-setup.cmd` をダブルクリックします。消す予定の一覧が出るので、確認して `y` を入力すると消えます。
   - 消すのは `setup` フォルダー全体 (中のログも含む)、`update.cmd` / `update.ps1` / `filelist.txt`、開発用ファイル、更新用トークン `update-token.txt`、使われなくなった前の版のフォルダーです。
   - `console` フォルダーと、その中の PC ごとの設定 (`cpu-partition.json`、`display-config.json`、`tools\CpuGroups.exe` など) は残ります。
   - 消すファイルを実行先にしているタスクと、それを指すデスクトップのアイコン (『設定』『Edge Box 起動』) も外します。
   - `console` のファイルが 1 つでも足りないとき、または一括セットアップが途中のときは、何も消さずに止まります。前の版のフォルダーをまだタスクが使っているときは、そのフォルダーだけ残します。

## 消したあとに使えなくなるもの

| 機能 | 対処 |
|---|---|
| `update.cmd` による更新 | 更新するときは、初期設定と同じ流れ (一式を上書き → 診断どおりにクリック → 99 で削除) で行う |
| 『設定』『Edge Box 起動』アイコン | 自動サインインの変更・EdgeBox の登録を含むため初期設定側。必要なら初期設定一式を一時的に戻す |
| `12-windows-update.ps1 -Status` / `-UpdateNow` | `C:\Program Files\EdgeBox-WindowsUpdate-Lock\<版>\12-windows-update.ps1` で同じことができる |

## 消しても動き続けるもの

- **自動再起動の禁止** (毎時の維持タスク `EdgeBox-WindowsUpdate-Lock`): 手順 02 の実行時に必要なファイルを `C:\Program Files\EdgeBox-WindowsUpdate-Lock\` へコピーし、タスクはそちらを実行します。
- **起動ごとの CPU 固定**、**サインイン時の Edge Box 裏起動**、デスクトップの『Edge Box 画面』『Edge Box 非表示』『Edge Box 再起動』『全部シャットダウン』『CPU割り当て』『Edge Box 監視』、`console\01`〜`08`: どれも `console` だけで動きます。
- コンソールの「ショートカットを作り直す」も `console` だけで動きます。
- EdgeBox の動作に必要な Windows の機能、EdgeBox の登録、自動サインイン、通知・スリープ抑止などの設定はそのまま残ります (スクリプトを消しても設定は戻りません)。

## 一覧を変えるとき

新しいファイルを追加したら、3 つの一覧のどれかに 1 行足します。`console` のスクリプトが `setup` のスクリプトを読み込むようにすると、テストが失敗して知らせます。
