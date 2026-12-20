#!/usr/bin/env bash
# ==============================================================================
# install.sh
# One-line installer. Run on the Proxmox VE host as root:
#
#   bash -c "$(curl -fsSL https://raw.githubusercontent.com/mattymess/proxmox-dev-vm/main/install.sh)"
#
# Downloads a tagged release of this repo into a temporary directory and runs
# its create-vm.sh, which embeds that release's scripts into the new VM (the VM
# itself fetches nothing from this repo). Settings for create-vm.sh, such as
# CI_USER or VM_ID, pass through as environment variables:
#
#   CI_USER=matt bash -c "$(curl -fsSL .../install.sh)"
#
#   PDV_VERSION=v1.0.0   install that release instead of the latest one
#   PDV_REPO=owner/repo  install from a fork (default: mattymess/proxmox-dev-vm)
# ==============================================================================
set -euo pipefail

PDV_REPO="${PDV_REPO:-mattymess/proxmox-dev-vm}"
PDV_VERSION="${PDV_VERSION:-}"

die() { echo "Error: $*" >&2; exit 1; }
# Retry dropped connections and server errors, but not "404 not found".
fetch() { curl -fsSL --retry 5 --retry-delay 5 --retry-connrefused "$@"; }

[ "$(id -u)" -eq 0 ] || die "Run as root on the Proxmox host."
command -v qm >/dev/null 2>&1 || die "'qm' not found. Run this on a Proxmox VE host."
[[ "$PDV_REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "Invalid PDV_REPO '$PDV_REPO'."

if [ -z "$PDV_VERSION" ]; then
  # github.com/<repo>/releases/latest redirects to .../releases/tag/<latest tag>.
  LATEST_URL="$(fetch -o /dev/null -w '%{url_effective}' "https://github.com/${PDV_REPO}/releases/latest")" \
    || die "Could not reach GitHub to look up the latest release of $PDV_REPO."
  case "$LATEST_URL" in
    */releases/tag/*) PDV_VERSION="${LATEST_URL##*/}" ;;
    *) die "$PDV_REPO has no published release yet. Set PDV_VERSION=<tag>." ;;
  esac
fi
[[ "$PDV_VERSION" =~ ^[A-Za-z0-9._-]+$ ]] || die "Invalid PDV_VERSION '$PDV_VERSION'."

echo "==> Installing proxmox-dev-vm ${PDV_VERSION} (github.com/${PDV_REPO})"
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT
fetch "https://github.com/${PDV_REPO}/archive/refs/tags/${PDV_VERSION}.tar.gz" -o "$WORK_DIR/src.tar.gz" \
  || die "Could not download release ${PDV_VERSION} of $PDV_REPO."
mkdir "$WORK_DIR/src"
tar -xzf "$WORK_DIR/src.tar.gz" -C "$WORK_DIR/src" --strip-components=1
[ -x "$WORK_DIR/src/create-vm.sh" ] || die "Release ${PDV_VERSION} has no create-vm.sh."

"$WORK_DIR/src/create-vm.sh" "$@"
