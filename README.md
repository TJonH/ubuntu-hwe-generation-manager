# Ubuntu LTS GA/HWE Generation Manager v2.5.0

Ubuntu LTS のオフライン更新ZIPを、**Point Release × Kernel Generation × Revision** で管理します。

v2.5.0 では管理対象を Ubuntu 24.04 LTS (Noble Numbat) に加えて Ubuntu 26.04 LTS (Resolute Raccoon) へ拡張しました。

## 基本原則

各LTS系列は、それぞれのGA ISOを独立した物理ベースOSとします。

```text
Ubuntu 24.04 GA ISO                Ubuntu 26.04 GA ISO
       |                                  |
       +-- Noble用累積差分ZIP             +-- Resolute用累積差分ZIP
```

ZIPはOSイメージではありません。各系列のGA時点と対象Point Release / RevisionのAPT package stateを比較し、**追加またはVersion変更された .deb だけ**を保持します。

- 24.04系ZIPの共通ベース: Ubuntu 24.04 GA
- 26.04系ZIPの共通ベース: Ubuntu 26.04 GA
- 24.04 ZIPを26.04へ適用、または26.04 ZIPを24.04へ適用することは拒否
- 同じLTS系列なら途中のZIPを順番に適用する必要はなく、古いPoint Releaseから対象ZIPへ直接到達可能

## 現在の管理台帳

| Series | Point Release | Kernel | 標準ZIP |
|---|---|---|---|
| 24.04 Noble | 24.04 | GA 6.8 | `NOBLE-24.04-GA-6.8-R01.zip` |
| 24.04 Noble | 24.04.1 | GA 6.8 | `NOBLE-24.04.1-GA-6.8-R01.zip` |
| 24.04 Noble | 24.04.2 | HWE 6.11 | `NOBLE-24.04.2-HWE-6.11-R01.zip` |
| 24.04 Noble | 24.04.3 | HWE 6.14 | `NOBLE-24.04.3-HWE-6.14-R01.zip` |
| 24.04 Noble | 24.04.4 | HWE 6.17 | `NOBLE-24.04.4-HWE-6.17-R01.zip` |
| 24.04 Noble | 24.04.5 | HWE 7.0 | `NOBLE-24.04.5-HWE-7.0-R01.zip` |
| 26.04 Resolute | 26.04 | GA 7.0 | `RESOLUTE-26.04-GA-7.0-R01.zip` |
| 26.04 Resolute | 26.04.1 | GA 7.0 | `RESOLUTE-26.04.1-GA-7.0-R01.zip` |

26.04.1は2026-08-27予定。正式公開前はPENDINGとして扱います。

## 単一コマンド

Windows:

```powershell
python .\hwe-manager.py check
python .\hwe-manager.py list
python .\hwe-manager.py create --target 26.04
```

Linux:

```bash
python3 ./hwe-manager.py check
python3 ./hwe-manager.py list
python3 ./hwe-manager.py create --target 26.04
```

### 26系を指定

```powershell
python .\hwe-manager.py create --target 26.04
```

26.04 GAは系列Baseline Anchorなので `.deb` は0個です。

26.04.1が正式公開後:

```powershell
python .\hwe-manager.py create --target 26.04.1
```

正式公開前に候補状態を明示的に保存する場合のみ:

```powershell
python .\hwe-manager.py create --target 26.04.1 --allow-pending
```

### target=current

複数LTS系列を管理するため、`current` は `--series` で系列を指定できます。

```powershell
python .\hwe-manager.py --series 24.04 create --target current
python .\hwe-manager.py --series 26.04 create --target current
```

後方互換のため `--series` の既定値は24.04です。

### 引数なしcreate

```powershell
python .\hwe-manager.py create
```

管理台帳にある全系列を調べ、正式リリース済みで未作成のR01 ZIPを作成します。PENDING Point Releaseは自動作成しません。

## Revision

RevisionはPoint Release内で独立管理します。

```text
RESOLUTE-26.04.1-GA-7.0-R01.zip
RESOLUTE-26.04.1-GA-7.0-R02.zip
RESOLUTE-26.04.1-GA-7.0-R03.zip
```

R02はR01との差分ではなく、**26.04 GAから26.04.1 R02までの累積差分**です。

例:

```powershell
python .\hwe-manager.py create --target 26.04.1 `
  --snapshot 20260915T000000Z
```

既にR01がある場合、次Revision R02が選択されます。

## apply

applyはZIP manifestの `ubuntu_series` を確認します。

- 26.04系ZIP → Ubuntu 26.04系だけに適用可能
- 24.04系ZIP → Ubuntu 24.04系だけに適用可能
- 異なるLTS系列は `REFUSE`
- 同系列で対象より古いPoint Release / Revision → APPLY
- 同一Point Release / Revisionで必要packageが全て一致 → NO ACTION
- 対象より新しいPoint Release / Revision / Kernel / packageを検出 → REFUSE

例:

```bash
sudo python3 hwe-manager.py apply \
  --bundle releases/RESOLUTE-26.04.1-GA-7.0-R02.zip
```

シミュレーション確認後:

```bash
sudo python3 hwe-manager.py apply \
  --bundle releases/RESOLUTE-26.04.1-GA-7.0-R02.zip --yes
```

## Windows Builder

WindowsではAPT処理をWSLのUbuntuへ委譲します。24.04/26.04の対象repositoryはツールが独立APT rootとして構成するため、管理対象SeriesとWSL distroのVERSION_IDが同一である必要はありません。

WSL distroを明示する場合:

```powershell
python .\hwe-manager.py --wsl-distro Ubuntu-24.04 create --target 26.04
```

## config/milestones.json

v2.5.0から複数Series構造です。

```text
series_catalogs
  +-- noble / 24.04
  |    +-- baseline
  |    +-- milestones
  +-- resolute / 26.04
       +-- baseline
       +-- milestones
```

将来26.04.2以降のHWE世代が確定したら、Resolute側milestonesへ追加するだけで `check/create` の対象へ拡張できます。

## テスト済み項目

- Python syntax
- 全bash scriptの構文
- 24.04 / 26.04を同時表示する `check --offline`
- 24.04 GA Baseline Anchor生成
- 26.04 GA Baseline Anchor生成
- Noble / Resolute ZIPの混在 `list`
- 26.04 ZIPを26.04へapplyした場合のNO ACTION判定
- 26.04 ZIPを24.04へapplyした場合のREFUSE判定

非Anchorの26.04.x累積差分は実際のUbuntu Snapshot/Archiveへのアクセスを必要とするため、実機Builderで最初の1回を検証してください。
