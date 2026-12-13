#!/usr/bin/env bash
# HY2 R5 post-install add-on: APT cache cleanup + root filesystem alerts
# Requires successful GCP HY2 R5 fresh installation.
set -Eeuo pipefail
umask 077

die() { printf 'STOP: %s\n' "$*" >&2; exit 1; }
[[ "${EUID}" -eq 0 ]] || die "Run with sudo/root."
command -v python3 >/dev/null 2>&1 || die "python3 is required."
command -v systemctl >/dev/null 2>&1 || die "systemd is required."

python3 - <<'PY'
import ast, json, os, stat, subprocess, sys
from pathlib import Path

marker = Path("/etc/hysteria/.hy2-r5-ready.json")
complete = Path("/etc/hysteria/.hy2-r5-monitor.json")
monitor = Path("/usr/local/sbin/hy2-traffic-report.py")
token = Path("/etc/hy2-traffic-monitor/cloudflare_api_token")

for p in (marker, complete, monitor, token):
    if p.is_symlink() or not p.is_file():
        raise SystemExit(f"STOP: required R5 file missing or unsafe: {p}")

for p in (marker, complete):
    st = p.stat()
    if st.st_uid != 0 or stat.S_IMODE(st.st_mode) & 0o077:
        raise SystemExit(f"STOP: unsafe permissions on {p}")

m = json.loads(marker.read_text())
c = json.loads(complete.read_text())
if m.get("profile") != "gcp" or c.get("profile") != "gcp" or m.get("id") != c.get("id"):
    raise SystemExit("STOP: R5 GCP marker mismatch")
if not m.get("id") or not m.get("public_ip") or not m.get("iface"):
    raise SystemExit("STOP: incomplete R5 identity marker")

st = token.stat()
if st.st_uid != 0 or stat.S_IMODE(st.st_mode) != 0o600 or not token.read_text().strip():
    raise SystemExit("STOP: Cloudflare token must be root-owned mode 0600")

source = monitor.read_text()
if "RotatingFileHandler" not in source or "maxBytes=1048576" not in source or "backupCount=4" not in source:
    raise SystemExit("STOP: expected R5 1MB/4-backup monitor log rotation not found")

tree = ast.parse(source)
values = {}
for node in tree.body:
    if isinstance(node, ast.Assign):
        for target in node.targets:
            if isinstance(target, ast.Name) and target.id in {"ACCOUNT_ID", "SENDER", "RECIPIENT"}:
                values[target.id] = ast.literal_eval(node.value)
if set(values) != {"ACCOUNT_ID", "SENDER", "RECIPIENT"}:
    raise SystemExit("STOP: cannot read Cloudflare mail settings from the installed R5 monitor")
if not all(isinstance(values[k], str) and values[k] for k in values):
    raise SystemExit("STOP: invalid Cloudflare mail settings")

for service in ("hysteria-server.service", "vnstat.service", "hy2-traffic-monitor.timer"):
    r = subprocess.run(["systemctl", "is-active", "--quiet", service])
    if r.returncode:
        raise SystemExit(f"STOP: required service is not active: {service}")
for service in ("hysteria-server.service", "vnstat.service", "hy2-traffic-monitor.timer"):
    r = subprocess.run(["systemctl", "is-enabled", "--quiet", service])
    if r.returncode:
        raise SystemExit(f"STOP: required service is not enabled: {service}")

print("PREFLIGHT PASS")
print("R5 instance ID:", m["id"])
print("R5 public IP:", m["public_ip"])
print("R5 interface:", m["iface"])
print("R5 monitor log rotation: 1MB, 4 backups")
print("Cloudflare mail settings: read from installed R5 monitor (token not displayed)")
PY

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

cat >"$TMP/apt-cache-clean.sh" <<'EOF'
#!/bin/sh
set -eu
/usr/bin/apt-get clean
/usr/bin/apt-get autoclean -y
EOF
chmod 0755 "$TMP/apt-cache-clean.sh"

cat >"$TMP/apt-cache-clean.service" <<'EOF'
[Unit]
Description=Clean APT package cache without removing installed packages
After=local-fs.target

[Service]
Type=oneshot
User=root
Group=root
UMask=0077
ExecStart=/usr/local/sbin/apt-cache-clean.sh
Nice=10
IOSchedulingClass=idle
EOF

cat >"$TMP/apt-cache-clean.timer" <<'EOF'
[Unit]
Description=Weekly APT cache cleanup

[Timer]
OnCalendar=Sun *-*-* 04:30:00 UTC
Persistent=true
AccuracySec=5min
Unit=apt-cache-clean.service

[Install]
WantedBy=timers.target
EOF

cat >"$TMP/hy2-disk-alert.py" <<'PYEOF'
#!/usr/bin/python3
import argparse
import ast
import json
import os
import shutil
import stat
import tempfile
import urllib.error
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

MONITOR = Path("/usr/local/sbin/hy2-traffic-report.py")
TOKEN_FILE = Path("/etc/hy2-traffic-monitor/cloudflare_api_token")
STATE_DIR = Path("/var/lib/hy2-disk-alert")
STATE_FILE = STATE_DIR / "state.json"
WARN_PCT = 80.0
CRITICAL_PCT = 90.0
RECOVERY_PCT = 75.0


def mail_settings():
    tree = ast.parse(MONITOR.read_text(encoding="utf-8"))
    values = {}
    for node in tree.body:
        if isinstance(node, ast.Assign):
            for target in node.targets:
                if isinstance(target, ast.Name) and target.id in {"ACCOUNT_ID", "SENDER", "RECIPIENT"}:
                    values[target.id] = ast.literal_eval(node.value)
    if set(values) != {"ACCOUNT_ID", "SENDER", "RECIPIENT"}:
        raise RuntimeError("Cannot read mail settings from R5 monitor")
    return values


def read_token():
    if TOKEN_FILE.is_symlink():
        raise RuntimeError("Token path is a symlink")
    st = TOKEN_FILE.stat()
    if st.st_uid != 0 or stat.S_IMODE(st.st_mode) != 0o600:
        raise RuntimeError("Token must be root-owned mode 0600")
    value = TOKEN_FILE.read_text(encoding="utf-8").strip()
    if not value or any(ch.isspace() for ch in value):
        raise RuntimeError("Token is empty or invalid")
    return value


def send_email(subject, body):
    cfg = mail_settings()
    payload = {
        "from": cfg["SENDER"],
        "to": cfg["RECIPIENT"],
        "subject": subject,
        "text": body,
    }
    req = urllib.request.Request(
        f"https://api.cloudflare.com/client/v4/accounts/{cfg['ACCOUNT_ID']}/email/sending/send",
        data=json.dumps(payload, ensure_ascii=False).encode("utf-8"),
        headers={
            "Authorization": f"Bearer {read_token()}",
            "Content-Type": "application/json",
        },
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=30) as response:
            result = json.loads(response.read().decode("utf-8", errors="replace"))
    except urllib.error.HTTPError as exc:
        raise RuntimeError(f"Cloudflare HTTP {exc.code}") from None
    except urllib.error.URLError:
        raise RuntimeError("Cloudflare network/send error; result may be unknown") from None

    if result.get("success") is not True:
        codes = [x.get("code") for x in result.get("errors", []) if isinstance(x, dict)]
        raise RuntimeError(f"Cloudflare API rejected email; error codes={codes}")
    info = result.get("result") or {}
    accepted = set(info.get("delivered") or []) | set(info.get("queued") or [])
    if cfg["RECIPIENT"] not in accepted:
        raise RuntimeError("Cloudflare API did not confirm recipient as delivered/queued")
    print("EMAIL_API_ACCEPTED message_id=" + str(info.get("message_id", "unknown")))


def disk_info():
    usage = shutil.disk_usage("/")
    pct = 100.0 * usage.used / (usage.used + usage.free)
    return usage, pct


def load_state():
    STATE_DIR.mkdir(mode=0o700, parents=True, exist_ok=True)
    st = STATE_DIR.stat()
    if st.st_uid != 0 or stat.S_IMODE(st.st_mode) != 0o700:
        raise RuntimeError("Unsafe disk alert state directory")
    if STATE_FILE.is_symlink():
        raise RuntimeError("Disk alert state file is a symlink")
    if not STATE_FILE.exists():
        return {"schema": 1, "level": 0, "updated_utc": None}
    st = STATE_FILE.stat()
    if st.st_uid != 0 or stat.S_IMODE(st.st_mode) != 0o600:
        raise RuntimeError("Unsafe disk alert state file")
    state = json.loads(STATE_FILE.read_text(encoding="utf-8"))
    if state.get("schema") != 1 or state.get("level") not in (0, 1, 2):
        raise RuntimeError("Unknown disk alert state schema")
    return state


def save_state(state):
    fd, name = tempfile.mkstemp(prefix=".state-", dir=STATE_DIR)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(state, f, ensure_ascii=False, indent=2)
            f.write("\n")
            f.flush()
            os.fsync(f.fileno())
        os.chmod(name, 0o600)
        os.replace(name, STATE_FILE)
        dfd = os.open(STATE_DIR, os.O_DIRECTORY)
        try:
            os.fsync(dfd)
        finally:
            os.close(dfd)
    finally:
        if os.path.exists(name):
            os.unlink(name)


def format_body(title, usage, pct, level):
    total = usage.total / (1024 ** 3)
    used = usage.used / (1024 ** 3)
    free = usage.free / (1024 ** 3)
    return "\n".join([
        title,
        "实例：" + os.uname().nodename,
        "根分区：/",
        f"使用率：{pct:.1f}%",
        f"总容量：{total:.2f} GiB",
        f"已使用：{used:.2f} GiB",
        f"可用：{free:.2f} GiB",
        f"告警状态：{level}",
        "预警阈值：80%；严重阈值：90%；恢复阈值：75%。",
        "检查时间 UTC：" + datetime.now(timezone.utc).isoformat(),
    ])


def main():
    if os.geteuid() != 0:
        raise RuntimeError("Must run as root")
    parser = argparse.ArgumentParser()
    parser.add_argument("--test-email", action="store_true")
    args = parser.parse_args()

    usage, pct = disk_info()
    state = load_state()
    old = int(state["level"])

    if args.test_email:
        send_email(
            "VPS流量报告｜磁盘监控链路测试｜" + os.uname().nodename,
            format_body("磁盘监控邮件链路测试；这不是磁盘告警。", usage, pct, "TEST"),
        )
        return

    if pct <= RECOVERY_PCT:
        new = 0
    elif pct >= CRITICAL_PCT:
        new = 2
    elif pct >= WARN_PCT:
        new = max(old, 1)
    else:
        new = old

    if new > old:
        level_name = "严重告警" if new == 2 else "预警"
        send_email(
            f"VPS流量报告｜磁盘{level_name}｜{pct:.1f}%｜{os.uname().nodename}",
            format_body("根分区磁盘" + level_name, usage, pct, level_name),
        )
        print(f"DISK_ALERT_SENT level={new} pct={pct:.1f}")
    elif new == 0 and old > 0:
        send_email(
            f"VPS流量报告｜磁盘使用率恢复｜{pct:.1f}%｜{os.uname().nodename}",
            format_body("根分区磁盘使用率已恢复", usage, pct, "RECOVERED"),
        )
        print(f"DISK_RECOVERY_SENT pct={pct:.1f}")
    else:
        print(f"DISK_OK pct={pct:.1f} level={old}")

    state["level"] = new
    state["updated_utc"] = datetime.now(timezone.utc).isoformat()
    state["last_pct"] = round(pct, 2)
    save_state(state)


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:
        print(f"STOP: {type(exc).__name__}: {exc}", file=__import__("sys").stderr)
        raise SystemExit(1)
PYEOF
chmod 0755 "$TMP/hy2-disk-alert.py"

cat >"$TMP/hy2-disk-alert.service" <<'EOF'
[Unit]
Description=HY2 root filesystem usage alert
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
User=root
Group=root
UMask=0077
ExecStart=/usr/bin/python3 /usr/local/sbin/hy2-disk-alert.py
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ProtectHome=true
ReadWritePaths=/var/lib/hy2-disk-alert
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6
TimeoutStartSec=60
EOF

cat >"$TMP/hy2-disk-alert.timer" <<'EOF'
[Unit]
Description=Hourly HY2 disk usage check

[Timer]
OnCalendar=*-*-* *:15:00 UTC
Persistent=true
AccuracySec=1min
RandomizedDelaySec=2min
Unit=hy2-disk-alert.service

[Install]
WantedBy=timers.target
EOF

# Refuse to overwrite any existing non-identical file.
install_exact() {
  local src="$1" dst="$2" mode="$3"
  if [[ -e "$dst" || -L "$dst" ]]; then
    [[ -f "$dst" && ! -L "$dst" ]] || die "Unsafe existing path: $dst"
    cmp -s "$src" "$dst" || die "Existing file differs; preserving it: $dst"
  else
    install -o root -g root -m "$mode" "$src" "$dst"
  fi
}

install_exact "$TMP/apt-cache-clean.sh" /usr/local/sbin/apt-cache-clean.sh 0755
install_exact "$TMP/apt-cache-clean.service" /etc/systemd/system/apt-cache-clean.service 0644
install_exact "$TMP/apt-cache-clean.timer" /etc/systemd/system/apt-cache-clean.timer 0644
install_exact "$TMP/hy2-disk-alert.py" /usr/local/sbin/hy2-disk-alert.py 0755
install_exact "$TMP/hy2-disk-alert.service" /etc/systemd/system/hy2-disk-alert.service 0644
install_exact "$TMP/hy2-disk-alert.timer" /etc/systemd/system/hy2-disk-alert.timer 0644

install -d -o root -g root -m 0700 /var/lib/hy2-disk-alert

python3 -m py_compile /usr/local/sbin/hy2-disk-alert.py
systemd-analyze verify \
  /etc/systemd/system/apt-cache-clean.service \
  /etc/systemd/system/apt-cache-clean.timer \
  /etc/systemd/system/hy2-disk-alert.service \
  /etc/systemd/system/hy2-disk-alert.timer

systemctl daemon-reload
systemctl enable --now apt-cache-clean.timer hy2-disk-alert.timer

# Run APT cache cleanup once now; no autoremove and no package removal.
systemctl start apt-cache-clean.service

# Initialize/check disk state immediately. Sends an alert only if already >=80%.
systemctl start hy2-disk-alert.service

systemctl is-active --quiet apt-cache-clean.timer
systemctl is-enabled --quiet apt-cache-clean.timer
systemctl is-active --quiet hy2-disk-alert.timer
systemctl is-enabled --quiet hy2-disk-alert.timer

echo
echo "POSTINSTALL_ADDON_READY"
echo "APT cache: clean + autoclean now and weekly; no autoremove."
echo "Disk alert: hourly; warning 80%, critical 90%, recovery <=75%."
echo "Mail settings/token: reused from the installed R5 monitor; token not displayed."
echo "R5 traffic monitor log rotation: existing 1MB / 4 backups."
echo "Next: optionally run sudo python3 /usr/local/sbin/hy2-disk-alert.py --test-email"
