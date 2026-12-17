# 高通 410 UFI W001（UFI001B / MSM8916）OpenWrt 7.3.8 公开全量包

高通 410 平台 UFI 随身 WiFi 的 OpenWrt 7.3.8 公开全量 9008 刷机包（2026-12-16 公开脱敏版）。

- 平台：高通 410（MSM8916）
- 机型：UFI-W-001 / UFI001B（主板丝印 W001 / QRZL903-1）
- eMMC：7,569,408 扇区
- 系统：OpenWrt 7.3.8 / aarch64
- 用途：中国电信 46011 场景，LTE 数据 + SimAdmin 数据/短信管理（默认 APN `ctnet`）
- **SIM 限制：目前只验证中国电信卡（46011）。中国移动、中国联通卡未验证，可能表现为 `sim-missing` / `no-atr-received`。**

## 来源

- SimAdmin 上游：https://github.com/3899/SimAdmin
- 本包由 2026-12-16 的 OW 全量包脱敏整理，不公开任何设备 NV、IMEI、序列号或短信记录。

## 界面

![概览](./preview-390.png)

![网络诊断](./preview-diag.png)

![WiFi 设置](./preview-wifi.png)

## 下载

见 Releases：

- 最新 `v1.1.0`：`w001_7.3.8_public.zip`、`SHA256SUMS.txt`
- 历史 `v1.0.0` 的旧版 r43519 包和 `W001_pkg11_ufi001c_baseband.zip` 继续保留

## 刷完就能用

公开包包含完整的 9008 刷机文件：GPT 主/备表、引导与 bootloader、`boot-ext4.img`、`system-ext4.img`，共 12 项。

- 系统：OpenWrt 7.3.8，`boot-ext4.img` + `system-ext4.img` 全量分区
- 管理地址：`http://192.168.10.1/`
- SimAdmin：`http://192.168.10.1:3001/`
- 默认 Wi-Fi：SSID `ImmortalWrt`，无密码
- 默认 APN：`ctnet`；首次使用请在 SimAdmin 中启用数据连接并按实际 SIM 卡确认 APN
- `/opt/simadmin/data.db`：空数据库，仅表结构，无短信、无通话记录、无会话
- `/opt/simadmin/config.json`：干净默认配置，通知渠道默认关闭，不含 webhook / secret

## 公开包剔除了什么

公开仓库不包含本机身份数据，避免泄露：

- `modemst1` / `modemst2` / `fsg`：基带 NV、IMEI、射频校准
- `devinfo`：设备序列号相关信息
- SimAdmin 数据库中的本机 ICCID / IMSI / 手机号 / SMSC / 短信正文 / 验证码
- SimAdmin 配置中的钉钉 webhook URL 和 secret
- dropbear 主机密钥、设备生成的 DHCP DUID
- `/root` 下的整盘镜像、基带备份和旧脚本备份

`rawprogram_ow.xml` 和 `flash_9008.ps1` 已同步去除 `modemst1` / `modemst2` / `fsg` / `devinfo`，刷机时会跳过这些分区。

**因此公开包刷完后，目标机继续保留它自己的 NV/IMEI/序列号，不会跨机克隆。** 包内不含完整本机 NV，完整 NV 包不公开上传。

## 全量刷写

1. 设备先断开 USB，确认备份目录所在磁盘至少剩余 4.2GB（默认 `D:\W001_backup\W001_before_flash_<时间>`，可用 `-BackupDir` 指定）。
2. 双击 `flash_oneclick.cmd`（内部调用 `flash_9008.ps1`）。
3. 脚本自动查找 9008 端口；检测到 ADB 会先执行 `adb reboot edl`，检测到 fastboot 会尝试 `fastboot oem edl`，都没有时按提示冷进入：拔 USB -> 按住按键 -> 插 USB -> 1~2 秒后松手。
4. 进入 9008 后先做**整盘 eMMC 全量备份**（7,569,408 扇区 / 3,875,536,896 B，包含 GPT、NV、devinfo、boot、rootfs 等全部分区），生成 `emmc_full.bin`、`backup_log.txt`、`backup_info.txt` 和 `SHA256SUMS.txt`；备份大小和 SHA256 校验通过后才开始刷机。
5. 备份完成后若设备退出 9008，脚本会提示重新进入 9008，然后一个 `emmcdl -x` 会话依次写入 12 项；GPT 主/备表最后写，中途失败仍保持原分区表。
6. 写完后自动复位；拔掉 USB，等 3 秒再插回，首次启动约 60~70 秒。

写入的 12 项：

`cdt -> sbl1 -> rpm -> tz -> hyp -> sec -> fsc -> aboot -> boot -> rootfs -> gpt_main0 -> gpt_backup0`

> 刷机前会自动生成整盘全量备份，备份失败或空间不足会直接中止，不会开始写入。全量刷写 bootloader / GPT 有风险，务必确认机型和分区布局一致。

## 改串工具（可选）

仓库提供 OpenWrt 内单脚本一键改串工具：[tools/ow-imei/](./tools/ow-imei/)。支持按 TAC/品牌生成符合 Luhn 校验的 IMEI，确认后写入 NV550/NV551、执行 EFS2 同步、导出 `modemst1/2` 并更新本地刷机包校验；不包含任何 NV/IMEI 镜像，导出的镜像仅供本机使用。

## 限制

1. **SIM 目前只验证中国电信卡（46011）**；中国移动、中国联通卡未验证，可能不识别。
2. 仅适用于同型号 UFI-W-001 / UFI001B / MSM8916 / 同 eMMC 分区布局。
3. 不含 NV/IMEI/devinfo，目标机必须已有自己的有效 NV。
4. 不含本机短信、通知凭据、dropbear 主机密钥、WiFi 密码。
5. 全量刷写 bootloader 分区有风险，请确认机型一致并提前备份。