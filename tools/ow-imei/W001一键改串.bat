@echo off
chcp 65001 >nul
cd /d "%~dp0"
title W001 One-Click IMEI
python -c "import sys; p=sys.argv[1]; sys.argv=[p]+sys.argv[2:]; s=open(p,encoding='utf-8').read(); m='###'+'PY###'; g={'__name__':'__main__','__file__':p}; exec(compile(s.split(m,1)[1],p,'exec'),g)" "%~f0" %*
set "RET=%ERRORLEVEL%"
echo.
if "%RET%"=="0" (
    echo [OK] Finished.
) else (
    echo [FAILED] Exit code: %RET%
)
echo.
pause
exit /b %RET%
###PY###
import base64
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
OpenWrt 在线改串工具（不刷回 Android，不依赖星海）

流程：
  1. 通过 adb 连接 OpenWrt，确认 root 权限
  2. 确认 diag_chan.ko 已加载、/dev/rpmsg_diag 字符设备可用
  3. 确认 rmtfs 为可写模式（OpenWrt 默认带 -r 只读参数，会阻止落盘；脚本会自动切换）
  4. 通过 DIAG 写 NV550（IMEI SIM1）和 NV551（IMEI SIM2）
  5. 发 EFS2 SYNC_NO_WAIT / GET_SYNC_STATUS，等待同步完成
  6. 读回 NV550/NV551 校验
  7. 清除内核块设备缓存，从 /dev/mmcblk0p7、/dev/mmcblk0p8 导出
     modemst1.bin、modemst2.bin（各 2MB）

注意：
  - 本工具只写 NV550/NV551 并做 EFS 同步，不刷机、不切回 Android。
  - 若当前 rmtfs 带 -r（默认只读），脚本会重启 rmtfs；这会让 modem 自动重启一次
    （约 5~10 秒恢复），属于正常现象。
  - 每次同步生效后，modem 会在 modemst1 / modemst2 之间轮换写入，脚本导出的两个
    文件都是当前有效分区镜像。
"""

import argparse
import os
import hashlib
import re
import secrets
import struct
import subprocess
import sys
import tempfile
import time
from pathlib import Path

def _detect_default_pkg():
    env = os.environ.get("W001_PKG", "").strip()
    if env:
        return env
    here = Path(__file__).resolve().parent
    user = Path.home().name
    candidates = [
        here / "UFIW001刷OW全量版",
        here.parent / "UFIW001刷OW全量版",
        here.parent.parent / "UFIW001刷OW全量版",
        Path.home() / "Desktop" / "UFIW001刷OW全量版",
        Path("D:/Users") / user / "Desktop" / "UFIW001刷OW全量版",
        Path("D:/UFIW001刷OW全量版"),
    ]
    for p in candidates:
        if (p / "img").is_dir() and (p / "SHA256SUMS.txt").exists():
            return str(p)
    return str(Path("D:/Users") / user / "Desktop" / "UFIW001刷OW全量版")


def _detect_default_adb(pkg_dir: str) -> str:
    env = os.environ.get("W001_ADB", "").strip()
    if env:
        return env
    for p in (Path(pkg_dir) / "tools" / "adb.exe", Path(__file__).resolve().parent / "tools" / "adb.exe"):
        if p.exists():
            return str(p)
    return "adb"


DEFAULT_PKG = _detect_default_pkg()
DEFAULT_ADB = _detect_default_adb(DEFAULT_PKG)
DEFAULT_SERIAL = os.environ.get("W001_SERIAL", "0123456789")

NV550 = 0
NV551 = 1


# ---------- 基础工具 ----------

def crc16_qtools(data: bytes) -> int:
    """qtools/QCDM 同款 CRC16：反转多项式 0x8408，初值 0xFFFF，结果取反。"""
    crc = 0xFFFF
    for b in data:
        crc ^= b
        for _ in range(8):
            if crc & 1:
                crc = (crc >> 1) ^ 0x8408
            else:
                crc >>= 1
    return (~crc) & 0xFFFF


def encode_imei(imei: str) -> bytes:
    """15 位 IMEI 编码成 8 字节 NV 数据（首字节低半字节固定 0xA）。"""
    if not re.fullmatch(r"\d{15}", imei):
        raise ValueError("IMEI 必须是 15 位数字")
    d = [int(c) for c in imei]
    out = [(d[0] << 4) | 0x0A]
    for i in range(1, 15, 2):
        out.append((d[i + 1] << 4) | d[i])
    return bytes(out)


def decode_imei(enc: bytes) -> str:
    """8 字节 NV 数据解码回 15 位 IMEI。"""
    if len(enc) != 8:
        raise ValueError(f"NV 数据长度不是 8 字节：{len(enc)}")
    if (enc[0] & 0x0F) != 0x0A:
        raise ValueError(f"NV 首字节格式不对：0x{enc[0]:02x}")
    digits = [str(enc[0] >> 4)]
    for b in enc[1:]:
        digits.append(str(b & 0x0F))
        digits.append(str((b >> 4) & 0x0F))
    return "".join(digits)


def luhn_valid(imei: str) -> bool:
    """标准 IMEI Luhn 校验：从最右侧校验位开始，每隔一位数字乘 2，再求和取模。"""
    total = 0
    for i, ch in enumerate(reversed(imei)):
        n = int(ch)
        if i % 2 == 1:
            n *= 2
            if n > 9:
                n -= 9
        total += n
    return total % 10 == 0


def decode_packet(raw: bytes):
    """解码 rpmsg DIAG 返回包：去掉末尾 0x7e、反转义 0x7d、校验 CRC16。"""
    if not raw:
        return None
    if raw[-1] == 0x7E:
        raw = raw[:-1]

    out = bytearray()
    i = 0
    while i < len(raw):
        if raw[i] == 0x7D and i + 1 < len(raw):
            out.append(raw[i + 1] ^ 0x20)
            i += 2
        else:
            out.append(raw[i])
            i += 1

    if len(out) < 3:
        return None
    payload = bytes(out[:-2])
    crc_le = out[-2:]
    if struct.unpack("<H", crc_le)[0] != crc16_qtools(payload):
        return None
    return payload


# ---------- adb 操作 ----------

class Adb:
    def __init__(self, adb_path: str, serial: str):
        self.adb_path = str(adb_path)
        self.serial = serial
        self.tmpdir = Path(tempfile.mkdtemp(prefix="ow_imei_"))
        self.base = [self.adb_path]
        if serial:
            self.base += ["-s", serial]

    def run(self, args, timeout=30):
        return subprocess.run(
            self.base + args,
            capture_output=True,
            timeout=timeout,
        )

    def sh(self, cmd: str, timeout=30, check=False):
        """执行设备端 shell 命令，返回 (returncode, stdout文本, stderr文本)。"""
        res = self.run(["shell", cmd], timeout=timeout)
        out = res.stdout.decode("utf-8", "replace")
        err = res.stderr.decode("utf-8", "replace")
        if check and res.returncode != 0:
            raise RuntimeError(f"设备命令失败（返回 {res.returncode}）：{cmd}\n{err}")
        return res.returncode, out, err

    def push(self, local: Path, remote: str):
        res = self.run(["push", str(local), remote], timeout=60)
        if res.returncode != 0:
            raise RuntimeError(
                f"adb push 失败：{local} -> {remote}\n"
                + res.stderr.decode("utf-8", "replace")
            )

    def pull(self, remote: str, local: Path):
        res = self.run(["pull", remote, str(local)], timeout=120)
        if res.returncode != 0:
            raise RuntimeError(
                f"adb pull 失败：{remote} -> {local}\n"
                + res.stderr.decode("utf-8", "replace")
            )


def check_adb(adb: Adb):
    res = adb.run(["get-state"], timeout=15)
    if res.returncode != 0 or res.stdout.decode("utf-8", "replace").strip() != "device":
        raise RuntimeError(
            f"未找到可用的 adb 设备（serial={adb.serial}）。"
            f"请确认设备已连接并开启 adb。\n"
            + res.stderr.decode("utf-8", "replace")
        )
    rc, out, _ = adb.sh("id -u")
    if out.strip() != "0":
        raise RuntimeError(f"设备 shell 不是 root（id -u={out.strip()}），无法访问 /dev/rpmsg_diag")


# ---------- DIAG 通道与 rmtfs 检查 ----------

def _dev_is_char(adb: Adb) -> bool:
    _, out, _ = adb.sh("test -c /dev/rpmsg_diag && echo YES || echo NO")
    return out.strip() == "YES"


def _misc_exists(adb: Adb) -> bool:
    _, out, _ = adb.sh("test -e /sys/class/misc/rpmsg_diag/dev && echo YES || echo NO")
    return out.strip() == "YES"


def _create_diag_node(adb: Adb):
    """根据 /sys/class/misc/rpmsg_diag/dev 重建字符设备节点。"""
    if adb.sh("test -e /dev/rpmsg_diag && test ! -c /dev/rpmsg_diag && echo YES || echo NO")[1].strip() == "YES":
        adb.sh("rm -f /dev/rpmsg_diag")
    cmd = (
        "minor=$(cut -d: -f2 /sys/class/misc/rpmsg_diag/dev); "
        "rm -f /dev/rpmsg_diag; "
        "mknod /dev/rpmsg_diag c 10 $minor; "
        "chmod 666 /dev/rpmsg_diag"
    )
    adb.sh(cmd)


def ensure_diag_module(adb: Adb, module_path: Path):
    """确保 diag_chan.ko 已加载、DIAG 主通道已绑定、/dev/rpmsg_diag 可用。"""
    if _dev_is_char(adb):
        adb.sh("chmod 666 /dev/rpmsg_diag")
        return

    # 清理历史上 dd 误写产生的普通文件
    adb.sh("test -e /dev/rpmsg_diag && test ! -c /dev/rpmsg_diag && rm -f /dev/rpmsg_diag || true")

    _, out, _ = adb.sh("grep -q '^diag_chan ' /proc/modules && echo YES || echo NO")
    if out.strip() != "YES":
        if not module_path.exists():
            raise RuntimeError(f"找不到 diag_chan.ko：{module_path}")
        adb.push(module_path, "/tmp/diag_chan.ko")
        rc, out, err = adb.sh("insmod /tmp/diag_chan.ko", check=False)
        if rc != 0:
            # 可能并发已加载，再检查一次
            _, out2, _ = adb.sh("grep -q '^diag_chan ' /proc/modules && echo YES || echo NO")
            if out2.strip() != "YES":
                raise RuntimeError(f"insmod /tmp/diag_chan.ko 失败：{out}{err}")

    deadline = time.time() + 12
    while time.time() < deadline:
        if _misc_exists(adb):
            break
        # 清理 driver_override 并触发 DIAG 设备重新匹配驱动
        devdir = "/sys/bus/rpmsg/devices/remoteproc0:smd-edge.DIAG.-1.-1"
        cmd = (
            f"if [ -e {devdir}/driver_override ]; then : > {devdir}/driver_override; fi; "
            "if [ -e /sys/bus/rpmsg/drivers_probe ]; then "
            "echo 'remoteproc0:smd-edge.DIAG.-1.-1' > /sys/bus/rpmsg/drivers_probe 2>/dev/null || true; "
            "fi"
        )
        adb.sh(cmd)
        time.sleep(1)

    if not _misc_exists(adb):
        _, dm, _ = adb.sh("dmesg | grep -i diag_chan | tail -n 10")
        raise RuntimeError("DIAG 通道没有暴露 /dev/rpmsg_diag。dmesg：\n" + dm)

    _create_diag_node(adb)
    if not _dev_is_char(adb):
        raise RuntimeError("创建 /dev/rpmsg_diag 字符设备失败")


def rmtfs_processes(adb: Adb):
    """返回当前运行的 rmtfs 进程列表：[{'pid':..., 'cmdline':..., 'readonly': bool}]"""
    cmd = (
        'for f in /proc/[0-9]*/cmdline; do '
        'c=$(tr "\\0" " " < "$f" 2>/dev/null); '
        'case "$c" in /usr/sbin/rmtfs*) echo "${f%/cmdline}|$c";; esac; '
        'done'
    )
    _, out, _ = adb.sh(cmd)
    procs = []
    for line in out.strip().splitlines():
        if "|" not in line:
            continue
        pidpart, cmdline = line.split("|", 1)
        pid = pidpart.rsplit("/", 1)[-1]
        tokens = cmdline.split()
        readonly = any(
            t.startswith("-") and not t.startswith("--") and "r" in t[1:]
            for t in tokens
        )
        procs.append({"pid": pid, "cmdline": cmdline.strip(), "readonly": readonly})
    return procs


def _modem_state(adb: Adb) -> str:
    _, out, _ = adb.sh("cat /sys/class/remoteproc/remoteproc0/state 2>/dev/null || true")
    return out.strip()


def _read_packet(adb: Adb, wait_sec: int = 2):
    """从 /dev/rpmsg_diag 读取一个 rpmsg 包，返回 bytes 或 None。"""
    cmd = (
        f"timeout {wait_sec} dd if=/dev/rpmsg_diag bs=4096 count=1 2>/dev/null "
        "| hexdump -v -e '1/1 \"%02x\"'"
    )
    rc, out, _ = adb.sh(cmd, timeout=wait_sec + 6)
    hx = re.sub(r"\s+", "", out)
    if not hx:
        return None
    try:
        return bytes.fromhex(hx)
    except ValueError:
        return None


def _send_request(adb: Adb, req: bytes):
    local = adb.tmpdir / "req.bin"
    local.write_bytes(req)
    adb.push(local, "/tmp/ow_req.bin")
    rc, out, err = adb.sh(
        "dd if=/tmp/ow_req.bin of=/dev/rpmsg_diag bs=64 count=1 2>&1",
        check=False,
    )
    if rc != 0:
        raise RuntimeError(f"写 /dev/rpmsg_diag 失败：{out}{err}")


def transact(adb: Adb, req: bytes, matcher, timeout: float = 8.0, desc: str = ""):
    """发送一帧原始 QCDM 请求，循环读回并过滤日志/无关包，直到 matcher 命中。"""
    _send_request(adb, req)
    deadline = time.time() + timeout
    while time.time() < deadline:
        raw = _read_packet(adb)
        if raw is None:
            continue
        payload = decode_packet(raw)
        if payload is None:
            continue
        if matcher(payload):
            return payload
    raise TimeoutError(f"等待响应超时：{desc}")


def nv_read(adb: Adb, sim: int, timeout: float = 8.0) -> bytes:
    """读取 NV550/NV551，返回 8 字节 IMEI 编码（未设置时返回 b''）。"""
    nv = 550 + sim
    req = bytes([0x4B, 0x30, 0x01, 0x00, 0x26, 0x02, sim, 0x00])

    def matcher(p):
        return len(p) >= 9 and p[:8] == req

    p = transact(adb, req, matcher, timeout=timeout, desc=f"NV{nv} 读取")
    ln = p[8]
    if ln > 8 or len(p) < 9 + ln:
        raise RuntimeError(f"NV{nv} 读取响应长度异常：len={ln}, payload={p[:24].hex()}")
    return p[9:9 + ln]


def nv_write(adb: Adb, sim: int, enc: bytes, timeout: float = 10.0):
    """写入 NV550/NV551，并等待 modem 回显确认。"""
    nv = 550 + sim
    if len(enc) != 8:
        raise ValueError("IMEI 编码必须是 8 字节")
    req = bytes([0x4B, 0x30, 0x02, 0x00, 0x26, 0x02, sim, 0x00, 0x08]) + enc

    def matcher(p):
        return len(p) >= len(req) and p[:len(req)] == req

    transact(adb, req, matcher, timeout=timeout, desc=f"NV{nv} 写入确认")


def efs_sync(adb: Adb, timeout: float = 30.0) -> str:
    """
    执行 EFS2 同步并等待完成。
    返回 'already'（已经同步）或 'committed'（本次已落盘）。
    协议字段：
      SYNC_NO_WAIT  : 4b 13 30 00 <u16 token> "/" 00
      GET_SYNC_STATUS: 4b 13 31 00 <u16 token> <u32 id> "/" 00
      返回末尾 8 字节为 <u32 id> <u32 errno>；errno=0x132 表示 already in sync；
      errno=0 则用 id 轮询状态，状态响应最后 5 字节为 <u8 done><u32 errno>。
    """
    token = secrets.randbelow(0xFFFE) + 1
    tok = struct.pack("<H", token)
    req = b"\x4b\x13\x30\x00" + tok + b"/\x00"

    def sync_matcher(p):
        return len(p) >= 14 and p[:6] == b"\x4b\x13\x30\x00" + tok

    p = transact(adb, req, sync_matcher, timeout=10, desc="EFS2 SYNC_NO_WAIT")
    sync_id, err = struct.unpack("<II", p[-8:])
    if err == 0x132:
        print("[*] EFS2 同步：modem 返回 0x132（already in sync，当前已同步）")
        return "already"
    if err != 0:
        raise RuntimeError(f"EFS2 SYNC_NO_WAIT 返回错误码：0x{err:08x}")

    print(f"[*] EFS2 同步中：token=0x{token:04x}, id={sync_id}，开始轮询状态…")
    deadline = time.time() + timeout

    last = None
    while time.time() < deadline:
        # 注意：QMSL 在每次 GET_SYNC_STATUS 时会重新取一个 tick 作为请求头字段，
        # 不能复用 SYNC_NO_WAIT 的 token；否则 modem 会一直返回 done=0。
        poll_tick = secrets.randbelow(0xFFFE) + 1
        poll_tok = struct.pack("<H", poll_tick)
        status_req = b"\x4b\x13\x31\x00" + poll_tok + struct.pack("<I", sync_id) + b"/\x00"

        def status_matcher(p, _tok=poll_tok):
            return len(p) >= 11 and p[:6] == b"\x4b\x13\x31\x00" + _tok

        try:
            sp = transact(adb, status_req, status_matcher, timeout=4, desc="EFS2 GET_SYNC_STATUS")
        except TimeoutError:
            continue
        tail = sp[6:]
        if len(tail) >= 5:
            done = tail[-5]
            serr = struct.unpack("<I", tail[-4:])[0]
            last = (done, serr)
            if serr != 0:
                raise RuntimeError(f"EFS2 同步状态返回错误码：0x{serr:08x}")
            if done == 1:
                print("[*] EFS2 同步完成（done=1）")
                return "committed"
        time.sleep(0.3)

    raise TimeoutError(f"等待 EFS2 同步超时（{timeout:.0f}s），最后状态={last}")


def ensure_diag_and_rmtfs(adb: Adb, module_path: Path):
    """确保 DIAG 可用且 rmtfs 为可写模式；否则切换 rmtfs 并等待 modem 恢复。"""
    ensure_diag_module(adb, module_path)

    procs = rmtfs_processes(adb)
    has_ro = any(p["readonly"] for p in procs)
    has_rw = any((not p["readonly"]) for p in procs)

    if has_ro or not has_rw or _modem_state(adb) != "running":
        print("[*] 当前 rmtfs 为只读(-r)或 modem 未就绪，切换为可写 rmtfs（modem 会自动重启一次，约 5~10 秒）…")
        adb.sh(
            "/etc/init.d/rmtfs stop >/dev/null 2>&1; "
            "sleep 1; "
            "setsid nohup /usr/sbin/rmtfs -P -s >/tmp/rmtfs_ow.log 2>&1 < /dev/null & "
            "echo started",
            timeout=30,
        )
        time.sleep(3)

        deadline = time.time() + 45
        ready = False
        while time.time() < deadline:
            procs = rmtfs_processes(adb)
            rw = any(not p["readonly"] for p in procs)
            state = _modem_state(adb)
            diag_char = _dev_is_char(adb)
            if rw and state == "running" and diag_char:
                # 稳定一下再确认，避免正好处于崩溃前瞬间
                time.sleep(1.5)
                if _modem_state(adb) != "running":
                    continue
                adb.sh("chmod 666 /dev/rpmsg_diag")
                try:
                    nv_read(adb, NV550, timeout=5)
                    ready = True
                    break
                except Exception:
                    pass
            time.sleep(1)

        if not ready:
            _, log, _ = adb.sh("cat /tmp/rmtfs_ow.log 2>/dev/null | tail -n 10")
            raise RuntimeError(
                "切换可写 rmtfs 后 modem/DIAG 未恢复。\n"
                f"rmtfs 日志：{log}\n"
                "请确认 /usr/sbin/rmtfs 可执行且分区标签 /dev/disk/by-partlabel/modemst1、modemst2 存在。"
            )
        print("[*] rmtfs 已切换为可写模式，modem 已恢复运行")
    else:
        # 已经是可写 rmtfs，仅确保节点权限
        adb.sh("chmod 666 /dev/rpmsg_diag")

    ensure_diag_module(adb, module_path)


def part_write_sectors(adb: Adb, part: str):
    """读取 /sys/block/mmcblk0/mmcblk0<part>/stat 的写次数与写扇区数。"""
    _, out, _ = adb.sh(f"cat /sys/block/mmcblk0/mmcblk0{part}/stat 2>/dev/null || true")
    vals = out.split()
    if len(vals) <= 6:
        return None
    return int(vals[4]), int(vals[6])




DEFAULT_TAC = "86668406"
PART_SIZE = 2097152
DIAG_KO_SHA256 = "441c6cacc0982c0863dbc787ea3d6bbf6028c442ed9e70b69fdf3a67ee56ded8"
DIAG_MODULE_B64 = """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AAAAAAAAAAAAAAAAAAAAAGRpYWdfY2hhbgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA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aXZlcl9leGl0AGRpYWdfY2hhbl9yZWFkAGRpYWdfY2hhbl9yZWxlYXNlAF9fbW9kX2RldmljZV90YWJsZV9fa21vZF9kaWFnX2NoYW5fX3JwbXNnX19kaWFnX2NoYW5faWRfdGFibGUAZGlhZ19jaGFuX2ZvcHMAZGlhZ19jaGFuX2RyaXZlcgBfX2tleS4zAF9fVU5JUVVFX0lEX2FkZHJlc3NhYmxlX2NsZWFudXBfbW9kdWxlXzU5NABfX1VOSVFVRV9JRF9hZGRyZXNzYWJsZV9pbml0X21vZHVsZV81OTMAX19VTklRVUVfSURfbW9kaW5mb181OTYAX19VTklRVUVfSURfbW9kaW5mb181OTUALkwxNDQ3MgIxAGRpYWdfY2hhbi5tb2QuYwBfX1VOSVFVRV9JRF9tb2RpbmZvXzQ0MgBfX1VOSVFVRV9JRF9tb2RpbmZvXzQ0MQBfX1VOSVFVRV9JRF9tb2RpbmZvXzQ0MABfX1VOSVFVRV9JRF9tb2RpbmZvXzQzOQBfX1VOSVFVRV9JRF9tb2RpbmZvXzQzNwBfX1VOSVFVRV9JRF9tb2RpbmZvXzQzNgBtaXNjX2RlcmVnaXN0ZXIAZGV2bV9rbWFsbG9jAHNrYl9wdXQAX190aGlzX21vZHVsZQBzbnByaW50ZgBtZW1kdXBfdXNlcgBza2JfZGVxdWV1ZQBmaW5pc2hfd2FpdABjbGVhbnVwX21vZHVsZQBtZW1jcHkAa2ZyZWUAcHJlcGFyZV90b193YWl0X2V2ZW50AF9fd2FrZV91cABpbml0X21vZHVsZQBza2JfcXVldWVfcHVyZ2VfcmVhc29uAHNjaGVkdWxlAF9fc3RhY2tfY2hrX2ZhaWwAX19hcmNoX2NvcHlfdG9fdXNlcgBfX2FsbG9jX3NrYgBfZGV2X2luZm8Ac2tiX3F1ZXVlX3RhaWwAc2l6ZWRfc3Ryc2NweQBpbml0X3dhaXRfZW50cnkAX19yZWdpc3Rlcl9ycG1zZ19kcml2ZXIAc2tfc2tiX3JlYXNvbl9kcm9wAHJwbXNnX2Rlc3Ryb3lfZXB0AHVucmVnaXN0ZXJfcnBtc2dfZHJpdmVyAHJwbXNnX2NyZWF0ZV9lcHQAbWlzY19yZWdpc3RlcgBfX2luaXRfd2FpdHF1ZXVlX2hlYWQAcnBtc2dfc2VuZAAAAAAAAAAAAAAFAQAABAAAAAgEAAAAAAAABAAAAAAAAAAFAQAANQAAAAAAAAAAAAAAIAAAAAAAAAAbAQAAPwAAAAAAAAAAAAAAKAAAAAAAAAAbAQAAWAAAAAAAAAAAAAAANAAAAAAAAAAbAQAATQAAAAAAAAAAAAAAeAAAAAAAAAAbAQAARAAAAAAAAAAAAAAAlAAAAAAAAAAbAQAAXQAAAAAAAAAAAAAAoAAAAAAAAAAbAQAASQAAAAAAAAAAAAAAKAEAAAAAAAAbAQAAQAAAAAAAAAAAAAAAPAEAAAAAAAATAQAABwAAAAAAAAAAAAAASAEAAAAAAAAVAQAABwAAAAAAAAAAAAAATAEAAAAAAAATAQAADAAAAAAAAAAAAAAAUAEAAAAAAAAVAQAADAAAAAAAAAAAAAAAYAEAAAAAAAAbAQAAXAAAAAAAAAAAAAAAeAEAAAAAAAAbAQAAVAAAAAAAAAAAAAAAlAEAAAAAAAATAQAABAAAAEAEAAAAAAAAmAEAAAAAAAAVAQAABAAAAEAEAAAAAAAAqAEAAAAAAAAbAQAAWgAAAAAAAAAAAAAAxAEAAAAAAAATAQAADAAAABAAAAAAAAAAyAEAAAAAAAAVAQAADAAAABAAAAAAAAAAzAEAAAAAAAAbAQAAQwAAAAAAAAAAAAAADAIAAAAAAAATAQAADAAAAIgAAAAAAAAAEAIAAAAAAAAVAQAADAAAAIgAAAAAAAAAKAIAAAAAAAAbAQAAWwAAAAAAAAAAAAAAOAIAAAAAAAAbAQAAWAAAAAAAAAAAAAAAjAIAAAAAAAAbAQAATwAAAAAAAAAAAAAAnAIAAAAAAAATAQAADAAAACAAAAAAAAAAoAIAAAAAAAAVAQAADAAAACAAAAAAAAAApAIAAAAAAAAbAQAAUgAAAAAAAAAAAAAAAAMAAAAAAAAbAQAARQAAAAAAAAAAAAAAXAMAAAAAAAAbAQAAUAAAAAAAAAAAAAAAcAMAAAAAAAAbAQAAVwAAAAAAAAAAAAAAtAMAAAAAAAAbAQAAVQAAAAAAAAAAAAAAwAMAAAAAAAAbAQAATgAAAAAAAAAAAAAA3AMAAAAAAAAbAQAASgAAAAAAAAAAAAAA9AMAAAAAAAAbAQAARgAAAAAAAAAAAAAANAQAAAAAAAAbAQAATwAAAAAAAAAAAAAAeAQAAAAAAAAbAQAAUQAAAAAAAAAAAAAAiAQAAAAAAAAbAQAAQQAAAAAAAAAAAAAAlAQAAAAAAAAbAQAASAAAAAAAAAAAAAAAoAQAAAAAAAAbAQAAUwAAAAAAAAAAAAAAtAQAAAAAAAAbAQAASwAAAAAAAAAAAAAACAAAAAAAAAATAQAAQgAAAAAAAAAAAAAADAAAAAAAAAATAQAACAAAAAAAAAAAAAAAFAAAAAAAAAAVAQAAQgAAAAAAAAAAAAAAGAAAAAAAAAAVAQAACAAAAAAAAAAAAAAAHAAAAAAAAAAbAQAAVgAAAAAAAAAAAAAACAAAAAAAAAATAQAACAAAAAAAAAAAAAAADAAAAAAAAAAVAQAACAAAAAAAAAAAAAAAFAAAAAAAAAAbAQAAWQAAAAAAAAAAAAAAAAAAAAAAAAABAQAADAAAAEgAAAAAAAAAmAAAAAAAAAABAQAADAAAAJgBAAAAAAAAoAAAAAAAAAABAQAABAAAAOAAAAAAAAAAqAAAAAAAAAABAQAABAAAAAgAAAAAAAAAAAAAAAAAAAABAQAARwAAAAAAAAAAAAAAAAAAAAAAAAABAQAATAAAAAAAAAAAAAAAMAEAAAAAAAABAQAATAAAAAAAAAAAAAAAGAQAAAAAAAABAQAARwAAAAAAAAAAAAAAiAAAAAAAAAABAQAAQgAAAAAAAAAAAAAAoAAAAAAAAAABAQAABAAAALACAAAAAAAAqAAAAAAAAAABAQAABAAAAEgAAAAAAAAA8AAAAAAAAAABAQAABAAAAAAAAAAAAAAAAAEAAAAAAAABAQAABAAAAOAEAAAAAAAAAC5zeW10YWIALnN0cnRhYgAuc2hzdHJ0YWIALm5vdGUuZ251LmJ1aWxkLWlkAC5ub3RlLkxpbnV4AC5yZWxhX19idWdfdGFibGUALnJlbGEudGV4dAAucmVsYS5pbml0LnRleHQALnJlbGEuZXhpdC50ZXh0AC5ic3MALnJlbGEuZGF0YQAucmVsYS5leGl0LmRhdGEALnJlbGEuaW5pdC5kYXRhAC5yZWxhLmdudS5saW5rb25jZS50aGlzX21vZHVsZQAucmVsYS5yb2RhdGEALm1vZGluZm8ALmluaXQucGx0AC5pbml0LnRleHQuZnRyYWNlX3RyYW1wb2xpbmUALm5vdGUuR05VLXN0YWNrAC5jb21tZW50AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABsAAAAHAAAAAgAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAJAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAuAAAABwAAAAIAAAAAAAAAAAAAAAAAAABkAAAAAAAAADAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAPwAAAAEAAAADAAAAAAAAAAAAAAAAAAAAmAAAAAAAAAAMAAAAAAAAAAAAAAAAAAAACAAAAAAAAAAAAAAAAAAAADoAAAAEAAAAQAAAAAAAAAAAAAAAAAAAACAcAAAAAAAAMAAAAAAAAAAdAAAAAwAAAAgAAAAAAAAAGAAAAAAAAABQAAAAAQAAAAYAAAAAAAAAAAAAAAAAAADAAAAAAAAAAOgEAAAAAAAAAAAAAAAAAAAgAAAAAAAAAAAAAAAAAAAASwAAAAQAAABAAAAAAAAAAAAAAAAAAAAAUBwAAAAAAADAAwAAAAAAAB0AAAAFAAAACAAAAAAAAAAYAAAAAAAAAFsAAAABAAAABgAAAAAAAAAAAAAAAAAAAKgFAAAAAAAALAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAABWAAAABAAAAEAAAAAAAAAAAAAAAAAAAAAQIAAAAAAAAHgAAAAAAAAAHQAAAAcAAAAIAAAAAAAAABgAAAAAAAAAawAAAAEAAAAGAAAAAAAAAAAAAAAAAAAA1AUAAAAAAAAkAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAGYAAAAEAAAAQAAAAAAAAAAAAAAAAAAAAIggAAAAAAAASAAAAAAAAAAdAAAACQAAAAgAAAAAAAAAGAAAAAAAAAB2AAAACAAAAAMAAAAAAAAAAAAAAAAAAAD4BQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAIAAAAAAAAAAAAAAAAAAAAgAAAAAEAAAADAAAAAAAAAAAAAAAAAAAA+AUAAAAAAADAAAAAAAAAAAAAAAAAAAAACAAAAAAAAAAAAAAAAAAAAHsAAAAEAAAAQAAAAAAAAAAAAAAAAAAAANAgAAAAAAAAYAAAAAAAAAAdAAAADAAAAAgAAAAAAAAAGAAAAAAAAACLAAAAAQAAAAMAAAAAAAAAAAAAAAAAAAC4BgAAAAAAAAgAAAAAAAAAAAAAAAAAAAAIAAAAAAAAAAAAAAAAAAAAhgAAAAQAAABAAAAAAAAAAAAAAAAAAAAAMCEAAAAAAAAYAAAAAAAAAB0AAAAOAAAACAAAAAAAAAAYAAAAAAAAAJsAAAABAAAAAwAAAAAAAAAAAAAAAAAAAMAGAAAAAAAACAAAAAAAAAAAAAAAAAAAAAgAAAAAAAAAAAAAAAAAAACWAAAABAAAAEAAAAAAAAAAAAAAAAAAAABIIQAAAAAAABgAAAAAAAAAHQAAABAAAAAIAAAAAAAAABgAAAAAAAAAqwAAAAEAAAADAAAAAAAAAAAAAAAAAAAAAAcAAAAAAABABAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAKYAAAAEAAAAQAAAAAAAAAAAAAAAAAAAAGAhAAAAAAAAMAAAAAAAAAAdAAAAEgAAAAgAAAAAAAAAGAAAAAAAAADKAAAAAQAAAAIAAAAAAAAAAAAAAAAAAABACwAAAAAAAGACAAAAAAAAAAAAAAAAAAAIAAAAAAAAAAAAAAAAAAAAxQAAAAQAAABAAAAAAAAAAAAAAAAAAAAAkCEAAAAAAAB4AAAAAAAAAB0AAAAUAAAACAAAAAAAAAAYAAAAAAAAANIAAAABAAAAAgAAAAAAAAAAAAAAAAAAAKANAAAAAAAA/wAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAADgAAAAAQAAAAYAAAAAAAAAAAAAAAAAAACfDgAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAA2wAAAAEAAAACAAAAAAAAAAAAAAAAAAAAoA4AAAAAAAABAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAOoAAAABAAAABgAAAAAAAAAAAAAAAAAAAKEOAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAADlAAAAAQAAAAIAAAAAAAAAAAAAAAAAAACiDgAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAgEAAAEAAAAAAAAAAAAAAAAAAAAAAAAAow4AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAABIBAAABAAAAMAAAAAAAAAAAAAAAAAAAAKMOAAAAAAAAVAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAQAAAAAAAAABAAAAAgAAAAAAAAAAAAAAAAAAAAAAAAD4DgAAAAAAANAIAAAAAAAAHgAAAD8AAAAIAAAAAAAAABgAAAAAAAAACQAAAAMAAAAAAAAAAAAAAAAAAAAAAAAAyBcAAAAAAABXBAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAABEAAAADAAAAAAAAAAAAAAAAAAAAAAAAAAgiAAAAAAAAGwEAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAA="""

TAC_POOLS = {
    "zte": ["86668406"],
    "apple": ["35391308", "35404806", "35691907", "35876109"],
    "samsung": ["35209908", "35433708", "35166106", "35824005"],
    "google": ["35161309", "35824907", "35910308"],
    "huawei": ["86081603", "86173303", "86520104", "86428004"],
    "xiaomi": ["86128403", "86221203", "86617604", "86073705"],
}


def make_luhn_imei(body14: str) -> str:
    if not re.fullmatch(r"\d{14}", body14):
        raise ValueError("IMEI 前 14 位必须是数字")
    for check in "0123456789":
        if luhn_valid(body14 + check):
            return body14 + check
    raise RuntimeError("无法计算 IMEI 校验位")


def generate_imei(prefix: str = None) -> str:
    """生成通过 Luhn 校验的 15 位 IMEI；prefix 为空则随机任意 8 位号段。"""
    if prefix is None or str(prefix).strip() == "":
        # 任意号段：随机 8 位 TAC，首位避免 0
        tac = str(secrets.randbelow(90000000) + 10000000)
    else:
        tac = str(prefix).strip()
        if not re.fullmatch(r"\d{8}", tac):
            raise ValueError("TAC 前缀必须是 8 位数字")
    while True:
        serial = f"{secrets.randbelow(1000000):06d}"
        return make_luhn_imei(tac + serial)


def generate_brand_imei(brand: str) -> str:
    if brand not in TAC_POOLS:
        raise ValueError(f"未知品牌：{brand}")
    tac = secrets.choice(TAC_POOLS[brand])
    return generate_imei(tac)


def extract_diag_module() -> Path:
    """把内嵌的 diag_chan.ko 释放到临时目录，返回本地路径。"""
    data = base64.b64decode("".join(DIAG_MODULE_B64.split()))
    h = hashlib.sha256(data).hexdigest()
    if h != DIAG_KO_SHA256:
        raise RuntimeError("内置 diag_chan.ko 校验失败")
    p = Path(tempfile.gettempdir()) / "w001_diag_chan.ko"
    if (not p.exists()) or hashlib.sha256(p.read_bytes()).hexdigest() != DIAG_KO_SHA256:
        p.write_bytes(data)
    return p


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def update_pkg_doc_imei(path: Path, imei: str):
    if not path.exists():
        return
    raw = path.read_bytes()
    bom = raw.startswith(b"\xef\xbb\xbf")
    text = raw.decode("utf-8-sig")
    orig = text
    if path.name == "README.txt":
        text = re.sub(
            r"- 基带 NV 已更新：[^\r\n]*",
            f"- 基带 NV 已更新：modemst1/modemst2 为脚本在线写入同步后的新串号镜像，IMEI = {imei}。",
            text,
            count=1,
        )
    text, _ = re.subn(r"(IMEI[^\d\r\n]{0,12})\d{15}", lambda m: m.group(1) + imei, text)
    if text != orig:
        data = text.encode("utf-8")
        if bom:
            data = b"\xef\xbb\xbf" + data
        path.write_bytes(data)
        print(f"[*] 已更新说明中的 IMEI：{path.name}")


def replace_package_modemst(pkg: Path, src1: Path, src2: Path, imei: str):
    """用新导出的 modemst1/2 替换刷机包镜像，更新说明文字并重算/校验 SHA256SUMS。"""
    img = pkg / "img"
    if not img.is_dir():
        raise FileNotFoundError(f"刷机包 img 目录不存在：{img}")
    for name, src in (("modemst1.bin", src1), ("modemst2.bin", src2)):
        data = src.read_bytes()
        if len(data) != PART_SIZE:
            raise ValueError(f"{src} 大小异常：{len(data)}（期望 {PART_SIZE}）")
        dst = img / name
        old_hex = sha256_file(dst) if dst.exists() else "(不存在)"
        dst.write_bytes(data)
        new_hex = sha256_file(dst)
        print(f"[*] 刷机包 img/{name}：{old_hex[:12]} -> {new_hex[:12]}  SHA256={new_hex}")

    update_pkg_doc_imei(pkg / "README.txt", imei)
    update_pkg_doc_imei(pkg / "flash_9008.ps1", imei)

    sums_path = pkg / "SHA256SUMS.txt"
    if not sums_path.exists():
        raise FileNotFoundError(f"找不到 {sums_path}")
    raw_lines = sums_path.read_text(encoding="utf-8-sig").splitlines()
    new_lines = []
    updated = 0
    for line in raw_lines:
        if not line.strip():
            continue
        if "  " not in line:
            raise ValueError(f"SHA256SUMS.txt 行格式异常：{line!r}")
        old_hash, rel = line.split("  ", 1)
        target = pkg / rel.replace("\\", "/")
        if not target.exists():
            raise FileNotFoundError(f"SHA256SUMS.txt 引用的文件不存在：{target}")
        new_hash = sha256_file(target)
        if new_hash.lower() != old_hash.lower():
            updated += 1
        new_lines.append(f"{new_hash}  {rel}")
    sums_path.write_text("\r\n".join(new_lines) + "\r\n", encoding="utf-8", newline="")
    print(f"[*] SHA256SUMS.txt 已重算：共 {len(new_lines)} 项，变更 {updated} 项")

    bad = 0
    for line in new_lines:
        h, rel = line.split("  ", 1)
        target = pkg / rel.replace("\\", "/")
        if (not target.exists()) or sha256_file(target).lower() != h.lower():
            bad += 1
            print(f"[错误] 校验失败：{rel}")
    if bad:
        raise RuntimeError(f"SHA256SUMS 校验失败：{bad}/{len(new_lines)} 项不一致")
    print(f"[+] 刷机包 SHA256SUMS 校验通过：{len(new_lines)} 项全部一致")


def run_online_change(imei: str, args):
    enc = encode_imei(imei)
    if decode_imei(enc) != imei:
        raise RuntimeError("IMEI 编解码自检失败")
    if not luhn_valid(imei):
        print("[!] 注意：该 IMEI 未通过 Luhn 校验位检查，脚本仍按原样写入（不做修改）")

    script_dir = Path(__file__).resolve().parent
    out_dir = Path(args.out_dir) if args.out_dir else (script_dir / "exports" / imei)
    out_dir.mkdir(parents=True, exist_ok=True)
    module_path = extract_diag_module()

    adb = Adb(args.adb, args.serial)
    check_adb(adb)

    print(f"[*] 目标 IMEI：{imei} -> NV 编码：{enc.hex()}")
    ensure_diag_and_rmtfs(adb, module_path)

    cur550 = nv_read(adb, NV550)
    cur551 = nv_read(adb, NV551)
    print(f"[*] 当前 NV550：{decode_imei(cur550) if len(cur550) == 8 else '(空)'}")
    print(f"[*] 当前 NV551：{decode_imei(cur551) if len(cur551) == 8 else '(空)'}")

    before_w = {"p7": part_write_sectors(adb, "p7"), "p8": part_write_sectors(adb, "p8")}
    changed = (cur550 != enc) or (cur551 != enc)

    print("[*] 写 NV550 …")
    nv_write(adb, NV550, enc)
    print("[*] 写 NV551 …")
    nv_write(adb, NV551, enc)

    rb550 = nv_read(adb, NV550)
    rb551 = nv_read(adb, NV551)
    if rb550 != enc or rb551 != enc:
        raise RuntimeError(
            f"NV 回读不一致：NV550={rb550.hex()} NV551={rb551.hex()} 期望={enc.hex()}"
        )
    print(f"[*] NV550/NV551 回读确认：{decode_imei(rb550)} / {decode_imei(rb551)}")

    sync_result = efs_sync(adb, timeout=args.sync_timeout)

    time.sleep(0.5)
    after_w = {"p7": part_write_sectors(adb, "p7"), "p8": part_write_sectors(adb, "p8")}
    delta = {}
    for part in ("p7", "p8"):
        b, a = before_w[part], after_w[part]
        delta[part] = None if (b is None or a is None) else (a[0] - b[0], a[1] - b[1])
    print(f"[*] 分区写统计增量：p7={delta['p7']} p8={delta['p8']}")
    if changed:
        wrote = any(d is not None and (d[0] > 0 or d[1] > 0) for d in delta.values())
        if not wrote:
            raise RuntimeError(
                "NV 已改并同步，但 modemst1/2 分区写统计没有增加，写入可能没有落到 eMMC。"
                "请确认 rmtfs 不是只读(-r)。"
            )
        if sync_result == "already":
            print("[!] 注意：本次值与当前值不同，但 modem 返回 already in sync；已按写统计确认落盘。")

    final550 = nv_read(adb, NV550)
    final551 = nv_read(adb, NV551)
    if final550 != enc or final551 != enc:
        raise RuntimeError("同步后 NV 回读不一致")

    print("[*] 清除块设备缓存并导出 /dev/mmcblk0p7、/dev/mmcblk0p8 …")
    adb.sh("sync; echo 3 > /proc/sys/vm/drop_caches 2>/dev/null || true")
    outputs = []
    for part, name in (("p7", "modemst1.bin"), ("p8", "modemst2.bin")):
        remote = f"/tmp/ow_{name}"
        rc, out, err = adb.sh(f"dd if=/dev/mmcblk0{part} of={remote} bs=1M count=2 2>&1", check=False)
        if rc != 0:
            raise RuntimeError(f"读取 /dev/mmcblk0{part} 失败：{out}{err}")
        local = out_dir / name
        adb.pull(remote, local)
        if local.stat().st_size != PART_SIZE:
            raise RuntimeError(f"{name} 大小异常：{local.stat().st_size}（期望 {PART_SIZE}）")
        h = sha256_file(local)
        outputs.append((name, local, h))
        adb.sh(f"rm -f {remote}")

    print("[+] 设备改串完成，导出文件：")
    for name, path, h in outputs:
        print(f"    {name}: {path}  SHA256={h}")
    print(f"[+] 当前设备 IMEI：NV550={decode_imei(final550)}，NV551={decode_imei(final551)}")

    if args.skip_package:
        print("[*] 已指定 --skip-package，跳过刷机包更新。")
    else:
        pkg = Path(args.pkg)
        if pkg.is_dir():
            print(f"[*] 正在更新刷机包：{pkg}")
            replace_package_modemst(pkg, outputs[0][1], outputs[1][1], imei)
            print("[+] 刷机包镜像与校验文件已同步更新。")
        else:
            print(f"[!] 未找到刷机包目录，跳过更新：{pkg}")

    print("[*] 提示：若以后重启设备，OpenWrt 默认 rmtfs 的 -r（只读）会恢复；再次运行本脚本会自动处理。")


def _ask_manual_imei():
    while True:
        try:
            imei = input("请输入 15 位 IMEI：").strip()
        except EOFError:
            return None
        try:
            encode_imei(imei)
            if not luhn_valid(imei):
                print("[!] 注意：该 IMEI 未通过 Luhn 校验位检查，仍按原样写入")
            return imei
        except ValueError as e:
            print(f"[错误] {e}，请重新输入。")


def _confirm_imei(imei, label, regen_fn):
    """生成 IMEI 后先预览：输入 Y 开始改，输入 G 重新生成，输入 Q 退出。"""
    while True:
        print()
        print("------------------------------------------------------------")
        print(f"  当前 IMEI（{label}）：{imei}")
        print("------------------------------------------------------------")
        print("  Y = 开始改串并更新刷机包")
        print("  G = 重新生成")
        print("  Q = 退出")
        try:
            ans = input("请输入 Y / G / Q：").strip().lower()
        except EOFError:
            return None
        if ans == "y":
            return imei
        if ans == "g":
            imei = regen_fn()
            if not imei:
                return None
            print(f"[*] 已重新生成 IMEI（{label}）：{imei}")
            continue
        if ans in ("q", "0"):
            print("[*] 已取消，未改设备。")
            return None
        print("[!] 无效输入，请输入 Y、G 或 Q。")


def interactive_pick_imei(args):
    print("============================================================")
    print(" W001 OpenWrt 单脚本一键改串（含 IMEI 生成 / 写入 / 同步 / 更新刷机包）")
    print("============================================================")
    print()
    print("请选择 IMEI 来源:")
    print("  1. 手动输入 15 位 IMEI")
    print("  2. 随机（任意号段）")
    print("  3. 中兴同款 TAC 86668406（与本机原号段一致）")
    print("  4. 苹果")
    print("  5. 三星")
    print("  6. 谷歌")
    print("  7. 华为")
    print("  8. 小米")
    print("  0. 退出")
    try:
        choice = input("请选择 [1-8，直接回车默认 3]：").strip() or "3"
    except EOFError:
        return None, None
    if choice == "0":
        return None, None
    if choice == "1":
        imei = _ask_manual_imei()
        if not imei:
            return None, None
        imei = _confirm_imei(imei, "手动输入", _ask_manual_imei)
        if not imei:
            return None, None
        return "change", imei
    brand_map = {
        "2": ("random", "随机任意号段"),
        "3": ("zte", "中兴同款 TAC 86668406"),
        "4": ("apple", "苹果"),
        "5": ("samsung", "三星"),
        "6": ("google", "谷歌"),
        "7": ("huawei", "华为"),
        "8": ("xiaomi", "小米"),
    }
    if choice not in brand_map:
        print("[!] 无效选择，退出。")
        return None, None
    key, label = brand_map[choice]
    regen_fn = (lambda: generate_imei(None)) if key == "random" else (lambda: generate_brand_imei(key))
    imei = regen_fn()
    print(f"[*] 已生成 IMEI（{label}）：{imei}（Luhn 校验通过）")
    imei = _confirm_imei(imei, label, regen_fn)
    if not imei:
        return None, None
    print("[*] 开始一键改串并更新刷机包 …")
    return "change", imei


def main():
    parser = argparse.ArgumentParser(description="W001 OpenWrt 单脚本一键改串（含 IMEI 生成、在线写入、导出及刷机包更新）")
    parser.add_argument("--imei", default="", help="指定 15 位 IMEI；不传则进入交互菜单")
    parser.add_argument("--generate", action="store_true", help="自动生成合法 IMEI 并执行改串")
    parser.add_argument("--only-generate", action="store_true", help="只生成一个合法 IMEI 并打印，不改设备")
    parser.add_argument("--prefix", default="", help="生成 IMEI 使用的 8 位 TAC 前缀（不填则随机任意号段）")
    parser.add_argument("--brand", default="", choices=["", "zte", "apple", "samsung", "google", "huawei", "xiaomi"],
                        help="按品牌 TAC 池生成 IMEI：zte/apple/samsung/google/huawei/xiaomi")
    parser.add_argument("--adb", default=DEFAULT_ADB, help=f"adb.exe 路径（默认：{DEFAULT_ADB}）")
    parser.add_argument("--serial", default=DEFAULT_SERIAL, help=f"adb 序列号（默认：{DEFAULT_SERIAL}）")
    parser.add_argument("--out-dir", default="", help="导出目录（默认：脚本目录/exports/IMEI）")
    parser.add_argument("--pkg", default=DEFAULT_PKG, help=f"刷机包目录（默认：{DEFAULT_PKG}）")
    parser.add_argument("--skip-package", action="store_true", help="只改设备并导出，不更新刷机包")
    parser.add_argument("--sync-timeout", type=float, default=30.0, help="EFS2 同步等待超时秒数（默认 30）")
    args = parser.parse_args()

    if args.only_generate:
        imei = generate_brand_imei(args.brand) if args.brand else generate_imei(args.prefix or None)
        print(imei)
        return
    if args.imei:
        imei = args.imei.strip()
        action = "change"
    elif args.generate:
        if args.brand:
            regen_fn = lambda: generate_brand_imei(args.brand)
            label = args.brand
        elif args.prefix:
            regen_fn = lambda: generate_imei(args.prefix)
            label = f"TAC {args.prefix}"
        else:
            regen_fn = lambda: generate_imei(None)
            label = "随机任意号段"
        imei = regen_fn()
        print(f"[*] 已自动生成合法 IMEI（{label}）：{imei}（Luhn 校验通过）")
        imei = _confirm_imei(imei, label, regen_fn)
        if not imei:
            return
        action = "change"
    else:
        action, imei = interactive_pick_imei(args)

    if not action or not imei:
        return
    if action == "only":
        return
    run_online_change(imei, args)


if __name__ == "__main__":
    try:
        main()
    except Exception as e:
        print(f"[错误] {e}", file=sys.stderr)
        sys.exit(1)
