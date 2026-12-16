高通 410 UFI W001（UFI001B / MSM8916）OpenWrt 7.3.8 公开全量包（2026-12-16 公开脱敏版）

## 资产

- `w001_7.3.8_public.zip`：公开脱敏全量 9008 包（261.6 MB，274,330,653 B）
  SHA256：`AD327D84335E04131104C64F5E00D0109D921228A70E314FA8923E466A6FA55F`
- `SHA256SUMS.txt`：包内文件校验清单

历史 `v1.0.0` 的旧版 r43519 包和 `W001_pkg11_ufi001c_baseband.zip` 继续保留。

## 本版内容

- OpenWrt 7.3.8 / aarch64 全量 9008 刷机包，共 12 项：
  `cdt / sbl1 / rpm / tz / hyp / sec / fsc / aboot / boot / rootfs / gpt_main0 / gpt_backup0`
- **不包含也不刷写 `modemst1` / `modemst2` / `fsg` / `devinfo`**：目标机保留自己的基带 NV、IMEI 和设备序列号，不跨机克隆。
- 根文件系统已脱敏：清空 SimAdmin `data.db` 全部记录，替换为干净默认 `config.json`，删除 dropbear 主机密钥、`/root` 整盘镜像与基带备份、旧脚本备份、设备生成的 DHCP DUID。
- 默认状态：Wi-Fi `ImmortalWrt`（无密码），管理地址 `http://192.168.10.1/`，SimAdmin `http://192.168.10.1:3001/`，默认 APN `ctnet`；通知渠道默认关闭，无 webhook / secret。
- 刷机方式：双击 `flash_oneclick.cmd`，或运行 `flash_9008.ps1`。脚本会先全量备份整盘 eMMC（默认保存到 `D:\W001_backup\W001_before_flash_<时间>\emmc_full.bin`，含 GPT/NV/devinfo/boot/rootfs 全部分区并生成 SHA256），备份校验通过后才开始刷机；备份失败或磁盘空间不足会中止。

## 脱敏说明

公开仓库不包含：IMEI、NV/射频校准、设备序列号、ICCID、IMSI、手机号、SMSC、短信正文/验证码、钉钉 webhook URL/secret、dropbear 主机密钥、设备 DHCP DUID。已对 `system-ext4.img` 内删除文件所在块做清零，并重新计算包内 `SHA256SUMS.txt`。

## SIM 限制

**目前只验证中国电信卡（46011）。中国移动、中国联通卡未验证，可能表现为 `sim-missing` / `no-atr-received`。**

仅适用于高通 410 UFI W001（UFI-W-001 / UFI001B / MSM8916）同型号、同 eMMC 分区布局；不含 NV，目标机必须使用自己的有效 NV；全量刷写 bootloader / GPT 有风险，刷机前请确认机型和分区一致并做好备份。