# 運用手順 v2.5

## 状態確認

```powershell
python .\hwe-manager.py check
python .\hwe-manager.py list
```

`check` は24.04 Nobleと26.04 Resoluteを両方表示する。

## 26.04 GA baseline ZIP

```powershell
python .\hwe-manager.py create --target 26.04
```

`RESOLUTE-26.04-GA-7.0-R01.zip` が生成される。GA ISOそのものがベースなのでpackage payloadは0個。

## 26.04.1

正式公開後:

```powershell
python .\hwe-manager.py create --target 26.04.1
```

公開前の候補保存:

```powershell
python .\hwe-manager.py create --target 26.04.1 --allow-pending
```

## 26.04.1 R02

```powershell
python .\hwe-manager.py create --target 26.04.1 --snapshot 20260915T000000Z
```

## current

```powershell
python .\hwe-manager.py --series 26.04 create --target current
```

## 適用

対象Ubuntu 26.04マシン上で:

```bash
sudo python3 hwe-manager.py apply --bundle RESOLUTE-26.04.1-GA-7.0-R02.zip
sudo python3 hwe-manager.py apply --bundle RESOLUTE-26.04.1-GA-7.0-R02.zip --yes
```

24.04マシンへResolute ZIPを適用した場合はREFUSEする。
