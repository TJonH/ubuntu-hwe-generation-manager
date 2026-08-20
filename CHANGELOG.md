# Changelog

## 2.5.0

- Ubuntu 26.04 LTS (Resolute Raccoon)を管理対象へ追加。
- `--target 26.04` / `--target 26.04.1` を追加。
- Resolute GA Kernel 7.0を台帳へ追加。
- 26.04.1を2026-08-27予定のPENDING Point Releaseとして追加。
- milestones.jsonをmulti-series schema 4へ変更。
- ZIP prefixを系列別に `NOBLE-*` / `RESOLUTE-*` とした。
- 各LTS系列は独立GA baselineを持つ。
- cross-LTS applyを明示的にREFUSE。
- `--series 24.04|26.04` を追加。`target=current` のrepository系列を選択可能。
- WSL workerのAPT source/snapshot処理をseries/codename非依存化。
- apply/verifyを24.04固定からmanifestのubuntu_series判定へ一般化。

## 2.4.0

- Point Release × Kernel Generation × Revision管理。
- 各ZIPをGA baselineからの独立累積差分とした。
