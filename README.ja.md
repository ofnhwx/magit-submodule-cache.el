# magit-submodule-cache.el

`magit-list-submodules` の表示を高速化するライブラリです。
一覧のレンダリング前に並列でキャッシュを構築します。

Magit の submodule 一覧は各カラム関数が submodule ごとに git サブプロセスを直列で起動します。
submodule が 100 個以上あると Emacs 上では 10〜15 秒かかります。
このライブラリは必要なデータを並列（最大 16 プロセス同時）で収集してキャッシュし、
1 秒未満に短縮します。

## 必要な環境

- Emacs 27.1 以上
- [magit](https://github.com/magit/magit)
- `jq`
- `bash`

## 使い方

```elisp
(require 'magit-submodule-cache)
(magit-submodule-cache-setup)
```

## 仕組み

- `magit-submodule-list-refresh` にキャッシュ構築の advice を追加
- 各 submodule に対して `bash` プロセスを 1 本起動し、バージョン・ブランチ・
  ahead/behind カウント・ブランチ数・stash 数をまとめて取得して `jq` で JSON 出力
- 各 `magit-repolist-column-*` 関数をキャッシュ優先の `:around` advice でラップし、
  キャッシュミス時は元の関数にフォールバック

## ライセンス

GPL-3.0-or-later（[magit](https://github.com/magit/magit) に準拠）
