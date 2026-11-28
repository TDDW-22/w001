高通 410 UFI W001（UFI001B / MSM8916）OpenWrt r43519 公开发布。

## SIM 限制

**本包只能识别中国电信卡（46011）。中国移动、中国联通卡不识别，表现为 `sim-missing` / `no-atr-received`。**

## 资产

- `04_OpenWrt_r43519_public.zip`：公开脱敏包，含 OpenWrt 底层、公开干净 overlay、基带、SimAdmin UI 补丁、ADB、自动备份和刷后自动安装。
- `W001_pkg11_ufi001c_baseband.zip`：pkg11 / ufi001c 基带 23 文件。
- `SHA256SUMS.txt`：校验值。

## 刷完就能用

- `flash_edl.ps1` 先自动全量备份 14 个 eMMC 分区，再全量刷 10 个通用分区。
- 刷完自动等 ADB，执行 `post_flash_public.ps1`：安装公开 overlay、基带、SimAdmin UI 补丁，然后重启。
- 首次启动：SSID `W001`（无密码），后台 `http://192.168.10.1:3000`。

## 脱敏

- 不含 NV/IMEI、devinfo、本机短信、dropbear 主机密钥、WiFi 密码。
- 目标机使用自己的 NV/IMEI；完整本机包仅本地保留。
- 来源：SimAdmin https://github.com/3899/SimAdmin
- 硬件丝印：W001

仅适用于高通 410 UFI W001（UFI001B / MSM8916）同型号、同 eMMC 分区布局；仅识别中国电信卡，移动/联通卡不识别；刷机有风险。
