bash <<'REALITY_HY2_INSTALL'
set -euo pipefail
umask 077
if [ "$(id -u)" -ne 0 ]; then
  echo "请以 root 登录 VPS 后执行。" >&2
  exit 1
fi
case "$(uname -m)" in
  x86_64|aarch64) ;;
  *) echo "此脚本支持 x86_64 和 aarch64。" >&2; exit 1 ;;
esac
if [ ! -d /run/systemd/system ]; then
  echo "此脚本需要使用 systemd 的 Linux VPS。" >&2
  exit 1
fi
echo "正在检查安装环境……"
if ! command -v curl >/dev/null || ! command -v python3 >/dev/null || ! command -v openssl >/dev/null || { [ ! -s /etc/ssl/certs/ca-certificates.crt ] && [ ! -s /etc/pki/tls/certs/ca-bundle.crt ]; }; then
  if command -v apt-get >/dev/null; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y ca-certificates curl openssl python3
  elif command -v dnf >/dev/null; then
    dnf install -y ca-certificates curl openssl python3
  elif command -v yum >/dev/null; then
    yum install -y ca-certificates curl openssl python3
  else
    echo "缺少依赖。请安装 curl、openssl、python3 和 CA 证书后重试。" >&2
    exit 1
  fi
fi
python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3,7) else "需要 Python 3.7 或更高版本")'
public_ip() {
  python3 -c 'import ipaddress, sys; a=ipaddress.ip_address(sys.argv[1]); sys.exit(0 if a.is_global and not a.is_multicast else 1)' "$1" 2>/dev/null
}
read -r _ _ address _ <<< "${SSH_CONNECTION:-}"
if ! public_ip "$address"; then
  address=""
  for family in -4 -6; do
    for lookup in https://api64.ipify.org https://ifconfig.me/ip; do
      result=$(curl "$family" -fsS --connect-timeout 4 --max-time 8 "$lookup") || continue
      if public_ip "$result"; then address=$result; break 2; fi
    done
  done
fi
if [ -z "$address" ]; then
  echo "公网地址识别失败，请在服务器终端输入公网 IP：" >/dev/tty
  read -r address </dev/tty
  public_ip "$address" || { echo "公网 IP 无效。" >&2; exit 1; }
fi
echo "正在为 $address 配置 Reality 和 Hysteria2……"
python3 - --server "$address" <<'REALITY_HY2_PY'
#!/usr/bin/env python3
"""Ubuntu/systemd: install Reality and Hysteria2, or repair an existing sbox."""
import argparse
import base64
import fcntl
import hashlib
import ipaddress
import json
import os
import platform
import secrets
import shutil
import subprocess
import sys
import tarfile
import tempfile
import uuid
from pathlib import Path

ROOT = Path("/root/sbox")
BIN = ROOT / "sing-box"
CONFIG = ROOT / "sbconfig_server.json"
UNIT = Path("/etc/systemd/system/sing-box.service")
VERSION = "1.14.6"
BUILDS = {
    "x86_64": ("amd64", "273e16c1c7881bee94d71e2e38f5bbb5e14971995fd8dd4e145394bf6d23311b"),
    "aarch64": ("arm64", "7c38264607307de3d2d715f231833b329d84720da4cfd820400ff7ec7ca0d5ea"),
}


def run(*args, **kwargs):
    return subprocess.run(args, check=True, **kwargs)


def capture(*args, **kwargs):
    return run(*args, stdout=subprocess.PIPE, **kwargs).stdout


def install_binary(tmp):
    arch, digest = BUILDS[platform.machine()]
    name = f"sing-box-{VERSION}-linux-{arch}"
    archive = tmp / "release.tar.gz"
    run("curl", "-fLsS", "--retry", "3", "-o", archive,
        f"https://github.com/SagerNet/sing-box/releases/download/v{VERSION}/{name}.tar.gz")
    if hashlib.sha256(archive.read_bytes()).hexdigest() != digest:
        raise ValueError("下载包 SHA-256 校验失败")
    with tarfile.open(archive, "r:gz") as tar:
        member = tar.getmember(name + "/sing-box")
        if not member.isfile():
            raise ValueError("发行包缺少可执行文件")
        with tar.extractfile(member) as source, (tmp / "sing-box").open("wb") as target:
            shutil.copyfileobj(source, target)
    (tmp / "sing-box").chmod(0o755)
    (tmp / "sing-box").replace(BIN)


def new_config(args):
    keys = capture(BIN, "generate", "reality-keypair").decode().splitlines()
    pair = dict(line.split(":", 1) for line in keys if ":" in line)
    private = pair["PrivateKey"].strip()
    # Unique paths keep existing certificates intact on a retried installation.
    certdir = Path(tempfile.mkdtemp(prefix="hy2-cert-", dir=ROOT))
    key, cert = certdir / "key.pem", certdir / "cert.pem"
    run("openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt",
        "ec_paramgen_curve:prime256v1", "-nodes", "-days", "825",
        "-subj", "/CN=bing.com", "-addext", "subjectAltName=DNS:bing.com",
        "-keyout", key, "-out", cert)
    return {
        "inbounds": [
            {"type": "vless", "tag": "vless-in", "listen": "::", "listen_port": args.reality_port,
             "users": [{"uuid": str(uuid.uuid4()), "flow": "xtls-rprx-vision"}],
             "tls": {"enabled": True, "server_name": args.sni, "reality": {"enabled": True,
                     "handshake": {"server": args.sni, "server_port": 443},
                     "private_key": private, "short_id": [secrets.token_hex(8)]}}},
            {"type": "hysteria2", "tag": "hy2-in", "listen": "::", "listen_port": args.hy2_port,
             "users": [{"password": secrets.token_urlsafe(32)}],
             "tls": {"enabled": True, "alpn": ["h3"], "certificate_path": str(cert), "key_path": str(key)}},
        ],
        "outbounds": [{"type": "direct", "tag": "direct"}], "route": {"final": "direct"},
    }


def public_key(private):
    raw = base64.urlsafe_b64decode(private + "=" * (-len(private) % 4))
    if len(raw) != 32:
        raise ValueError("Reality 私钥长度异常")
    # RFC 8410 PKCS#8 X25519 key. Only its public component enters the profile.
    der = bytes.fromhex("302e020100300506032b656e04220420") + raw
    public = capture("openssl", "pkey", "-inform", "DER", "-pubout", "-outform", "DER", input=der)
    if not public.startswith(bytes.fromhex("302a300506032b656e032100")) or len(public) != 44:
        raise ValueError("Reality 公钥推导失败")
    return base64.urlsafe_b64encode(public[-32:]).decode().rstrip("=")


def profile(cfg, server):
    v = next(i for i in cfg["inbounds"] if i["type"] == "vless" and i["tls"]["reality"]["enabled"])
    h = next(i for i in cfg["inbounds"] if i["type"] == "hysteria2")
    reality = v["tls"]["reality"]
    cert = h["tls"]["certificate_path"]
    subject = capture("openssl", "x509", "-in", cert, "-noout", "-subject", "-nameopt", "RFC2253").decode()
    cn = subject.strip().split("CN=", 1)[1].split(",", 1)[0]
    fingerprint = hashlib.sha256(capture("openssl", "x509", "-in", cert, "-outform", "DER")).hexdigest()
    nodes = [
        {"name": "Reality", "type": "vless", "server": server, "port": v["listen_port"],
         "uuid": v["users"][0]["uuid"], "flow": v["users"][0]["flow"], "tls": True, "udp": True,
         "network": "tcp", "servername": v["tls"]["server_name"], "client-fingerprint": "chrome",
         "reality-opts": {"public-key": public_key(reality["private_key"]), "short-id": reality["short_id"][0]}},
        {"name": "Hysteria2", "type": "hysteria2", "server": server, "port": h["listen_port"],
         "password": h["users"][0]["password"], "sni": cn, "fingerprint": fingerprint, "alpn": ["h3"]},
    ]
    # YAML flow mappings use JSON quoting, including for numeric-looking passwords and short IDs.
    return ("mixed-port: 7890\nmode: rule\nproxies:\n" +
            "".join("  - " + json.dumps(node) + "\n" for node in nodes) +
            "proxy-groups:\n  - {name: Proxy, type: select, proxies: [Reality, Hysteria2]}\n"
            "rules:\n  - MATCH,Proxy\n")


def install(args, tmp):
    if UNIT.exists():
        command = "ExecStart=/root/sbox/sing-box run -c /root/sbox/sbconfig_server.json"
        if command not in UNIT.read_text().splitlines():
            raise ValueError("现有 systemd 服务使用其他启动命令，已停止")
    else:
        unit = subprocess.run(["systemctl", "show", "-p", "FragmentPath", "--value", "sing-box"],
                              stdout=subprocess.PIPE)
        if unit.returncode not in (0, 4) or unit.stdout.strip():
            raise ValueError("无法确认服务位置或检测到其他安装方式，已停止")
    if not BIN.exists():
        install_binary(tmp)
    old = CONFIG.read_bytes() if CONFIG.exists() else None
    cfg = json.loads(old) if old is not None else new_config(args)
    direct_tags = {o.get("tag") for o in cfg["outbounds"] if o["type"] == "direct"}
    for rule in cfg.get("route", {}).get("rules", []):
        if rule.get("action") == "direct":
            if "direct" not in direct_tags:
                raise ValueError("缺少 direct 出站标签")
            rule.update(action="route", outbound="direct")
    candidate = tmp / "candidate.json"
    candidate.write_text(json.dumps(cfg, indent=2) + "\n")
    run(BIN, "check", "-c", candidate)
    output = ROOT / ("clash-" + args.server + ".yaml")
    exported = tmp / "client.yaml"
    exported.write_text(profile(cfg, args.server))
    changed = old is None or cfg != json.loads(old)
    backup = None
    if changed and old is not None:
        backup = ROOT / ("sbconfig_server.json.bak." + uuid.uuid4().hex[:12])
        shutil.copy2(CONFIG, backup)
        print("原配置备份", backup, flush=True)
    if not UNIT.exists():
        with tempfile.NamedTemporaryFile(mode="w", dir=UNIT.parent, delete=False) as f:
            f.write("[Unit]\nDescription=sing-box\nAfter=network-online.target\n"
                    "[Service]\nWorkingDirectory=/root/sbox\nExecStart=/root/sbox/sing-box run -c /root/sbox/sbconfig_server.json\n"
                    "Restart=on-failure\nRestartSec=5\n[Install]\nWantedBy=multi-user.target\n")
        os.chmod(f.name, 0o644)
        os.replace(f.name, UNIT)
    run("systemctl", "daemon-reload")
    if changed:
        candidate.replace(CONFIG)
    try:
        run("systemctl", "restart" if changed else "start", "sing-box")
        import time
        time.sleep(2)
        run("systemctl", "is-active", "--quiet", "sing-box")
    except subprocess.CalledProcessError:
        if backup:
            shutil.copy2(backup, tmp / "restore.json")
            (tmp / "restore.json").replace(CONFIG)
        raise ValueError("启动失败，请查看 journalctl -u sing-box -n 25 --no-pager")
    run("systemctl", "enable", "sing-box")
    exported.replace(output)
    print("服务已启动。用 FinalShell 下载", output)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--server", required=True, help="VPS 公网 IP")
    parser.add_argument("--reality-port", type=int, default=888)
    parser.add_argument("--hy2-port", type=int, default=8443)
    parser.add_argument("--sni", default="itunes.apple.com")
    args = parser.parse_args()
    try:
        args.server = str(ipaddress.ip_address(args.server))
        if not all(0 < p <= 65535 for p in (args.reality_port, args.hy2_port)):
            raise ValueError("端口应为 1 至 65535")
        if os.geteuid() != 0:
            raise ValueError("请在服务器使用 root 运行")
        os.umask(0o077)
        ROOT.mkdir(mode=0o700, exist_ok=True)
        with (ROOT / ".installer.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            with tempfile.TemporaryDirectory(dir=ROOT) as directory:
                install(args, Path(directory))
    except (OSError, ValueError, KeyError, IndexError, StopIteration, subprocess.CalledProcessError) as exc:
        sys.exit(f"安装未完成：{exc}")
REALITY_HY2_PY
REALITY_HY2_INSTALL
