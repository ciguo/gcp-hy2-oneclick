# GCP HY2 One-click | R6.0.0-rc.1

**Release candidate.** Google Cloud Shell deployment for a personal Hysteria2 server with local traffic and disk monitoring, email reports, and automatic VM shutdown. The complete R6 cloud deployment, reboot and shutdown have not been verified end-to-end on real GCP. Do not use this candidate to migrate an existing production server. No guarantee of zero cloud charges.

## Quick start / 快速开始

Prerequisites: a Google Cloud project with billing enabled, existing default VPC and an authorized SSH route; a Cloudflare Email Sending account with authorized sender and recipient, and a scoped API token. Google registration, payment verification and billing linkage are manual. Review the code before running. The installer does not create broad SSH access or paid monitoring resources.

In Google Cloud Shell, clone this repository and first run a read-only plan (no VM or firewall writes):

```bash
git clone https://github.com/ciguo/gcp-hy2-oneclick.git
cd gcp-hy2-oneclick
bash gcp-hy2-r6-oneclick.sh --self-test
bash gcp-hy2-r6-oneclick.sh --mode create --name hy2-oregon
```

Deploy a new VM only after checking the selected project and billing account:

```bash
bash gcp-hy2-r6-oneclick.sh --mode create --name hy2-oregon --apply
```

For a blank, manually created compatible VM:

```bash
bash gcp-hy2-r6-oneclick.sh --mode install --name YOUR_VM_NAME --zone us-west1-a --apply
```

The installer prompts for your own Cloudflare account ID, sender and recipient, then deployment confirmation and a hidden API token on the VM. Alternatively pass all three non-secret values with `--mail-account`, `--mail-from`, `--mail-to`. Never put the token on the command line or in Git. No personal deployment configuration is distributed.

## Defaults / 默认设置

| Setting | Default |
|---|---|
| Region | us-west1-a; eligible US regions also supported |
| Machine / OS | e2-micro / Debian 13 amd64 |
| Disk | 30 GB pd-standard |
| Network | Standard Tier, ephemeral IPv4 |
| Hysteria2 | v2.14.0 via upstream installer, UDP 443, unique password and certificate |
| TX alerts | 100 / 150 / 180 decimal GB |
| TX shutdown | 190,000,000,000 bytes; local sample about every 10s |
| Reports | hourly checks; ten-day periods and monthly report, UTC |
| Disk alerts | 80%, 90%, recovery at or below 75% |
| Maintenance | weekly APT cache clean, no autoremove; report log rotation |

免费额度按账单账号共享，不是每台 VM 独享。公网 IPv4、系统盘及其他资源可能收费。190GB 仅是本机网卡 TX 触发阈值，不是云端计费硬上限。UTC 与 Pacific 两个月度窗口独立累计，任意一个达到阈值即请求关闭 VM，不相加。采样、计数器重置、关机等可能造成偏差；关机后磁盘保留、临时 IP 可能变化。请检查实际账单，勿人为制造190GB流量测试。

The server-side setup creates a private client bundle (URI, public certificate, client YAML, instructions). Do not publish it. v2rayN: use sing-box, import URI, set SNI `hy2.invalid`, paste the full PEM certificate into the fixed-certificate field, and leave insecure verification disabled. `R6_SERVER_READY` is not proof of Gmail receipt, external connectivity, natural timer firing, reboot or actual shutdown.

## Source / 源码

`src/` contains the readable controller, R5 installer, add-on, egress guard, systemd units and remote worker template. `build.py` regenerates the single-file installer from these sources. Python 3 and Bash are required. Upstream Hysteria2 is downloaded at deployment time; its code/binaries are not included in this repository and retain their upstream licenses.

```bash
python3 build.py
bash gcp-hy2-r6-oneclick.sh --self-test
```

## Official references

- [Google Cloud free features](https://cloud.google.com/free/docs/free-cloud-features)
- [Google Cloud network pricing](https://cloud.google.com/vpc/network-pricing)
- [gcloud compute instances create](https://cloud.google.com/sdk/gcloud/reference/compute/instances/create)
- [Hysteria2 documentation](https://v2.hysteria.network/)
- [Cloudflare Email Sending](https://developers.cloudflare.com/email-service/)

## License

MIT for the original project code, subject to the LICENSE file. Third-party software remains under its respective licenses. See SECURITY.md for reporting security issues. Contributions and reproducible bug reports are welcome; remove credentials, private IPs and personal information from logs.
