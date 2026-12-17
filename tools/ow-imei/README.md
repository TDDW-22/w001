# W001 OpenWrt 一键改串工具（单脚本）

`W001一键改串.bat` 是单文件脚本，内嵌 `diag_chan.ko` 和全部 Python 逻辑，可在 **OpenWrt 系统内直接修改基带 NV550/NV551 并同步落盘**，不需要刷回 Android。

> 仅适用于 UFI-W-001 / UFI001B（MSM8916）OpenWrt 7.3.8 环境。修改 IMEI 可能受当地法律法规约束，请仅在合法合规、你拥有或获授权的设备上使用。

## 使用前准备

- Windows 上 `python` 命令可用。
- 设备已通过 ADB 连接 OpenWrt，且具备 root 权限。
- 准备本地 9008 刷机包目录（含 `img\modemst1.bin`、`img\modemst2.bin`、`SHA256SUMS.txt`）；脚本会在改串导出后自动更新该刷机包。
- 默认路径自动探测顺序：
  1. 环境变量 `W001_PKG`、`W001_ADB`、`W001_SERIAL`；
  2. 脚本同目录/上级目录/桌面/`D:\UFIW001刷OW全量版` 等位置查找 `UFIW001刷OW全量版`；
  3. 找不到时 `adb` 回退为 PATH 中的 `adb`，可用 `--adb`、`--pkg` 手动指定。

## 一键使用

双击 `W001一键改串.bat`，选择 IMEI 来源：

```
请选择 IMEI 来源:
  1. 手动输入 15 位 IMEI
  2. 随机（任意号段）
  3. 中兴同款 TAC 86668406（与本机原号段一致）
  4. 苹果
  5. 三星
  6. 谷歌
  7. 华为
  8. 小米
  0. 退出
```

生成 IMEI 后**不会直接改设备**，而是显示当前 IMEI 并等待确认：

- 输入 `Y`：开始改串并更新刷机包；
- 输入 `G`：按同一来源重新生成 IMEI；
- 输入 `Q`：取消退出，不改动设备。

确认 `Y` 后自动完成：

1. 加载内嵌 `diag_chan.ko`，建立 `/dev/rpmsg_diag`；
2. 检查并自动把 `rmtfs` 从默认只读 `-P -r -s` 切换到可写 `-P -s`；
3. 写 NV550、NV551 并回读确认；
4. 发 EFS2 `SYNC_NO_WAIT (0x30)`，有变更时轮询 `GET_SYNC_STATUS (0x31)` 直到 `done=1, err=0`；
5. 检查 `p7/p8` 分区写统计，读取 `/dev/mmcblk0p7`、`/dev/mmcblk0p8` 导出 2MB `modemst1.bin`、`modemst2.bin` 到 `exports\<IMEI>\`；
6. 用导出的镜像替换刷机包 `img\modemst1.bin`、`img\modemst2.bin`，同步更新 `README.txt`、`flash_9008.ps1` 中的 IMEI，并重算/校验 `SHA256SUMS.txt`。

导出的 `exports\` 镜像包含设备 NV，已在 `.gitignore` 中忽略，请勿提交到公开仓库。

## 命令行用法

```powershell
# 指定 IMEI 直接执行
W001一键改串.bat --imei 861245034795988

# 指定品牌自动生成（生成后同样显示 Y/G/Q 确认）
W001一键改串.bat --generate --brand apple

# 只生成一个合法 IMEI，不连接设备
W001一键改串.bat --only-generate --brand zte
W001一键改串.bat --only-generate --prefix 86668406

# 只改设备并导出，不更新刷机包
W001一键改串.bat --imei 861245034795988 --skip-package

# 指定 ADB / 串号 / 刷机包目录
W001一键改串.bat --generate --brand xiaomi --adb adb --serial 0123456789 --pkg "D:\UFIW001刷OW全量版"
```

品牌参数：`zte`（TAC `86668406`）、`apple`、`samsung`、`google`、`huawei`、`xiaomi`。生成的 15 位 IMEI 均按标准 Luhn 算法计算校验位。

## 实测协议摘要

- 写 NV550：`4b 30 02 00 26 02 00 00 08 <8字节 IMEI 编码>`；写 NV551 同理 `01 00`。
- 读 NV550：`4b 30 01 00 26 02 00 00`；读 NV551 同理 `01 00`。
- EFS2 `SYNC_NO_WAIT`：`4b 13 30 00 <tick u16> 2f 00`；响应 payload 末尾 8 字节为 `<sync_id u32><status u32>`，`0x132` 表示 already in sync。
- EFS2 `GET_SYNC_STATUS`：`4b 13 31 00 <新 tick u16> <sync_id u32> 2f 00`。
  - **每次轮询必须换一个新的 16 位 tick，不能复用 SYNC 的 token**；复用旧 token 会一直 `done=0`。
  - 响应末尾 5 字节：`done` 为倒数第 5 字节，`err` 为最后 4 字节 u32。

## 说明

- 本工具不包含任何设备 NV/IMEI/序列号镜像，导出的 `modemst1.bin`、`modemst2.bin` 只保存在本机 `exports\`。
- 刷机包默认不公开 NV；更新刷机包前请确认镜像归属和用途。
- 设备重启后 `rmtfs` 会恢复默认只读参数，再次运行脚本会自动处理。