# GOAD on Proxmox - Fully Automated Installer

This repository contains a single automation script that installs the **large GOAD lab** (5 VMs, 2 forests, 3 domains) on a fresh Proxmox VE host.

The script provisions a dedicated provisioning container, builds Windows templates with Packer, deploys the lab with Terraform and Ansible via GOAD's `goad.sh`, and (optionally) configures a dedicated internal bridge + NAT for Internet access.

> **Security warning**: GOAD is intentionally vulnerable. Do **not** expose it to production networks or the public Internet. Always keep it isolated.

---

## What the script does

1. **(Optional) Network setup**: creates an internal bridge (`vmbr1`) with `192.168.10.1/24` and enables NAT to the WAN.
2. **Proxmox prep**: creates a `infra_as_code@pve` user, pool `GOAD`, and required roles.
3. **ISO prerequisites**: downloads the VirtIO driver ISO.
4. **Provisioning container**: creates an Ubuntu 22.04 LXC (default ID `9001`).
5. **GOAD tooling**: clones GOAD and runs `scripts/setup_proxmox.sh` inside the CT.
6. **Packer templates**: builds Windows Server 2016/2019 Proxmox templates.
7. **Terraform + GOAD install**: deploys the full GOAD lab via Terraform and Ansible.

---

## Detailed flow (step-by-step)

1. **Host preflight**
   - Installs `jq`, `curl`, `wget` on the Proxmox host.
   - Detects the default VM storage (prefers `local-lvm` with `images` content).
2. **Networking (optional)**
   - Appends `vmbr1` to `/etc/network/interfaces` if missing.
   - Enables IPv4 forwarding and persists it in `/etc/sysctl.d/99-goad.conf`.
   - Installs NAT rules and a `goad-nat.service` systemd unit for persistence.
3. **Proxmox auth**
   - Creates `infra_as_code@pve` if missing.
   - Adds a `Packer` role with VM permissions.
   - Grants `Administrator` role (Terraform requires wide access).
   - Creates a `GOAD` pool if missing.
4. **Provisioning container**
   - Downloads an Ubuntu 22.04 LXC template.
   - Creates an unprivileged CT with nesting + keyctl enabled.
   - Attaches two NICs: WAN (DHCP) and LAB (static).
5. **GOAD bootstrap**
   - Installs dependencies inside the CT.
   - Clones GOAD to `/root/GOAD`.
   - Runs `scripts/setup_proxmox.sh` (official GOAD setup for Proxmox).
6. **Packer builds**
   - Writes `/root/GOAD/packer/proxmox/config.auto.pkrvars.hcl`.
   - Builds `scripts_withcloudinit.iso`.
   - Validates and builds Windows Server 2016 + 2019 templates.
7. **Terraform + Ansible**
   - Writes `/root/GOAD/ad/GOAD/providers/proxmox/terraform/goad.auto.tfvars`.
   - Writes `/root/.goad/goad.ini` (GOAD runtime config).
   - Runs `./goad.sh -t install -l GOAD -p proxmox`.

---

## Requirements

- Fresh Proxmox VE host, root access
- Internet connectivity
- Enough hardware for 5 Windows VMs + provisioning CT
- Storage with `images` content (default autodetected, `local-lvm` preferred)
- Windows Server ISOs (2016 + 2019)

> Windows ISOs are **not** downloaded by default. You must place them manually in `/var/lib/vz/template/iso` or provide direct URLs.

---

## Preflight checklist

Before running the script:
- Confirm Proxmox has Internet access.
- Confirm `vmbr0` is your WAN bridge (or set `WAN_BRIDGE`).
- Ensure you have the Windows Server 2016 + 2019 ISOs.
- Make sure your Proxmox storage supports `images` content.
- Ensure no existing `vmbr1` conflicts (or set `LAB_BRIDGE`).
- If you already use custom firewall rules, review NAT setup (see below).

---

## Sizing guidance (rule of thumb)

GOAD is a **heavy lab**. A minimal comfortable setup is typically:
- 8+ vCPU cores
- 32+ GB RAM
- 200+ GB fast storage

More resources will significantly speed up Packer builds and domain provisioning.

---

## Network topology (defaults)

- WAN bridge: `vmbr0`
- LAB bridge: `vmbr1`
- LAB subnet: `192.168.10.0/24`
- LAB gateway (on Proxmox host): `192.168.10.1`
- Provisioning CT LAB IP: `192.168.10.2/24`
- NAT: `iptables` MASQUERADE from LAB subnet to WAN

If you change the LAB subnet, update **all** of:
- `LAB_SUBNET`
- `LAB_GATEWAY`
- `PROV_CT_NET1_IP`
- `IP_RANGE`

If you already run your own routing/firewall:
- Set `SETUP_NETWORK=0` to skip bridge creation.
- Set `SETUP_NAT=0` to skip NAT rules.

---

## Usage

```bash
chmod +x install-goad-proxmox.sh
./install-goad-proxmox.sh
```

The script prompts for:
- Proxmox password for the created user
- Password for the provisioning container

### Safe re-runs / partial runs

The script is mostly idempotent. It will:
- Skip creating users/pool/CT if they already exist.
- Skip re-downloading VirtIO ISO if present.
- Re-apply NAT rules safely.

If a run fails mid-way, you can re-run the script. It will resume from existing components.

### Time expectations

Rough timing depends on hardware and ISO download speed:
- Packer template builds: 30-90+ minutes total
- Terraform + Ansible provisioning: 30-60+ minutes

Plan for **multiple hours** end-to-end on modest hardware.

### Example with custom values

```bash
PVE_POOL=GOADLAB \
LAB_BRIDGE=vmbr1 \
LAB_SUBNET=192.168.50.0/24 \
LAB_GATEWAY=192.168.50.1 \
PROV_CT_NET1_IP=192.168.50.2/24 \
IP_RANGE=192.168.50 \
./install-goad-proxmox.sh
```

---

## Environment variables

You can override all defaults using environment variables:

### Proxmox
- `PVE_NODE` (default: hostname)
- `PVE_API_URL` (default: `https://<host-ip>:8006/api2/json`)
- `PVE_USER` (default: `infra_as_code@pve`)
- `PVE_PASS` (prompted if empty)
- `PVE_POOL` (default: `GOAD`)
- `PVE_STORAGE` (auto-detected from `pvesm status`)

### Network
- `WAN_BRIDGE` (default: `vmbr0`)
- `LAB_BRIDGE` (default: `vmbr1`)
- `LAB_SUBNET` (default: `192.168.10.0/24`)
- `LAB_GATEWAY` (default: `192.168.10.1`)
- `LAB_VLAN` (default: `0`)
- `IP_RANGE` (default: derived from `LAB_GATEWAY`, e.g. `192.168.10`)

### Provisioning container
- `PROV_CT_ID` (default: `9001`)
- `PROV_CT_HOSTNAME` (default: `goad-prov`)
- `PROV_CT_STORAGE` (default: same as `PVE_STORAGE`)
- `PROV_CT_MEM` (default: `4096` MB)
- `PROV_CT_CORES` (default: `2`)
- `PROV_CT_DISK` (default: `20` GB)
- `PROV_CT_PASS` (prompted if empty)
- `PROV_CT_NET0_IP` (default: `dhcp`)
- `PROV_CT_NET1_IP` (default: `192.168.10.2/24`)

### Script toggles
- `SETUP_NETWORK` (default: `1`)
- `SETUP_NAT` (default: `1`)
- `DOWNLOAD_ISOS` (default: `0`)

### ISO URLs (optional)
- `WIN2019_ISO_URL`
- `WIN2016_ISO_URL`
- `VIRTIO_ISO_URL` (default: Fedora VirtIO ISO)

---

## Storage selection

The script separates **VM disk storage** from **ISO storage**:

- **VM disks/templates**: `PVE_STORAGE` (auto-detected via `pvesm status --content images`, `local-lvm` preferred).
- **Provisioning CT root disk**: `PROV_CT_STORAGE` (defaults to `PVE_STORAGE`).
- **ISO directory**: `/var/lib/vz/template/iso` (usually backed by `local` directory storage).

If your Proxmox setup does not have the default ISO path, adjust the script accordingly.

---

## Windows ISO handling

The script reads the expected ISO filenames directly from GOAD's Packer `.pkrvars.hcl` files and checks for them in `/var/lib/vz/template/iso`.

If the ISO files are missing:
- either place them manually,
- or set `DOWNLOAD_ISOS=1` and provide `WIN2019_ISO_URL` + `WIN2016_ISO_URL`.

---

## GOAD runtime configuration

The script writes `/root/.goad/goad.ini` inside the provisioning CT. Key values:

- `ip_range`: first three octets of the lab network (default `192.168.10`).
- `pm_network_bridge`: `LAB_BRIDGE` (default `vmbr1`).
- `pm_vlan`: `LAB_VLAN` (default `0`).
- `pm_network_model`: `e1000` (recommended for GOAD domain join stability).

If you change the lab subnet, ensure `ip_range` stays consistent with `LAB_SUBNET`.

---

## Outputs and artifacts

- Proxmox pool: `GOAD`
- Provisioning container: `goad-prov` (ID `9001` by default)
- Proxmox templates: Windows Server 2016 + 2019
- Full GOAD lab VMs created via Terraform
- NAT rules persisted via systemd service `goad-nat.service`

---

## Files created/modified on the host

Host files:
- `/etc/network/interfaces` (appends `vmbr1` if missing)
- `/etc/sysctl.d/99-goad.conf` (enables IPv4 forwarding)
- `/usr/local/sbin/goad-nat.sh` (NAT rules helper)
- `/etc/systemd/system/goad-nat.service` (NAT persistence)

ISO storage:
- `/var/lib/vz/template/iso/virtio-win.iso`
- `/var/lib/vz/template/iso/scripts_withcloudinit.iso`
- Windows ISO files (2016/2019)

---

## Files created inside the provisioning CT

- `/root/GOAD` (GOAD repo)
- `/root/GOAD/packer/proxmox/config.auto.pkrvars.hcl`
- `/root/GOAD/ad/GOAD/providers/proxmox/terraform/goad.auto.tfvars`
- `/root/.goad/goad.ini`

---

## Credentials and secrets

The script writes Proxmox credentials into:
- `/root/GOAD/packer/proxmox/config.auto.pkrvars.hcl`
- `/root/GOAD/ad/GOAD/providers/proxmox/terraform/goad.auto.tfvars`
- `/root/.goad/goad.ini`

**Rotate or remove** these files if you want to harden the host later.

---

## Publishing to GitLab (security notes)

- Do **not** store Proxmox passwords in the script. Use environment variables or interactive prompts.
- Do **not** commit ISO files or generated templates.
- The script must be executed **on the Proxmox host** as root; it is not intended for CI runners.
- Treat the provisioning CT as sensitive because it contains Proxmox credentials in plaintext.

---

## How to run only parts manually (advanced)

Inside the provisioning CT:

```bash
# Verify prerequisites
cd /root/GOAD
./goad.sh -t check -l GOAD -p proxmox

# Build Packer templates only
cd /root/GOAD/packer/proxmox
packer init .
packer build -var-file=<windows_server2019_*.pkrvars.hcl> .
packer build -var-file=<windows_server2016_*.pkrvars.hcl> .

# Run Terraform + Ansible only
cd /root/GOAD
./goad.sh -t install -l GOAD -p proxmox -a
```

---

## Troubleshooting

- **Windows ISO missing**: ensure ISO names match the expected names printed in the error, or set download URLs.
- **No Internet in VMs**: check `iptables -t nat -S` and ensure `vmbr1` is up.
- **Packer API errors**: verify `PVE_API_URL`, `PVE_USER`, `PVE_PASS`, and TLS settings.
- **Domain join failures**: the script forces `e1000` NIC model in Terraform (as recommended by GOAD docs).
- **Storage errors**: set `PVE_STORAGE` explicitly if auto-detection fails.
- **CT cannot reach Internet**: verify `PROV_CT_NET0_IP=dhcp` and that `vmbr0` provides DHCP.
- **Terraform fails early**: confirm templates exist and belong to the pool, then re-run `./goad.sh -t install -l GOAD -p proxmox -a`.
- **Bridge not created**: check `/etc/network/interfaces` and run `ifreload -a` or `ifup vmbr1`.

Additional checks:
- `journalctl -u goad-nat.service` (NAT persistence)
- `qm list` (VMs/templates)
- `pct list` (provisioning CT)
- `/root/GOAD/packer/proxmox` (Packer logs)

---

## Cleanup (manual)

If you want to remove everything created by the script:

```bash
# Remove GOAD VMs and templates
qm list
qm destroy <vmid> --purge

# Remove provisioning container
pct stop 9001
pct destroy 9001

# Remove pool and user (optional)
pvesh delete /pools/GOAD
pveum userdel infra_as_code@pve

# Remove NAT service (optional)
systemctl disable --now goad-nat.service
rm -f /etc/systemd/system/goad-nat.service /usr/local/sbin/goad-nat.sh
systemctl daemon-reload
```

---

## Assumptions and limitations

- Proxmox uses `/etc/network/interfaces` (default setup).
- `iptables` is available on the host (default on Proxmox).
- The GOAD repository layout and filenames match current upstream.
- Windows ISOs are provided by you; the script does not fetch them unless URLs are set.

---

## Notes

- This repository intentionally avoids bundling Microsoft media. You are responsible for licensing and ISO acquisition.
- The lab is large; expect the build to take significant time.

---

## License

This script is provided as-is. GOAD itself is maintained by Orange Cyberdefense.
