#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'

# ===== User config (override via env) =====
PVE_NODE="${PVE_NODE:-$(hostname)}"
PVE_API_URL="${PVE_API_URL:-https://$(hostname -I | awk '{print $1}'):8006/api2/json}"
PVE_USER="${PVE_USER:-infra_as_code@pve}"
PVE_PASS="${PVE_PASS:-}"
PVE_POOL="${PVE_POOL:-GOAD}"
PVE_STORAGE="${PVE_STORAGE:-}"
WAN_BRIDGE="${WAN_BRIDGE:-vmbr0}"
LAB_BRIDGE="${LAB_BRIDGE:-vmbr1}"
LAB_SUBNET="${LAB_SUBNET:-192.168.10.0/24}"
LAB_GATEWAY="${LAB_GATEWAY:-192.168.10.1}"
LAB_VLAN="${LAB_VLAN:-0}"
IP_RANGE="${IP_RANGE:-$(echo "${LAB_GATEWAY}" | awk -F. '{print $1"."$2"."$3}')}"

PROV_CT_ID="${PROV_CT_ID:-9001}"
PROV_CT_HOSTNAME="${PROV_CT_HOSTNAME:-goad-prov}"
PROV_CT_STORAGE="${PROV_CT_STORAGE:-}"
PROV_CT_MEM="${PROV_CT_MEM:-4096}"
PROV_CT_CORES="${PROV_CT_CORES:-2}"
PROV_CT_DISK="${PROV_CT_DISK:-20}"
PROV_CT_PASS="${PROV_CT_PASS:-}"
PROV_CT_NET0_IP="${PROV_CT_NET0_IP:-dhcp}"
PROV_CT_NET1_IP="${PROV_CT_NET1_IP:-192.168.10.2/24}"

SETUP_NETWORK="${SETUP_NETWORK:-1}"
SETUP_NAT="${SETUP_NAT:-1}"
DOWNLOAD_ISOS="${DOWNLOAD_ISOS:-0}"
WIN2019_ISO_URL="${WIN2019_ISO_URL:-}"
WIN2016_ISO_URL="${WIN2016_ISO_URL:-}"
VIRTIO_ISO_URL="${VIRTIO_ISO_URL:-https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/stable-virtio/virtio-win.iso}"

# ===== Helpers =====
log() { printf '\n[%s] %s\n' "$(date -Is)" "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
need_cmd() { command -v "$1" >/dev/null 2>&1 || die "missing command: $1"; }

require_root() {
  if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
    die "run as root"
  fi
}

detect_wan_if() {
  local dev
  dev="$(ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')"
  if [[ -n "${dev:-}" ]]; then
    printf '%s\n' "$dev"
  else
    printf '%s\n' "$WAN_BRIDGE"
  fi
}

pct_exec() {
  local id="$1"
  shift
  pct exec "$id" -- bash -lc "$*"
}

# ===== Sanity checks =====
require_root
need_cmd pveversion
need_cmd pveum
need_cmd pvesh
need_cmd pct
need_cmd pveam
need_cmd pvesm
need_cmd ip
need_cmd awk

log "Installing host dependencies (jq, curl, wget)"
apt-get update -y
apt-get install -y jq curl wget

detect_default_storage() {
  local name
  name="$(pvesm status --content images 2>/dev/null | awk 'NR>1 && $1=="local-lvm" {print $1; exit}')"
  if [[ -z "${name}" ]]; then
    name="$(pvesm status --content images 2>/dev/null | awk 'NR>1 {print $1; exit}')"
  fi
  printf '%s\n' "${name}"
}

if [[ -z "${PVE_STORAGE}" ]]; then
  PVE_STORAGE="$(detect_default_storage)"
  [[ -n "${PVE_STORAGE}" ]] || die "could not detect default storage for VM disks; set PVE_STORAGE"
fi

if [[ -z "${PROV_CT_STORAGE}" ]]; then
  PROV_CT_STORAGE="${PVE_STORAGE}"
fi

log "Using storage for VM disks: ${PVE_STORAGE}"

if [[ -z "${PVE_PASS}" ]]; then
  read -r -s -p "Proxmox password for ${PVE_USER}: " PVE_PASS
  printf '\n'
fi

if [[ -z "${PROV_CT_PASS}" ]]; then
  read -r -s -p "Password for provisioning CT (${PROV_CT_HOSTNAME}): " PROV_CT_PASS
  printf '\n'
fi

log "Step 1/7: Network setup"
if [[ "${SETUP_NETWORK}" == "1" ]]; then
  if ! grep -qE "^\s*auto\s+${LAB_BRIDGE}\b" /etc/network/interfaces; then
    log "Adding ${LAB_BRIDGE} to /etc/network/interfaces"
    cat >> /etc/network/interfaces <<EOF

auto ${LAB_BRIDGE}
iface ${LAB_BRIDGE} inet static
  address ${LAB_GATEWAY}/24
  bridge-ports none
  bridge-stp off
  bridge-fd 0
EOF
  fi

  if command -v ifreload >/dev/null 2>&1; then
    ifreload -a
  else
    ifup "${LAB_BRIDGE}" || true
  fi
else
  log "Skipping bridge creation (SETUP_NETWORK=0)"
fi

if [[ "${SETUP_NAT}" == "1" ]]; then
  WAN_IF="$(detect_wan_if)"
  log "Enabling NAT for ${LAB_SUBNET} via ${WAN_IF}"
  sysctl -w net.ipv4.ip_forward=1 >/dev/null
  mkdir -p /etc/sysctl.d
  printf 'net.ipv4.ip_forward=1\n' >/etc/sysctl.d/99-goad.conf

  iptables -t nat -C POSTROUTING -s "${LAB_SUBNET}" -o "${WAN_IF}" -j MASQUERADE 2>/dev/null || \
    iptables -t nat -A POSTROUTING -s "${LAB_SUBNET}" -o "${WAN_IF}" -j MASQUERADE
  iptables -C FORWARD -i "${WAN_IF}" -o "${LAB_BRIDGE}" -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || \
    iptables -A FORWARD -i "${WAN_IF}" -o "${LAB_BRIDGE}" -m state --state RELATED,ESTABLISHED -j ACCEPT
  iptables -C FORWARD -i "${LAB_BRIDGE}" -o "${WAN_IF}" -j ACCEPT 2>/dev/null || \
    iptables -A FORWARD -i "${LAB_BRIDGE}" -o "${WAN_IF}" -j ACCEPT

  cat >/usr/local/sbin/goad-nat.sh <<EOF
#!/usr/bin/env bash
set -euo pipefail
iptables -t nat -C POSTROUTING -s "${LAB_SUBNET}" -o "${WAN_IF}" -j MASQUERADE 2>/dev/null || \
  iptables -t nat -A POSTROUTING -s "${LAB_SUBNET}" -o "${WAN_IF}" -j MASQUERADE
iptables -C FORWARD -i "${WAN_IF}" -o "${LAB_BRIDGE}" -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || \
  iptables -A FORWARD -i "${WAN_IF}" -o "${LAB_BRIDGE}" -m state --state RELATED,ESTABLISHED -j ACCEPT
iptables -C FORWARD -i "${LAB_BRIDGE}" -o "${WAN_IF}" -j ACCEPT 2>/dev/null || \
  iptables -A FORWARD -i "${LAB_BRIDGE}" -o "${WAN_IF}" -j ACCEPT
EOF
  chmod +x /usr/local/sbin/goad-nat.sh

  cat >/etc/systemd/system/goad-nat.service <<EOF
[Unit]
Description=GOAD NAT rules
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/goad-nat.sh

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable --now goad-nat.service
else
  log "Skipping NAT setup (SETUP_NAT=0)"
fi

log "Step 2/7: Proxmox user and pool"
if ! pveum user list | awk '{print $1}' | grep -qx "${PVE_USER}"; then
  log "Creating Proxmox user ${PVE_USER}"
  pveum useradd "${PVE_USER}"
  printf '%s\n%s\n' "${PVE_PASS}" "${PVE_PASS}" | pveum passwd "${PVE_USER}"
fi

if ! pvesh get /pools --output-format json | jq -e ".[] | select(.poolid==\"${PVE_POOL}\")" >/dev/null; then
  log "Creating pool ${PVE_POOL}"
  pvesh create /pools -poolid "${PVE_POOL}"
fi

if ! pveum role list | awk '{print $1}' | grep -qx "Packer"; then
  log "Creating Packer role"
  pveum roleadd Packer -privs "VM.Config.Disk VM.Config.CPU VM.Config.Memory Datastore.AllocateTemplate Datastore.Audit Datastore.AllocateSpace Sys.Modify VM.Config.Options VM.Allocate VM.Audit VM.Console VM.Config.CDROM VM.Config.Cloudinit VM.Config.Network VM.PowerMgmt VM.Config.HWType VM.Monitor SDN.Use"
fi

log "Granting Packer role to ${PVE_USER}"
pveum acl modify / -user "${PVE_USER}" -role Packer
log "Granting Administrator role to ${PVE_USER} (Terraform needs broad perms)"
pveum acl modify / -user "${PVE_USER}" -role Administrator

log "Step 3/7: ISO prerequisites"
ISO_DIR="/var/lib/vz/template/iso"
mkdir -p "${ISO_DIR}"
if [[ ! -f "${ISO_DIR}/virtio-win.iso" ]]; then
  log "Downloading virtio-win.iso"
  wget -O "${ISO_DIR}/virtio-win.iso" "${VIRTIO_ISO_URL}"
fi

log "Step 4/7: Provisioning CT"
if ! pct status "${PROV_CT_ID}" >/dev/null 2>&1; then
  log "Downloading Ubuntu 22.04 template"
  pveam update
  TEMPLATE="$(pveam available --section system | awk '/ubuntu-22.04/ {print $2}' | tail -1)"
  [[ -n "${TEMPLATE}" ]] || die "could not find ubuntu-22.04 template via pveam"
  pveam download local "${TEMPLATE}"

  log "Creating CT ${PROV_CT_ID} (${PROV_CT_HOSTNAME})"
  pct create "${PROV_CT_ID}" "local:vztmpl/${TEMPLATE}" \
    --hostname "${PROV_CT_HOSTNAME}" \
    --cores "${PROV_CT_CORES}" \
    --memory "${PROV_CT_MEM}" \
    --rootfs "${PROV_CT_STORAGE}:${PROV_CT_DISK}" \
    --net0 "name=eth0,bridge=${WAN_BRIDGE},ip=${PROV_CT_NET0_IP}" \
    --net1 "name=eth1,bridge=${LAB_BRIDGE},ip=${PROV_CT_NET1_IP}" \
    --password "${PROV_CT_PASS}" \
    --unprivileged 1 \
    --features nesting=1,keyctl=1
fi

pct start "${PROV_CT_ID}" || true

log "Step 5/7: Install GOAD tooling inside CT"
pct_exec "${PROV_CT_ID}" "apt-get update -y"
pct_exec "${PROV_CT_ID}" "apt-get install -y git python3-venv curl wget unzip rsync sshpass openssh-client jq"

pct_exec "${PROV_CT_ID}" "test -d /root/GOAD || git clone https://github.com/Orange-Cyberdefense/GOAD.git /root/GOAD"
pct_exec "${PROV_CT_ID}" "cd /root/GOAD && ./goad.sh -t check -l GOAD -p proxmox || true"
pct_exec "${PROV_CT_ID}" "cd /root/GOAD && bash -f ./scripts/setup_proxmox.sh"

log "Step 6/7: Packer templates"
pct_exec "${PROV_CT_ID}" "cat > /root/GOAD/packer/proxmox/config.auto.pkrvars.hcl <<EOF
proxmox_url             = \"${PVE_API_URL}\"
proxmox_username        = \"${PVE_USER}\"
proxmox_password        = \"${PVE_PASS}\"
proxmox_skip_tls_verify = \"true\"
proxmox_node            = \"${PVE_NODE}\"
proxmox_pool            = \"${PVE_POOL}\"
proxmox_storage         = \"${PVE_STORAGE}\"
EOF"

pct_exec "${PROV_CT_ID}" "cd /root/GOAD/packer/proxmox && ./build_proxmox_iso.sh"

# Pull scripts_withcloudinit.iso to Proxmox ISO storage
if pct exec "${PROV_CT_ID}" -- test -f /root/GOAD/packer/proxmox/iso/scripts_withcloudinit.iso; then
  pct pull "${PROV_CT_ID}" /root/GOAD/packer/proxmox/iso/scripts_withcloudinit.iso "${ISO_DIR}/scripts_withcloudinit.iso"
fi

PKV2019="$(pct exec "${PROV_CT_ID}" -- bash -lc "ls /root/GOAD/packer/proxmox/windows_server2019*_proxmox_cloudinit*.pkvars.hcl | head -1")"
PKV2016="$(pct exec "${PROV_CT_ID}" -- bash -lc "ls /root/GOAD/packer/proxmox/windows_server2016*_proxmox_cloudinit*.pkvars.hcl | head -1")"
[[ -n "${PKV2019}" ]] || die "cannot find 2019 pkvars file"
[[ -n "${PKV2016}" ]] || die "cannot find 2016 pkvars file"

ISO2019_REF="$(pct exec "${PROV_CT_ID}" -- bash -lc "awk -F'\"' '/^iso_file/ {print \$2; exit}' ${PKV2019}")"
ISO2016_REF="$(pct exec "${PROV_CT_ID}" -- bash -lc "awk -F'\"' '/^iso_file/ {print \$2; exit}' ${PKV2016}")"
ISO2019_NAME="${ISO2019_REF##*/}"
ISO2016_NAME="${ISO2016_REF##*/}"

if [[ ! -f "${ISO_DIR}/${ISO2019_NAME}" ]] || [[ ! -f "${ISO_DIR}/${ISO2016_NAME}" ]]; then
  if [[ "${DOWNLOAD_ISOS}" == "1" && -n "${WIN2019_ISO_URL}" && -n "${WIN2016_ISO_URL}" ]]; then
    log "Downloading Windows ISOs"
    wget -O "${ISO_DIR}/${ISO2019_NAME}" "${WIN2019_ISO_URL}"
    wget -O "${ISO_DIR}/${ISO2016_NAME}" "${WIN2016_ISO_URL}"
  else
    die "Windows ISOs missing in ${ISO_DIR}. Expected: ${ISO2019_NAME}, ${ISO2016_NAME}"
  fi
fi

pct_exec "${PROV_CT_ID}" "cd /root/GOAD/packer/proxmox && packer init ."
pct_exec "${PROV_CT_ID}" "cd /root/GOAD/packer/proxmox && packer validate -var-file=${PKV2019} ."
pct_exec "${PROV_CT_ID}" "cd /root/GOAD/packer/proxmox && packer build -var-file=${PKV2019} ."
pct_exec "${PROV_CT_ID}" "cd /root/GOAD/packer/proxmox && packer validate -var-file=${PKV2016} ."
pct_exec "${PROV_CT_ID}" "cd /root/GOAD/packer/proxmox && packer build -var-file=${PKV2016} ."

VM2019_NAME="$(pct exec "${PROV_CT_ID}" -- bash -lc "awk -F'\"' '/^vm_name/ {print \$2; exit}' ${PKV2019}")"
VM2016_NAME="$(pct exec "${PROV_CT_ID}" -- bash -lc "awk -F'\"' '/^vm_name/ {print \$2; exit}' ${PKV2016}")"

VM2019_ID="$(pvesh get /nodes/${PVE_NODE}/qemu --output-format json | jq -r ".[] | select(.template==1 and .name==\"${VM2019_NAME}\") | .vmid" | head -1)"
VM2016_ID="$(pvesh get /nodes/${PVE_NODE}/qemu --output-format json | jq -r ".[] | select(.template==1 and .name==\"${VM2016_NAME}\") | .vmid" | head -1)"
[[ -n "${VM2019_ID}" ]] || die "could not find template id for ${VM2019_NAME}"
[[ -n "${VM2016_ID}" ]] || die "could not find template id for ${VM2016_NAME}"

log "Step 7/7: Terraform + GOAD install"
pct_exec "${PROV_CT_ID}" "cd /root/GOAD/ad/GOAD/providers/proxmox/terraform && cp -f variables.tf.template variables.tf"
pct_exec "${PROV_CT_ID}" "cat > /root/GOAD/ad/GOAD/providers/proxmox/terraform/goad.auto.tfvars <<EOF
pm_api_url = \"${PVE_API_URL}\"
pm_user = \"${PVE_USER}\"
pm_password = \"${PVE_PASS}\"
pm_node = \"${PVE_NODE}\"
pm_pool = \"${PVE_POOL}\"
pm_full_clone = false
vm_template_id = {
  WinServer2019_x64 = ${VM2019_ID}
  WinServer2016_x64 = ${VM2016_ID}
  Windows10_22h2_x64 = 0
}
storage = \"${PVE_STORAGE}\"
network_bridge = \"${LAB_BRIDGE}\"
network_model = \"e1000\"
network_vlan = ${LAB_VLAN}
EOF"

pct_exec "${PROV_CT_ID}" "mkdir -p /root/.goad"
pct_exec "${PROV_CT_ID}" "cat > /root/.goad/goad.ini <<EOF
[default]
lab = GOAD
provider = proxmox
provisioner = local
ip_range = ${IP_RANGE}

[proxmox]
pm_api_url = ${PVE_API_URL}
pm_user = ${PVE_USER}
pm_node = ${PVE_NODE}
pm_pool = ${PVE_POOL}
pm_full_clone = false
pm_storage = ${PVE_STORAGE}
pm_vlan = ${LAB_VLAN}
pm_network_bridge = ${LAB_BRIDGE}
pm_network_model = e1000

[proxmox_templates_id]
winserver2019_x64 = ${VM2019_ID}
winserver2016_x64 = ${VM2016_ID}
winserver2019_x64_utd = 0
windows10_22h2_x64 = 0
EOF"

pct_exec "${PROV_CT_ID}" "cd /root/GOAD && ./goad.sh -t check -l GOAD -p proxmox"
pct_exec "${PROV_CT_ID}" "cd /root/GOAD && ./goad.sh -t install -l GOAD -p proxmox"

log "Done. GOAD install triggered."
log "If install fails mid-way, rerun ansible only: ./goad.sh -t install -l GOAD -p proxmox -a"
