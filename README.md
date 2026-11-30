# 高通 410 UFI W001（UFI001B / MSM8916）OpenWrt r43519

高通 410 平台 UFI 随身 WiFi 的 OpenWrt 全量刷机包公开版。

- 平台：高通 410（MSM8916）
- 机型：UFI001B
- 硬件丝印：`W001`
- eMMC：7,569,408 扇区
- 系统：ImmortalWrt SNAPSHOT r43519-73bc086a62 / kernel 7.3.6 / aarch64
- 用途：中国电信 46011，LTE 数据 + IMS/VoLTE + 短信接收，不含 VoWiFi
- **SIM 限制：本包只能识别中国电信卡（46011）。中国移动、中国联通卡不识别，表现为 `sim-missing` / `no-atr-received`。**

> **注意：只能识别电信卡。** 移动/联通 SIM 不要刷这个包，也不要指望换基带后能读；当前这套硬件/固件组合只验证了电信卡。

## 来源

- SimAdmin 上游：https://github.com/3899/SimAdmin
- 基带：本机 pkg11 / ufi001c 参考副本，打包在 `W001_pkg11_ufi001c_baseband.zip` 和主包的 `firmware\` 目录

## 手机端 APK

[`SimAdmin_Mobile_AI.apk`](./SimAdmin_Mobile_AI.apk)：SimAdmin 手机端 Android 壳，**AI 生成**，随本仓库手动更新，不提供自动升级。

- 版本：v1.5.1（versionCode 15，包名 `com.simadmin.mobile`）
- 默认后台：`http://192.168.10.1:3000`；预设 W001 / F32 / 路由，支持自动探测
- SHA256：`EF8045F337F5494C267FDF054FC70E88A492CAE2384E27E3E3C667993D27E216`
- 安装：签名与旧版不同，**先卸载旧版再装**，否则覆盖安装会失败

本版新增：**WiFi 设置页**（设备热点 SSID/密码等由 LuCI 管，应用内直达无线设置；一键跳手机 WLAN；显示设备无线接口状态）、断连横幅（一键跳 WLAN / 重试）、下拉刷新、网络诊断页（SIM / 注册 / IPv4·IPv6 连通性，含 `qmicli` 排查命令）、短信统计·筛选·搜索·分页与会话气泡、通知发送队列与重试、扫描运营商一键手动注网、真实版本与构建时间显示、记住上次标签页、前后台自动暂停轮询。

![概览](./preview-390.png)

![网络诊断](./preview-diag.png)

![WiFi 设置](./preview-wifi.png)

## 下载

见 Releases：

- `04_OpenWrt_r43519_public.zip`
- `W001_pkg11_ufi001c_baseband.zip`
- `SHA256SUMS.txt`

## 刷完就能用

公开包包含 OpenWrt 底层 `boot.img + system.img`，以及公开干净 overlay：

- `/lib/firmware/`：pkg11 / ufi001c 基带 23 文件
- `/etc/config/network`：192.168.10.1
- `/etc/config/wireless`：SSID `W001`，无密码
- `/etc/config/dropbear`：启用 SSH，但无本机主机密钥
- `/opt/simadmin/data.db`：空数据库，仅表结构，无短信、无会话
- SimAdmin UI 补丁、`simselect`、`led4g`、首启启用脚本

`flash_edl.ps1` 刷完 10 个通用分区后会自动等待 ADB，调用 `post_flash_public.ps1` 安装 overlay / 基带 / UI 补丁并重启。重启后开机、开热点、进 `http://192.168.10.1:3000`。

## 公开包剔除了什么

公开仓库不包含本机身份数据，避免泄露：

- `nv\modemst1.bin` / `modemst2.bin` / `fsg.bin`：NV、IMEI、校准
- `full\devinfo.bin`：设备序列号相关信息
- 原 `overlay_upper.tar.gz` 中的本机短信、SimAdmin 数据库记录、dropbear 主机密钥、WiFi 密码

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

每次设备复位后按提示重新冷进 9008，脚本自动重新识别 COM 口继续；最后自动安装 overlay 并重启。

## 限制

1. **SIM 只能识别中国电信卡（46011）**；中国移动、中国联通卡不识别，会报 `sim-missing` / `no-atr-received`。
2. 仅适用于同型号 UFI001B / MSM8916 / 同 eMMC 分区布局。
3. 不含 NV，目标机必须使用自己的 modemst1/modemst2/fsg。
4. 公开 overlay 不含本机短信、密钥、WiFi 密码。
5. 全量刷写 bootloader 分区有风险；刷机前自动备份，但仍需确认机型和分区一致。
