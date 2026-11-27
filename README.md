# W001 / UFI001B OpenWrt r43519

MSM8916 随身 WiFi 的 OpenWrt 全量刷机包公开版。

- 硬件丝印：`W001`
- 设备：UFI001B / MSM8916 / eMMC 7,569,408 扇区
- 系统：ImmortalWrt SNAPSHOT r43519-73bc086a62 / kernel 7.3.6 / aarch64
- 用途：中国电信 46011，LTE 数据 + IMS/VoLTE + 短信接收，不含 VoWiFi

## 来源

- SimAdmin 上游：https://github.com/3899/SimAdmin
- 基带：本机 pkg11 / ufi001c 参考副本，打包在 `W001_pkg11_ufi001c_baseband.zip` 和主包的 `firmware\` 目录

## 下载

见 Releases：

- `04_OpenWrt_r43519_public.zip`
- `W001_pkg11_ufi001c_baseband.zip`
- `SHA256SUMS.txt`

## 公开包剔除了什么

公开仓库不包含本机身份数据，避免泄露：

- `nv\modemst1.bin` / `modemst2.bin` / `fsg.bin`：NV、IMEI、校准
- `full\devinfo.bin`：设备序列号相关信息
- `overlay_upper.tar.gz`：本机 dropbear 主机密钥、SimAdmin 数据库、短信、WiFi 配置

因此公开包刷完后保留目标机自己的 NV/IMEI，不会跨机克隆。完整的本机 NV 包只保存在本地，不公开上传。

## 刷机前自动备份

`flash_edl.ps1` 会先调用 `backup_full.ps1`，读取 14 个 eMMC 分区：

`cdt / sbl1 / rpm / tz / hyp / sec / modemst1 / modemst2 / fsc / fsg / aboot / boot / devinfo / rootfs`

备份输出到 `C:\w001\backup\W001_before_full_<时间>\`，包含日志、GPT、14 个分区镜像和 SHA256SUMS。备份只留本机，不上传公开仓库。

## 全量刷写

设备冷进 9008 后：

```powershell
powershell -ExecutionPolicy Bypass -File .\flash_edl.ps1 -Port COM23
```

公开版写入 10 个通用分区：

`cdt -> sbl1 -> rpm -> tz -> hyp -> sec -> fsc -> aboot -> boot -> rootfs`

每次设备复位后按提示重新冷进 9008，脚本自动重新识别 COM 口继续。

## 限制

1. 仅适用于同型号 UFI001B / MSM8916 / 同 eMMC 分区布局。
2. 不含 NV，目标机必须使用自己的 modemst1/modemst2/fsg。
3. 公开包不含 overlay，不包含本机短信、密钥、WiFi 密码。
4. 全量刷写 bootloader 分区有风险；刷机前自动备份，但仍需确认机型和分区一致。

