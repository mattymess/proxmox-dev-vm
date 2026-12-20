#!/usr/bin/env bash
# ==============================================================================
# create-vm.sh
# Runs on the Proxmox VE host as root to provision a persistent Ubuntu 26.04 VM
# for remote AI-assisted web development (Orca, Herdr, Claude, Codex, Gemini).
#
# All provisioning scripts are embedded into the VM's cloud-init data from this
# local checkout. Nothing is fetched from this repository at boot or later, so
# what you see here is exactly what runs on the VM.
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# --- Configurable VM Defaults (override via environment variables) ------------
VM_ID="${VM_ID:-$(pvesh get /cluster/nextid)}"
VM_NAME="${VM_NAME:-ubuntu-dev-box}"
STORAGE="${STORAGE:-}"          # auto-detected when unset (prefers local-lvm, then local-zfs)
BRIDGE="${BRIDGE:-vmbr0}"
MEMORY="${MEMORY:-16384}"       # 16 GB RAM recommended for Node/Bun + Docker + AI CLIs
CORES="${CORES:-6}"
DISK_SIZE="${DISK_SIZE:-120G}"
CI_USER="${CI_USER:-dev}"        # login user on the VM (Proxmox --ciuser, the cloud-init user)
SSH_KEY_FILE="${SSH_KEY_FILE:-}"
# Networking: DHCP by default (then add a DHCP reservation on your router).
# For a static address set IP_CIDR, e.g. IP_CIDR=192.168.1.50/24. GATEWAY defaults
# to the Proxmox host's gateway; NAMESERVER defaults to the host's DNS servers.
# When IP_CIDR is unset and a terminal is attached, you are prompted.
IP_CIDR="${IP_CIDR-__prompt__}"
GATEWAY="${GATEWAY:-}"
NAMESERVER="${NAMESERVER:-}"
# Source networks allowed to reach SSH (22) and HTTPS (443). Tailscale is always
# allowed. Narrow this to your workstation VLAN + VPN subnet, e.g.
# ALLOWED_CIDRS="192.168.10.0/24,10.6.0.0/24". Change later with `dev-firewall`.
ALLOWED_CIDRS="${ALLOWED_CIDRS:-10.0.0.0/8,172.16.0.0/12,192.168.0.0/16}"

IMG_BASE_URL="https://cloud-images.ubuntu.com/resolute/current"
IMG_NAME="resolute-server-cloudimg-amd64.img"

die() { echo "Error: $*" >&2; exit 1; }
in_list() { local needle="$1" item; shift; for item in "$@"; do [ "$item" = "$needle" ] && return 0; done; return 1; }

# pick_host_keys <out-file>: offer the public keys that can already log in to
# this host as root (you probably SSH in from the computer you will use), and
# write the chosen ones to <out-file>. Returns 1 when there are none or you
# press Enter to paste a key instead. On Proxmox the file also holds the hosts'
# own keys (for cluster SSH); this host's are left out, other nodes' are listed.
pick_host_keys() {
  local out="$1" keys=() own=() seen=() line blob fp choice i
  local auth="${HOST_AUTHORIZED_KEYS:-/root/.ssh/authorized_keys}"
  [ -r "$auth" ] || return 1
  for line in /root/.ssh/id_*.pub; do
    [ -r "$line" ] && own+=("$(awk '{print $2}' "$line")")
  done
  while IFS= read -r line; do
    [[ "$line" =~ ^(ssh-|ecdsa-|sk-) ]] || continue   # skips comments and keys with options
    blob="$(awk '{print $2}' <<< "$line")"
    in_list "$blob" "${own[@]}" "${seen[@]}" && continue   # this host's own key, or a duplicate
    ssh-keygen -l -f <(printf '%s\n' "$line") >/dev/null 2>&1 || continue
    keys+=("$line"); seen+=("$blob")
  done < "$auth"
  [ ${#keys[@]} -gt 0 ] || return 1

  echo "SSH keys that can already log in to this Proxmox host as root:"
  for i in "${!keys[@]}"; do
    fp="$(ssh-keygen -l -f <(printf '%s\n' "${keys[$i]}"))"
    # "256 SHA256:... comment (ED25519)" -> "comment (ED25519) SHA256:..."
    printf '  %d) %s\n' "$((i + 1))" "$(awk '{c=""; for (j = 3; j < NF; j++) c = c $j " "; print c $NF "  " $2}' <<< "$fp")"
  done
  while true; do
    read -rp "Use which key(s) for the VM? (e.g. 1 or 1,2; Enter to paste a different key): " choice
    [ -n "$choice" ] || return 1
    : > "$out"
    for i in ${choice//,/ }; do
      if [[ "$i" =~ ^[0-9]+$ ]] && [ "$i" -ge 1 ] && [ "$i" -le ${#keys[@]} ]; then
        printf '%s\n' "${keys[$((i - 1))]}" >> "$out"
      else
        echo "  '$i' is not one of the numbers above."; continue 2
      fi
    done
    return 0
  done
}

# --- Pre-flight Checks --------------------------------------------------------
[ "$(id -u)" -eq 0 ] || die "Run as root on the Proxmox host."
command -v qm >/dev/null 2>&1 || die "'qm' not found. Run this on a Proxmox VE host."
[[ "$CI_USER" =~ ^[a-z_][a-z0-9_-]*$ ]] || die "Invalid CI_USER '$CI_USER'."
[[ "$ALLOWED_CIDRS" =~ ^[0-9a-fA-F.:/,]+$ ]] || die "Invalid ALLOWED_CIDRS '$ALLOWED_CIDRS'."

if qm status "$VM_ID" >/dev/null 2>&1; then
  die "VM ID $VM_ID already exists. Override with: VM_ID=<id> $0"
fi

# Storage for the VM disk: must be active and accept the 'images' content type.
mapfile -t DISK_STORAGES < <(pvesm status --content images | awk 'NR > 1 && $3 == "active" { print $1 }')
[ ${#DISK_STORAGES[@]} -gt 0 ] || die "No active Proxmox storage accepts VM disks ('images' content)."
if [ -z "$STORAGE" ]; then
  for candidate in local-lvm local-zfs "${DISK_STORAGES[0]}"; do
    if in_list "$candidate" "${DISK_STORAGES[@]}"; then STORAGE="$candidate"; break; fi
  done
elif ! in_list "$STORAGE" "${DISK_STORAGES[@]}"; then
  die "Storage '$STORAGE' cannot hold VM disks. Available: ${DISK_STORAGES[*]}"
fi
echo "==> VM disk storage: $STORAGE (available: ${DISK_STORAGES[*]}; override with STORAGE=<name>)"

ip link show "$BRIDGE" >/dev/null 2>&1 \
  || die "Network bridge '$BRIDGE' not found. Available: $(ip -o link show type bridge | awk -F': ' '{print $2}' | tr '\n' ' ')"

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

# --- SSH Public Key -----------------------------------------------------------
KEY_PATH="$WORK_DIR/authorized_keys"
if [ -n "$SSH_KEY_FILE" ]; then
  [ -f "$SSH_KEY_FILE" ] || die "SSH_KEY_FILE '$SSH_KEY_FILE' does not exist."
  cp "$SSH_KEY_FILE" "$KEY_PATH"
elif [ -t 0 ] && pick_host_keys "$KEY_PATH"; then
  : # chosen from the keys that can already log in to this host
else
  [ -t 0 ] || die "No terminal to prompt for a key. Set SSH_KEY_FILE=/path/to/key.pub."
  echo "Paste the SSH public key you will use to log into the VM."
  echo "On your own computer, run 'ls ~/.ssh/*.pub' to find it (usually"
  echo "id_ed25519.pub or id_rsa.pub), then copy it:"
  echo "  macOS:  pbcopy < ~/.ssh/id_ed25519.pub   (then paste here)"
  echo "  Linux:  cat ~/.ssh/id_ed25519.pub"
  echo "No key yet? Create one with: ssh-keygen -t ed25519"
  read -rp "Public key: " PASTED_KEY
  printf '%s\n' "$PASTED_KEY" > "$KEY_PATH"
fi

if grep -q "PRIVATE KEY" "$KEY_PATH"; then
  die "That is a PRIVATE key. Use the .pub file instead, and treat that private key as exposed."
fi
if ! grep -Eq '^(ssh-|ecdsa-|sk-)' "$KEY_PATH" || ! ssh-keygen -l -f "$KEY_PATH" >/dev/null 2>&1; then
  die "Not a valid SSH public key."
fi
echo "==> Using SSH key(s):"
ssh-keygen -l -f "$KEY_PATH" | sed 's/^/    /'

# --- Network: DHCP or static IP -----------------------------------------------
if [ "$IP_CIDR" = "__prompt__" ]; then
  IP_CIDR=""
  if [ -t 0 ]; then
    echo ""
    echo "Static IP for the VM, in CIDR form (e.g. 192.168.1.50/24). Pick an address"
    echo "outside your router's DHCP range. Press Enter to use DHCP instead."
    read -rp "Static IP [DHCP]: " IP_CIDR
  fi
fi
case "${IP_CIDR,,}" in ""|dhcp) IP_CIDR="" ;; esac

IPCONFIG="ip=dhcp"
NET_ARGS=()
if [ -n "$IP_CIDR" ]; then
  [[ "$IP_CIDR" == */* ]] || die "Static IP must include the prefix length, e.g. ${IP_CIDR}/24."
  if [ -z "$GATEWAY" ]; then
    HOST_GW="$(ip -4 route show default | awk '{ print $3; exit }')"
    if [ -t 0 ]; then
      read -rp "Gateway [${HOST_GW:-none}]: " GATEWAY
    fi
    GATEWAY="${GATEWAY:-$HOST_GW}"
  fi
  [ -n "$GATEWAY" ] || die "No gateway given and the host has no default route. Set GATEWAY=<ip>."
  python3 - "$IP_CIDR" "$GATEWAY" "$NAMESERVER" << 'PY' || exit 1
import ipaddress, sys
cidr, gw, dns = sys.argv[1:]
try:
    iface = ipaddress.IPv4Interface(cidr)
    gw = ipaddress.IPv4Address(gw)
    for d in dns.split():
        ipaddress.ip_address(d)
except ValueError as e:
    sys.exit(f"Error: {e}")
net = iface.network
if iface.ip in (net.network_address, net.broadcast_address):
    sys.exit(f"Error: {iface.ip} is the network or broadcast address of {net}.")
if gw not in net:
    sys.exit(f"Error: gateway {gw} is not inside {net}.")
if iface.ip == gw:
    sys.exit("Error: the VM's IP cannot be the gateway's IP.")
PY
  if ping -c 1 -W 1 "${IP_CIDR%/*}" >/dev/null 2>&1; then
    die "${IP_CIDR%/*} already answers on the network. Choose a free address."
  fi
  IPCONFIG="ip=${IP_CIDR},gw=${GATEWAY}"
  if [ -n "$NAMESERVER" ]; then NET_ARGS+=(--nameserver "$NAMESERVER"); fi
  echo "==> Network: static ${IP_CIDR} via ${GATEWAY}, DNS ${NAMESERVER:-from Proxmox host}"
else
  echo "==> Network: DHCP"
fi

# --- Ensure 'local' storage can hold cloud-init snippets ----------------------
# Append 'snippets' to the existing content list. `pvesm set --content` replaces
# the whole list, so we must keep whatever types are already enabled.
LOCAL_CONTENT="$(pvesh get /storage/local --output-format json \
  | python3 -c 'import json,sys; print(json.load(sys.stdin).get("content", ""))')"
case ",$LOCAL_CONTENT," in
  *,snippets,*) ;;
  *)
    echo "==> Enabling 'snippets' content on 'local' storage (keeping: $LOCAL_CONTENT)..."
    pvesm set local --content "${LOCAL_CONTENT:+$LOCAL_CONTENT,}snippets"
    ;;
esac

# --- Download & Verify Ubuntu 26.04 Cloud Image ------------------------------
# The image is cached between runs and re-downloaded only when Ubuntu publishes
# a new build (i.e. when the cached copy no longer matches SHA256SUMS).
IMG_CACHE_DIR="/var/cache/proxmox-dev-vm"
IMG_FILE="$IMG_CACHE_DIR/$IMG_NAME"
mkdir -p "$IMG_CACHE_DIR"
# Retry transient failures (Ubuntu's mirrors occasionally refuse connections).
CURL_RETRY=(--retry 5 --retry-delay 5 --retry-all-errors)
curl -fsSL "${CURL_RETRY[@]}" -o "$WORK_DIR/SHA256SUMS" "$IMG_BASE_URL/SHA256SUMS"
EXPECTED_SHA="$(awk -v f="$IMG_NAME" '$2 == f || $2 == "*" f { print $1 }' "$WORK_DIR/SHA256SUMS")"
[ -n "$EXPECTED_SHA" ] || die "No checksum for $IMG_NAME in SHA256SUMS."

if [ -f "$IMG_FILE" ] && echo "$EXPECTED_SHA  $IMG_FILE" | sha256sum -c --quiet - >/dev/null 2>&1; then
  echo "==> Using cached Ubuntu 26.04 cloud image (checksum verified): $IMG_FILE"
else
  echo "==> Downloading Ubuntu 26.04 LTS cloud image..."
  curl -fSL "${CURL_RETRY[@]}" --progress-bar -o "$IMG_FILE.part" "$IMG_BASE_URL/$IMG_NAME"
  echo "$EXPECTED_SHA  $IMG_FILE.part" | sha256sum -c --quiet - \
    || { rm -f "$IMG_FILE.part"; die "Image checksum mismatch."; }
  mv "$IMG_FILE.part" "$IMG_FILE"
  echo "==> Image checksum verified; cached at $IMG_FILE."
fi

# --- Render cloud-init vendor data with embedded scripts ----------------------
SNIPPET="/var/lib/vz/snippets/dev-box-${VM_ID}.yaml"
FILES_YAML="$WORK_DIR/files.yaml"
: > "$FILES_YAML"
while IFS= read -r rel; do
  {
    echo "  - path: /opt/proxmox-dev-vm/$rel"
    echo "    permissions: '0755'"
    echo "    encoding: b64"
    echo "    content: $(base64 -w0 "$SCRIPT_DIR/$rel")"
  } >> "$FILES_YAML"
done < <(cd "$SCRIPT_DIR" && { echo provision.sh; find bin share -type f; } | sort)

mkdir -p "$(dirname "$SNIPPET")"
awk -v files="$FILES_YAML" '
  /^[[:space:]]*# @@EMBEDDED_FILES@@/ { while ((getline line < files) > 0) print line; next }
  { print }
' "$SCRIPT_DIR/cloud-init.yaml" \
  | sed -e "s|__CI_USER__|${CI_USER}|g" -e "s|__ALLOWED_CIDRS__|${ALLOWED_CIDRS}|g" \
  > "$SNIPPET"

# --- Build Proxmox VM & Attach Cloud-Init -------------------------------------
# Proxmox (8.x+) makes cloud-init run a full apt upgrade on first boot by
# default. provision.sh upgrades anyway, so skip the duplicate: it delays the
# guest agent (and therefore the reported IP) by ~30s.
EXTRA_ARGS=()
QM_CREATE_HELP="$(qm help create --verbose 2>/dev/null || true)"
if [[ "$QM_CREATE_HELP" == *ciupgrade* ]]; then EXTRA_ARGS+=(--ciupgrade 0); fi

echo "==> Creating Proxmox VM $VM_ID ($VM_NAME)..."
qm create "$VM_ID" \
  --name "$VM_NAME" \
  --ostype l26 \
  --memory "$MEMORY" \
  --cores "$CORES" \
  --cpu host \
  --net0 virtio,bridge="$BRIDGE" \
  --scsihw virtio-scsi-pci \
  --scsi0 "$STORAGE:0,import-from=$IMG_FILE,discard=on,ssd=1" \
  --ide2 "$STORAGE:cloudinit" \
  --boot order=scsi0 \
  --serial0 socket --vga serial0 \
  --agent enabled=1 \
  --onboot 1 \
  --ciuser "$CI_USER" \
  --ipconfig0 "$IPCONFIG" \
  "${NET_ARGS[@]}" \
  "${EXTRA_ARGS[@]}" \
  --sshkeys "$KEY_PATH" \
  --cicustom "vendor=local:snippets/$(basename "$SNIPPET")"

qm disk resize "$VM_ID" scsi0 "$DISK_SIZE"

echo "==> Starting VM $VM_ID..."
qm start "$VM_ID"

# Wait for the guest agent (installed early by cloud-init) to report an IPv4.
vm_ipv4() {
  qm guest cmd "$VM_ID" network-get-interfaces 2>/dev/null | python3 -c '
import json, sys
for iface in json.load(sys.stdin):
    if iface.get("name", "").startswith(("lo", "docker", "br-", "veth", "tailscale")):
        continue
    for addr in iface.get("ip-addresses", []):
        if addr.get("ip-address-type") == "ipv4":
            print(addr["ip-address"]); sys.exit()
' 2>/dev/null || true
}
VM_IP=""
if [ -n "$IP_CIDR" ]; then
  VM_IP="${IP_CIDR%/*}"   # static: already known, no need to wait
else
  # Usually ~20-60s. Ctrl+C skips the wait without affecting the VM.
  WAIT_LIMIT=180
  SKIP_WAIT=0
  trap 'SKIP_WAIT=1' INT
  SECONDS=0
  while [ "$SKIP_WAIT" = 0 ] && [ "$SECONDS" -lt "$WAIT_LIMIT" ]; do
    printf '\r==> Waiting for the VM to report its IP... %3ds (Ctrl+C to skip; the VM keeps booting)' "$SECONDS"
    VM_IP="$(vm_ipv4)"
    [ -n "$VM_IP" ] && break
    sleep 3 || true   # Ctrl+C interrupts sleep; don't let set -e end the script
  done
  trap - INT
  echo ""
fi

echo ""
echo "=================================================================="
echo " VM '$VM_NAME' (ID: $VM_ID) is booting!"
echo " Cloud-init is installing Node, Bun, Caddy, Tailscale & AI CLIs."
if [ -n "$VM_IP" ]; then
  if [ -n "$IP_CIDR" ]; then
    echo " IP address: $VM_IP (static)"
  else
    echo " IP address: $VM_IP  (set a DHCP reservation for it on your router)"
  fi
  echo "   ssh $CI_USER@$VM_IP"
else
  echo " Could not read the IP yet. Find it later in the Proxmox Summary tab,"
  echo " your router's device list (hostname '$VM_NAME'), or with:"
  echo "   qm guest cmd $VM_ID network-get-interfaces"
  echo "   ssh $CI_USER@<vm-ip>"
fi
echo "   cloud-init status --wait   # wait for provisioning to finish"
echo "   dev-init                   # interactive setup"
echo "=================================================================="
