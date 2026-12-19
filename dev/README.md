# dev (開発・保守用)

お客様 PC にも初期設定にも使わないものをまとめたフォルダーです。GitHub にだけ置きます。`setup\99-remove-setup.cmd` は PC にあるこのフォルダーを消します。

[Edge Box 新PC復元の引き継ぎ（2026年12月17日）](docs/EDGE-BOX-RESTORE-HANDOFF.md)

| フォルダー・ファイル | 中身 |
|---|---|
| `docs` | 新しい PC の準備 (FRESH-INSTALL)、実機受入手順などの説明書 |
| `tests` | 開発用の非破壊テスト (`powershell -NoProfile -ExecutionPolicy Bypass -File dev/tests/run-all.ps1`) |
| `tools` | 配布 ZIP の作成・検証 (`package.py`) |
| `ui-preview` | 画面デザインのプレビュー |
| `CHANGELOG.md` / `VALIDATION.md` | 変更内容・検証記録 |
| `release.json` / `package-files.txt` | 配布 ZIP の版と同梱ファイルの一覧 |

## 補足

セットアップは実際の Windows 設定を変更します。開発テストは通常ファイルと模擬コマンドを使い、PC の設定は変えません。

## 必要な環境

- セットアップ: Windows PowerShell 5.1、EdgeBox の実行機能を利用できる Windows 11 Pro / Enterprise / Education、実行時の管理者権限。
- CPU 完全分離: 対応する CPU 構成と Windows の CPU グループ機能。必要な Microsoft 製ツールは実セットアップ時に署名を確認して取得します。

## 配布 ZIP の作成と検証

`dev/package-files.txt` が同梱ファイルの明示リストです。必須実装の不足、既存出力、シンボリックリンク・再解析ポイントは拒否します。

```powershell
python -B dev/tools/package.py build --output '..\EdgeBox-source.zip'
python -B dev/tools/package.py verify '..\EdgeBox-source.zip'
```

2026-12-13 に、使っていなかった全領域バックアップ・復旧ツール (storage-recovery)、配布用 EXE の作成 (installer)、Windows アプリ整理 (windows-app-manager) を削除しました。必要になったら Git の履歴から戻せます。
