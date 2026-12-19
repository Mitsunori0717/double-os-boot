# Edge Box / CORE SPLIT

Windows と Edge Box (FsBP) で CPU のコアを分けて動かす仕組み「CORE SPLIT」と、その初期設定です。

## TwinBE の収集性能とコア分離

[リアルタイム性能試験仕様書](dev/docs/TWINBE-REALTIME-TEST.md) に、FsBP 単独起動・full・runtime の比較、Windows 負荷の記録、実測 CSV の集計、合格条件案をまとめています。[分離の検査と監査ログ](console/windows-cpu-partition/README.md) では、既存 full の再確認方法も説明しています。実機での時間性能は未検証です。

## 物理SSDのバックアップと復元

[start.cmd](start.cmd) を開くと、Edge Box を使いながら使用量を調査できます。取得時には正常停止し、取得前に稼働中だった場合は自動で起動し直します。復元は空の予備SSDに限定します。**D** でイベントDBとコモンDBの関連ファイルを退避できます。

新しい PC へ移すには、CORE SPLIT の **BACKUP → R → 1** で復旧フォルダーを作り、丸ごとコピーします。新 PC ではセットアップ **04** で空の SSD と EdgeBox の起動環境を準備し、起動前にフォルダーの **restore.cmd** をダブルクリックします。最初に開くのは確認画面です。**FIT** でデータ領域を復元先に合わせて縮小・拡張できます。元より小さい SSD でも、固定領域とデータが収まり、WSL 2 上の一時コピーで検証に成功すれば使用できます。[初期設定・交換・復元と起動試験](console/backup/README.md)を参照してください。

新しい PC で復旧フォルダーを使うときは、[移行の手順](dev/docs/FRESH-INSTALL.md) に従い、**00 → 03 → 04 → 復元先の確認** の順に進めます。04 の後は EdgeBox を起動せず、[確認専用ファイル](dev/tools/check-recovery-folder.cmd) または復旧フォルダーの `restore.cmd` の **2** を使います。確認専用ファイルは検査後に終了し、復元や LAN 接続には進みません。

旧版で 04 の後に止まった場合は、[旧版からの再開手順](dev/docs/EDGE-BOX-RESTORE-HANDOFF.md) を参照してください。

## フォルダーの構成

| フォルダー | 中身 | お客様 PC |
|---|---|---|
| [setup](setup/README.md) (初期設定) | `00-check-all.cmd` (全体診断) と `01`〜`09` のバッチ。番号順にクリックすると環境ができあがる。最後に `99-remove-setup.cmd` でこのフォルダーごと消す | 初期設定で使い、**終わったら消す** |
| [console](console/README.md) (コンソール) | `01-core-split.cmd` (CORE SPLIT コンソール) 〜 `09-edgebox-backup.cmd` と、Edge Box を動かす部品 | **残す** |
| [dev](dev/README.md) (開発・保守用) | 説明書、テスト、配布ツール、復旧ツールなど | 置かない (GitHub にだけ置く) |

最上位のファイル:

- `update.cmd` / `update.ps1` / `filelist.txt`: このフォルダー一式を GitHub の最新版に上書きする更新ツールと、その取得一覧 (初期設定のあとで消す)
- `README.md` (この説明)、`AGENTS.md` (開発の決まり)、`.gitignore`

## 最初に開くもの

| 目的 | 入口 |
|---|---|
| 新しい Windows PC に Edge Box を構築 | `setup\00-check-all.cmd` (全体診断) が示すファイルを 01→09 の順にクリック。[手順](setup/README.md) |
| Edge Box を終了し、Windows を手動で終了・再起動 | デスクトップの「全部シャットダウン」か `console\05-shutdown-all.cmd` |
| お客様 PC から初期設定のファイルを消す | `setup\99-remove-setup.cmd`。詳しくは [setup/engine/DEPLOY.md](setup/engine/DEPLOY.md) |

前の版 (最上位に `windows-host` / `windows-cpu-partition` があった版) から更新した PC では、`setup\00-check-all.cmd` が引き継ぎと付け替えの手順を示します。
