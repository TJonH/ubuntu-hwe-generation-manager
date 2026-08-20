# Ubuntu LTS Point Release / Generation / Revision 管理規程 v2.5

## 1. 管理キー

```text
Ubuntu LTS Series × Point Release × Kernel Generation × Revision
```

例:

```text
24.04 × 24.04.3 × HWE-6.14 × R02
26.04 × 26.04.1 × GA-7.0 × R02
```

## 2. LTS系列は独立管理

Ubuntu 24.04 NobleとUbuntu 26.04 Resoluteは別の更新チェーンである。

- Noble baseline = Ubuntu 24.04 GA ISO
- Resolute baseline = Ubuntu 26.04 GA ISO

24.04から26.04へのLTSアップグレードは本ツールの更新ZIPでは扱わない。

## 3. ZIPの定義

各標準ZIPは、そのLTS系列のGA baselineから対象Point Release / Revisionまでの**累積APT差分**である。

保存する実体:

- ADDED packageの.deb
- UPGRADED packageのtarget .deb
- package state / delta manifest
- Snapshot ID
- SHA256
- apply/verify tools

保存しない実体:

- フルOSイメージ
- 変更されていないpackageの.deb

## 4. Revision

RevisionはPoint ReleaseごとにR01から開始する。

```text
26.04.1 / GA-7.0 / R01
26.04.1 / GA-7.0 / R02
```

R02はR01からの差分ではなく26.04 GAからR02までの累積差分である。

## 5. 適用規則

ZIPと対象OSは `ubuntu_series` が一致しなければならない。

同一LTS系列内:

- 対象より古いPoint Release → APPLY
- 同一Point Releaseで低いRevision → APPLY
- 同一Point Release / Revisionで全package一致 → NO ACTION
- 対象より新しいPoint Release / Revision → REFUSE
- 対象より新しいKernel generation → REFUSE
- targetより新しいmanaged package → REFUSE

## 6. 現在の26.04台帳

- Ubuntu 26.04 GA: GA Kernel 7.0, R01
- Ubuntu 26.04.1: GA Kernel 7.0, R01, 2026-08-27予定

26.04.2以降はCanonicalがHWE世代を確定した時点でmilestones.jsonへ追記する。
