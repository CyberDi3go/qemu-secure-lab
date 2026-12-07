#!/usr/bin/env bash
#
# qemu-secure-lab - hardened QEMU/KVM lab for Arch Linux
# English / Español: the language is chosen when the script starts.
#
# Sets up a virtualisation environment for security practice: QEMU without
# root, a dedicated AppArmor profile, three networks with different levels of
# isolation and internet access granted per machine. Every change can be
# undone, and VMs, disks and ISOs are never deleted.
#
#   ./qemu-secure-lab.sh            install, or carry on where it stopped
#   ./qemu-secure-lab.sh --help     every command
#
# Run it as your normal user; it asks for sudo when it needs it.
#
# If the machine already has QEMU/libvirt set up (by hand, by an earlier
# version of this script or by anything else), the script lists what it found
# and offers to remove it completely while keeping the VMs, or to take it over,
# fix it and harden it.
#
# Full description and known limitations: README.md
#
# Environment variables:
#   VMS_ROOT   folder for disks and ISOs (default: ~/VMs)
#   NO_COLOR   plain output, no colours

set -euo pipefail
# With pipefail, "cmd | grep -q" fails at random: grep quits on the first
# match and cmd dies of SIGPIPE (exit 141) while still writing. Every test on
# a pipe reads the whole input instead:  cmd | grep ... >/dev/null

# --- constants ----------------------------------------------------------------
# 2.1.0: VMs may leave through a Tailscale exit node (public internet only),
#        and disks live in the 'default' pool, so virt-manager creates new
#        VMs in the disk folder; disks left in libvirt's folder move there.
SCRIPT_VERSION="2.1.0"
# Format of the state file: 5 was written by 1.0.x, 6 by 2.x.
STATE_FORMAT="6"
# Bumped whenever the AppArmor profile template changes, so that existing
# installs pick up the new template on their next run.
PROFILE_REV="3"
SELF="$0"

STATE_DIR="/var/lib/qemu-lab"
STATE_FILE="$STATE_DIR/state.env"
BACKUP_DIR="$STATE_DIR/backups"
ALLOW_FILE="$STATE_DIR/inet-allow"
VM_BACKUP_ROOT="/var/backups/qemu-secure-lab"

VMS_ROOT_ENV="${VMS_ROOT:-}"
VMS_ROOT="${VMS_ROOT:-$HOME/VMs}"
ISO_DIR="$VMS_ROOT/ISOs"
DISK_DIR="$VMS_ROOT/QEMU"

# Resource names. The language of the first install fixes them and they are
# kept from then on, whatever language later runs use.
NET_NAT="lab-nat"
NET_FREE=""
NET_ISO=""
POOL_ISOS="lab-ISOs"
POOL_DISKS=""
# virt-manager puts every new disk in the pool called 'default', so that is
# the disk folder. POOL_DISKS (lab-discos / lab-disks) is only the name of
# the pool it replaces, kept to find and retire it.
POOL_DEFAULT="default"
# Where libvirt keeps disks when nobody says otherwise
LIBVIRT_IMAGES="/var/lib/libvirt/images"
# Bridges for networks created from scratch; existing networks keep theirs
BR_NAT="virbr-lab"
BR_ISO="virbr-iso"
BR_FREE="virbr-open"
NAT_SUBNET=""
BRIDGE_IP=""
FREE_SUBNET=""
FREE_IP=""
CANDIDATE_SUBNETS=(192.168.150 192.168.171 192.168.213 10.150.42 172.28.150)
# Resolvers for the lab networks (Quad9). Never the host's own: with Tailscale
# that is MagicDNS, and a VM could look up the names of your tailnet.
DNS_FORWARDERS=(9.9.9.9 149.112.112.112)

PKGS_BASE=(qemu-desktop libvirt virt-manager dnsmasq iptables-nft nftables
           edk2-ovmf swtpm ufw acl apparmor)
# Never removed: without them the machine would lose its firewall or ACLs
PKGS_PROTECTED=(acl iptables-nft nftables ufw apparmor dnsmasq)
# What a full removal takes away, whichever of them are installed
PKGS_PURGE=(virt-manager libvirt swtpm edk2-ovmf qemu-full qemu-desktop qemu-base)

# libvirt can also run as one daemon per driver; this lab uses libvirtd
MODULAR_DAEMONS=(virtqemud virtnetworkd virtstoraged virtnodedevd virtsecretd
                 virtinterfaced virtnwfilterd virtproxyd)

QEMU_PROFILE_NAME="qemu-lab.qemu-system-x86_64"
QEMU_PROFILE_PATH="/etc/apparmor.d/${QEMU_PROFILE_NAME}"
QEMU_PROFILE_LOCAL="/etc/apparmor.d/local/${QEMU_PROFILE_NAME}"
NFT_FILE="/etc/nftables.d/vmguard.nft"
LOADER="/usr/local/bin/vmguard-load"
HELPER="/usr/local/bin/vmnet"
# Left behind by earlier scripts
LEGACY_HELPERS=(/usr/local/bin/vmnet-inet /usr/local/bin/block-vm-tailscale.sh)
LEGACY_UNITS=(block-vm-tailscale.service)

# State keys describing the machine as it was before the very first install.
# A clean reinstall keeps them, so a later removal still restores the original.
PRESERVE_KEYS="DEFAULT_POOL_ORIG|GRUB_CMDLINE_ORIG|GRUB_MODIFIED|SDBOOT_MODIFIED|SDBOOT_DIR|UKI_MODIFIED|BOOTLOADER|AA_SVC_ENABLED_BY_US|UFW_WAS_ACTIVE|GROUP_ADDED|LSM_WANTED|LSM_BOOT_ID"
PRESERVE_BACKUPS=(_etc_default_grub loader-entries.tar _etc_kernel_cmdline)

UI_LANG=""
LANG_ARG=""
ASSUME_YES=0
SOFT=0
FORCED_ACTION=""
ACTION=""
EXISTING_KIND="none"
FOUND=()
NETS_MADE=()
RELOGIN=0
PURGED=0
FOREIGN=0
PROFILE_JUST_COMPLAINED=0
VM_BACKUP_DIR=""
QEMU_BIN=""

# --- output -------------------------------------------------------------------
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
  C_BLUE=$'\033[1;34m'; C_GREEN=$'\033[1;32m'; C_YELLOW=$'\033[1;33m'
  C_RED=$'\033[1;31m'; C_OFF=$'\033[0m'
else
  C_BLUE=""; C_GREEN=""; C_YELLOW=""; C_RED=""; C_OFF=""
fi

# Every message comes in both languages: pick "español" "English".
# A single argument is printed as is (names, paths, commands).
pick() {
  if [[ $# -lt 2 || "$UI_LANG" == "es" ]]; then printf '%s' "$1"; else printf '%s' "$2"; fi
}
is_es() { [[ "$UI_LANG" == "es" ]]; }
say()  { printf '%s\n' "$(pick "$@")"; }
info() { printf '\n%s==>%s %s\n' "$C_BLUE" "$C_OFF" "$(pick "$@")"; }
ok()   { printf '    %s[ok]%s %s\n' "$C_GREEN" "$C_OFF" "$(pick "$@")"; }
warn() { printf '    %s[!]%s %s\n' "$C_YELLOW" "$C_OFF" "$(pick "$@")"; }
bad()  { printf '    %s[X]%s %s\n' "$C_RED" "$C_OFF" "$(pick "$@")"; }
die()  { printf '\n%s[ERROR]%s %s\n' "$C_RED" "$C_OFF" "$(pick "$@")" >&2; exit 1; }

# --- language -----------------------------------------------------------------
lang_from_locale() {
  case "${LC_ALL:-${LC_MESSAGES:-${LANG:-}}}" in
    es*) echo es ;;
    *)   echo en ;;
  esac
}

# The saved choice, only if sudo does not need a password right now
saved_lang() {
  local l
  l="$(sudo -n grep -E '^UI_LANG=' "$STATE_FILE" 2>/dev/null | tail -1 \
       | cut -d= -f2 | tr -d "'\"" || true)"
  if [[ "$l" == "es" || "$l" == "en" ]]; then echo "$l"; fi
  return 0
}

# $1 = ask (show the menu when there is a terminal) | quiet
choose_language() {
  if [[ -n "$LANG_ARG" ]]; then UI_LANG="$LANG_ARG"; return 0; fi
  local def n d
  def="$(saved_lang)"
  [[ -n "$def" ]] || def="$(lang_from_locale)"
  UI_LANG="$def"
  [[ "${1:-quiet}" == "ask" && -t 0 && -t 1 ]] || return 0
  if [[ "$def" == "es" ]]; then d=1; else d=2; fi
  printf '\n  qemu-secure-lab %s\n\n    1) Español\n    2) English\n\n' "$SCRIPT_VERSION"
  read -r -p "  Idioma / Language [$d]: " n || n=""
  case "${n:-$d}" in
    1|es|ES) UI_LANG="es" ;;
    2|en|EN) UI_LANG="en" ;;
    *)       UI_LANG="$def" ;;
  esac
}

# --- state --------------------------------------------------------------------
ensure_dirs() {
  sudo mkdir -p "$STATE_DIR" "$BACKUP_DIR"
  sudo chmod 700 "$STATE_DIR"
}

state_set() {
  local key="$1" val="$2"
  ensure_dirs
  sudo touch "$STATE_FILE"
  sudo sed -i "/^${key}=/d" "$STATE_FILE"
  printf '%s=%q\n' "$key" "$val" | sudo tee -a "$STATE_FILE" >/dev/null
}

# Does not overwrite: it records how things were before, for the rollback.
state_set_once() {
  local key="$1" val="$2"
  ensure_dirs
  sudo touch "$STATE_FILE"
  sudo grep -q "^${key}=" "$STATE_FILE" 2>/dev/null && return 0
  state_set "$key" "$val"
}

# Values are written with printf %q, so eval reads them back exactly.
# The file is root-only and written by this script alone.
state_get() {
  local line v=""
  line="$(sudo grep -E "^$1=" "$STATE_FILE" 2>/dev/null | tail -1 || true)"
  [[ -n "$line" ]] || return 0
  eval "v=${line#*=}" 2>/dev/null || v=""
  printf '%s' "$v"
}

# Keys that must never be overwritten from the file: 1.0.x stored HELPER=1,
# which would otherwise replace the helper's path.
STATE_PROTECTED=" SELF SCRIPT_VERSION STATE_FORMAT PROFILE_REV STATE_DIR STATE_FILE BACKUP_DIR ALLOW_FILE VM_BACKUP_ROOT HELPER LOADER NFT_FILE QEMU_PROFILE_NAME QEMU_PROFILE_PATH QEMU_PROFILE_LOCAL UI_LANG VMS_ROOT_ENV ISO_DIR DISK_DIR NET_NAT PATH HOME USER "

state_load() {
  sudo test -f "$STATE_FILE" || return 1
  local line key
  while IFS= read -r line; do
    [[ "$line" =~ ^([A-Z_][A-Z0-9_]*)= ]] || continue
    key="${BASH_REMATCH[1]}"
    [[ "$STATE_PROTECTED" != *" $key "* ]] || continue
    [[ "$key" != PKGS_* && "$key" != LEGACY_* && "$key" != MODULAR_DAEMONS && "$key" != CANDIDATE_* ]] || continue
    eval "$line" 2>/dev/null || true
  done < <(sudo cat "$STATE_FILE")
  [[ -z "$VMS_ROOT_ENV" ]] || VMS_ROOT="$VMS_ROOT_ENV"
  ISO_DIR="$VMS_ROOT/ISOs"
  DISK_DIR="$VMS_ROOT/QEMU"
  return 0
}

load_paths() {
  local s
  if [[ -z "$VMS_ROOT_ENV" ]]; then
    s="$(state_get VMS_ROOT)"
    [[ -z "$s" ]] || VMS_ROOT="$s"
  fi
  ISO_DIR="$VMS_ROOT/ISOs"
  DISK_DIR="$VMS_ROOT/QEMU"
}

backup_file() {
  local f="$1" dest
  sudo test -f "$f" || return 0
  ensure_dirs
  dest="$BACKUP_DIR/$(printf '%s' "$f" | tr '/' '_')"
  sudo test -f "$dest" || sudo cp -a "$f" "$dest"
}

restore_file() {
  local f="$1" dest
  dest="$BACKUP_DIR/$(printf '%s' "$f" | tr '/' '_')"
  if sudo test -f "$dest"; then
    sudo cp -a "$dest" "$f"
    ok "restaurado $f" "restored $f"
  fi
  return 0
}

# --- prompts ------------------------------------------------------------------
confirm() {
  local a=""
  read -r -p "$(pick "$1" "$2")" a || a=""
  a="${a,,}"
  [[ "$a" =~ ^(s|si|sí|y|yes)$ ]]
}

confirm_word() {
  local w a=""
  w="$(pick SI YES)"
  read -r -p "$(pick "  Escribe $w para continuar: " "  Type $w to continue: ")" a || a=""
  [[ "$a" == "$w" ]]
}

# --- checks -------------------------------------------------------------------
need_user() {
  [[ $EUID -ne 0 ]] || die "No lo lances con sudo: ejecútalo con tu usuario normal." \
                           "Do not run this with sudo. Run it as your normal user."
  command -v pacman >/dev/null || die "Esto es solo para Arch Linux." "This is for Arch Linux only."
  sudo -v || die "Hace falta sudo." "sudo is required."
}

# firewalld and UFW drive the same netfilter tables and override each other
check_firewall() {
  if systemctl is-active --quiet firewalld 2>/dev/null; then
    echo
    bad "firewalld está activo en este equipo." "firewalld is running on this machine."
    say "  Este script usa UFW, y los dos compiten por las mismas tablas." \
        "  This script uses UFW, and the two fight over the same tables."
    say "  Desactiva firewalld antes de seguir:" "  Disable firewalld before continuing:"
    echo "      sudo systemctl disable --now firewalld"
    die "Cancelado sin tocar nada." "Aborted without changing anything."
  fi
}

check_kvm() {
  if ! grep -qE '^flags[[:space:]]*:.*[[:space:]](vmx|svm)([[:space:]]|$)' /proc/cpuinfo; then
    warn "la CPU no expone vmx ni svm: la virtualización está desactivada en la BIOS/UEFI" \
         "the CPU exposes neither vmx nor svm: virtualisation is off in BIOS/UEFI"
    warn "o no existe. Las VMs irían emuladas y muy lentas." \
         "or absent. VMs would run emulated and very slowly."
  fi
  if grep -qE '(^| )mitigations=off( |$)' /proc/cmdline 2>/dev/null; then
    warn "tienes mitigations=off en la línea de kernel: mala idea con VMs de por medio" \
         "mitigations=off is on your kernel command line: a bad idea when running VMs"
  fi
}

# The stock /etc/nftables.conf starts with "flush ruleset": if nftables.service
# runs, it can wipe UFW and vmguard at boot.
check_nftables_service() {
  if systemctl is-enabled --quiet nftables.service 2>/dev/null \
     && grep -q 'flush ruleset' /etc/nftables.conf 2>/dev/null; then
    warn "nftables.service está activo y su /etc/nftables.conf borra todas las reglas" \
         "nftables.service is enabled and its /etc/nftables.conf flushes every rule"
    warn "al arrancar, UFW incluido. Con UFW no lo necesitas:" \
         "at boot, UFW included. With UFW you do not need it:"
    warn "    sudo systemctl disable nftables.service"
  fi
  return 0
}

apparmor_active() {
  [[ -d /sys/kernel/security/apparmor ]] && \
  grep -qw apparmor /sys/kernel/security/lsm 2>/dev/null
}

detect_qemu_bin() {
  local p
  command -v qemu-system-x86_64 2>/dev/null && return 0
  for p in /usr/bin/qemu-system-x86_64 /usr/local/bin/qemu-system-x86_64; do
    if sudo test -x "$p"; then echo "$p"; return 0; fi
  done
  return 1
}

pkg_installed() { pacman -Qq "$1" &>/dev/null; }

ufw_active() {
  command -v ufw >/dev/null || return 1
  sudo env LC_ALL=C ufw status 2>/dev/null | grep -x 'Status: active' >/dev/null
}

# --- libvirt ------------------------------------------------------------------
virsh_ok() {
  command -v virsh >/dev/null || return 1
  sudo virsh uri &>/dev/null
}

# Detection needs to see VMs and networks even if libvirtd is stopped
ensure_libvirt_up() {
  command -v virsh >/dev/null || return 0
  virsh_ok && return 0
  sudo systemctl start libvirtd.service >/dev/null 2>&1 || true
  local i
  for i in 1 2 3 4 5; do
    virsh_ok && return 0
    sleep 1
  done
  return 0
}

list_vms()   { virsh_ok || return 0; sudo virsh list --all --name 2>/dev/null | sed '/^$/d' || true; }
list_nets()  { virsh_ok || return 0; sudo virsh net-list --all --name 2>/dev/null | sed '/^$/d' || true; }
list_pools() { virsh_ok || return 0; sudo virsh pool-list --all --name 2>/dev/null | sed '/^$/d' || true; }
running_vms() {
  virsh_ok || return 0
  sudo virsh list --name --state-running --state-paused 2>/dev/null | sed '/^$/d' || true
}
net_exists()  { sudo virsh net-info  "$1" &>/dev/null; }
pool_exists() { sudo virsh pool-info "$1" &>/dev/null; }
net_active()  { sudo env LC_ALL=C virsh net-info "$1" 2>/dev/null | grep -E '^Active:[[:space:]]+yes' >/dev/null; }

bridge_of_net() {
  net_exists "$1" || return 0
  sudo virsh net-dumpxml "$1" 2>/dev/null \
    | sed -n "s/.*<bridge name=['\"]\([^'\"]*\)['\"].*/\1/p" | head -1 || true
}

# /24 prefix of a defined libvirt network, empty if it has none
subnet_of_network() {
  local actual
  net_exists "$1" || return 0
  actual="$(sudo virsh net-dumpxml "$1" 2>/dev/null \
    | sed -n "s:.*<ip address=['\"]\([0-9.]*\)['\"].*:\1:p" | head -1 || true)"
  [[ "$actual" =~ ^([0-9]+\.[0-9]+\.[0-9]+)\.[0-9]+$ ]] || return 0
  printf '%s' "${BASH_REMATCH[1]}"
}

names_for_lang() {
  if [[ "$1" == "es" ]]; then
    NET_FREE="lab-libre"; NET_ISO="lab-aislada"; POOL_DISKS="lab-discos"
  else
    NET_FREE="lab-open";  NET_ISO="lab-isolated"; POOL_DISKS="lab-disks"
  fi
}

# Where a VM goes when its old network disappears. Anything not recognised
# lands on lab-nat, which has no internet until it is granted.
net_alias() {
  local n="${1,,}"
  case "$n" in
    *libre*|*open*)         echo "$NET_FREE" ;;
    *aislad*|*isolat*)      echo "$NET_ISO" ;;
    *)                      echo "$NET_NAT" ;;
  esac
}

sed_escape() { printf '%s' "$1" | sed 's/[][\.*^$|/]/\\&/g'; }

# --- detecting an existing setup ----------------------------------------------
# EXISTING_KIND:
#   none     nothing QEMU/libvirt related on the machine
#   current  installed by this version (state format 6): just carry on
#   qsl1     installed by qemu-secure-lab 1.0.x, either edition
#   legacy   left by an older script (qemuV4, earlier setups)
#   plain    QEMU/libvirt installed by hand or by something else
detect_existing() {
  FOUND=()
  EXISTING_KIND="none"
  local v="" artifacts=0 p n nets="" vms="" pkgs=() mods=()

  if sudo test -f "$STATE_FILE"; then
    v="$(state_get LAB_VERSION)"
    if [[ "$v" == "$STATE_FORMAT" ]]; then
      FOUND+=("qemu-secure-lab 2.x")
      EXISTING_KIND="current"
      return 0
    fi
    if [[ "$v" == "5" ]]; then
      FOUND+=("qemu-secure-lab 1.0.x")
    else
      FOUND+=("$(pick "estado de una versión antigua del script (formato v${v:-?}, p. ej. qemuV4)" \
                      "state from an old version of the script (format v${v:-?}, e.g. qemuV4)")")
    fi
  fi

  if sudo test -e /etc/systemd/system/vmguard.service; then FOUND+=("vmguard.service"); artifacts=1; fi
  if sudo nft list table inet vmguard &>/dev/null; then
    FOUND+=("$(pick "tabla nftables 'inet vmguard'" "nftables table 'inet vmguard'")"); artifacts=1
  fi
  for p in "$HELPER" "$LOADER" "${LEGACY_HELPERS[@]}"; do
    if [[ -e "$p" ]]; then FOUND+=("$p"); artifacts=1; fi
  done
  for p in "${LEGACY_UNITS[@]}"; do
    if [[ -e "/etc/systemd/system/$p" ]]; then FOUND+=("$p"); artifacts=1; fi
  done
  for p in /etc/apparmor.d/qemu-lab*; do
    if [[ -e "$p" ]]; then FOUND+=("$(pick "perfil AppArmor $p" "AppArmor profile $p")"); artifacts=1; fi
  done
  if command -v ufw >/dev/null; then
    n="$(sudo ufw show added 2>/dev/null | grep -cE '^ufw .*(virbr|qemu-lab)' || true)"
    if [[ "${n:-0}" -gt 0 ]]; then
      FOUND+=("$(pick "$n reglas UFW sobre virbr*" "$n UFW rules on virbr*")"); artifacts=1
    fi
  fi

  for p in qemu-full qemu-desktop qemu-base libvirt virt-manager; do
    if pkg_installed "$p"; then pkgs+=("$p"); fi
  done
  if ((${#pkgs[@]})); then FOUND+=("$(pick "paquetes: ${pkgs[*]}" "packages: ${pkgs[*]}")"); fi

  if pkg_installed libvirt; then
    ensure_libvirt_up
    nets="$(list_nets | paste -sd' ' - || true)"
    vms="$(list_vms | paste -sd' ' - || true)"
    [[ -z "$nets" ]] || FOUND+=("$(pick "redes libvirt: $nets" "libvirt networks: $nets")")
    [[ -z "$vms"  ]] || FOUND+=("VMs: $vms")
    for p in "${MODULAR_DAEMONS[@]}"; do
      if systemctl is-enabled --quiet "$p.socket" 2>/dev/null; then mods+=("$p"); fi
    done
    if ((${#mods[@]})); then
      FOUND+=("$(pick "demonios modulares de libvirt: ${mods[*]}" "modular libvirt daemons: ${mods[*]}")")
    fi
  fi

  if [[ "$v" == "5" ]]; then
    EXISTING_KIND="qsl1"
  elif [[ -n "$v" ]] || sudo test -f "$STATE_FILE" || ((artifacts)); then
    EXISTING_KIND="legacy"
  elif ((${#pkgs[@]})) || [[ -n "$vms" ]]; then
    EXISTING_KIND="plain"
  fi
  return 0
}

print_found() {
  local f
  for f in "${FOUND[@]}"; do printf '      - %s\n' "$f"; done
}

choose_existing_action() {
  local rec a
  if [[ "$EXISTING_KIND" == "qsl1" ]]; then rec=2; else rec=1; fi
  info "Ya hay una instalación de QEMU/libvirt en este equipo" \
       "There is already a QEMU/libvirt setup on this machine"
  print_found
  echo
  say "  ¿Qué hago con ella?" "  What should I do with it?"
  echo
  say "    1) Eliminarla por completo e instalar limpio" \
      "    1) Remove it completely and install clean"
  say "    2) Conservarla: sobrescribirla, corregirla y blindarla" \
      "    2) Keep it: overwrite, fix and harden it"
  say "    3) Solo eliminarla por completo, y salir" \
      "    3) Only remove it completely, and exit"
  say "    4) Cancelar" "    4) Cancel"
  echo
  say "  En las tres se conservan las VMs: definiciones, discos, ISOs, NVRAM," \
      "  All three keep the VMs: definitions, disks, ISOs, NVRAM, TPM state"
  say "  TPM y snapshots. Antes de quitar nada se copia todo lo pequeño a" \
      "  and snapshots. Before removing anything, the small files are copied to"
  say "  $VM_BACKUP_ROOT."
  echo
  if [[ ! -t 0 ]]; then
    die "Sin terminal no puedo preguntar. Elige con:  $SELF reinstall | repair | remove" \
        "No terminal to ask on. Choose with:  $SELF reinstall | repair | remove"
  fi
  read -r -p "$(pick "  Opción [recomendada: $rec]: " "  Choice [recommended: $rec]: ")" a || a=""
  case "${a:-$rec}" in
    1) ACTION="reinstall" ;;
    2) ACTION="repair" ;;
    3) ACTION="remove" ;;
    *) echo; say "Cancelado. No he tocado nada." "Cancelled. Nothing was changed."; exit 0 ;;
  esac
  if [[ "$ACTION" != "repair" ]] && ! ((ASSUME_YES)); then
    echo
    warn "se quitarán paquetes, redes, pools, cortafuegos y configuración de libvirt" \
         "packages, networks, pools, firewall rules and libvirt configuration will go"
    confirm_word || { say "Cancelado. No he tocado nada." "Cancelled. Nothing was changed."; exit 0; }
  fi
}

# --- VMs off and backed up ----------------------------------------------------
# Shuts them down cleanly. It never forces a VM off.
ensure_vms_off() {
  local running vm i
  running="$(running_vms)"
  [[ -n "$running" ]] || return 0
  echo
  warn "estas VMs están encendidas:" "these VMs are running:"
  while read -r vm; do printf '        - %s\n' "$vm"; done <<<"$running"
  if ((ASSUME_YES)) || confirm "    ¿Las apago de forma ordenada? [s/N] " "    Shut them down cleanly? [y/N] "; then
    while read -r vm; do
      [[ -n "$vm" ]] || continue
      sudo virsh resume   "$vm" >/dev/null 2>&1 || true
      sudo virsh shutdown "$vm" >/dev/null 2>&1 || true
    done <<<"$running"
    say "    esperando a que se apaguen (hasta 2 minutos)..." \
        "    waiting for them to shut down (up to 2 minutes)..."
    for ((i = 0; i < 60; i++)); do
      [[ -n "$(running_vms)" ]] || break
      sleep 2
    done
    [[ -z "$(running_vms)" ]] || die \
      "Alguna VM no se ha apagado. Apágala desde dentro o desde virt-manager y vuelve a lanzar esto." \
      "Some VM did not shut down. Shut it down from inside or from virt-manager and run this again."
    ok "VMs apagadas" "VMs shut down"
  else
    die "Apaga las VMs y vuelve a lanzarlo. No he tocado nada." \
        "Shut the VMs down and run this again. Nothing was changed."
  fi
}

# Definitions, snapshots metadata, NVRAM and TPM state: small, and all a VM
# needs besides its disks. Disks and ISOs are never copied nor touched.
backup_vms() {
  virsh_ok || return 0
  local dir vm snap n p
  dir="$VM_BACKUP_ROOT/$(date +%Y%m%d-%H%M%S)"
  sudo mkdir -p "$dir/vms" "$dir/networks" "$dir/pools"
  sudo chmod 700 "$VM_BACKUP_ROOT" "$dir"
  while read -r vm; do
    [[ -n "$vm" ]] || continue
    sudo virsh dumpxml --inactive --security-info "$vm" 2>/dev/null \
      | sudo tee "$dir/vms/$vm.xml" >/dev/null || true
    while read -r snap; do
      [[ -n "$snap" ]] || continue
      sudo mkdir -p "$dir/vms/$vm.snapshots"
      sudo virsh snapshot-dumpxml --security-info "$vm" "$snap" 2>/dev/null \
        | sudo tee "$dir/vms/$vm.snapshots/$snap.xml" >/dev/null || true
    done < <(sudo virsh snapshot-list --name "$vm" 2>/dev/null | sed '/^$/d' || true)
  done < <(list_vms)
  while read -r n; do
    [[ -n "$n" ]] || continue
    sudo virsh net-dumpxml --inactive "$n" 2>/dev/null | sudo tee "$dir/networks/$n.xml" >/dev/null || true
  done < <(list_nets)
  while read -r p; do
    [[ -n "$p" ]] || continue
    sudo virsh pool-dumpxml --inactive "$p" 2>/dev/null | sudo tee "$dir/pools/$p.xml" >/dev/null || true
  done < <(list_pools)
  if sudo test -d /var/lib/libvirt/qemu/nvram; then sudo cp -a /var/lib/libvirt/qemu/nvram "$dir/nvram"; fi
  if sudo test -d /var/lib/libvirt/swtpm;      then sudo cp -a /var/lib/libvirt/swtpm "$dir/swtpm"; fi
  cat <<EOF | sudo tee "$dir/RESTORE.txt" >/dev/null
qemu-secure-lab $SCRIPT_VERSION - $(date '+%Y-%m-%d %H:%M')

Safety copy. None of this is needed while the VMs stay defined.
Copia de seguridad. No hace falta nada de esto mientras las VMs sigan definidas.

Define a VM again / Volver a definir una VM:
  sudo virsh define vms/<vm>.xml
Snapshots:
  sudo virsh snapshot-create <vm> --xmlfile vms/<vm>.snapshots/<snap>.xml --redefine
NVRAM (UEFI) and TPM / NVRAM (UEFI) y TPM:
  nvram/  -> /var/lib/libvirt/qemu/nvram/
  swtpm/  -> /var/lib/libvirt/swtpm/

Disks and ISOs were not copied: they are still where they were.
Los discos y las ISOs no se copian: siguen donde estaban.
EOF
  VM_BACKUP_DIR="$dir"
  ok "definiciones, snapshots, NVRAM y TPM copiados en $dir" \
     "definitions, snapshots, NVRAM and TPM copied to $dir"
}

# --- removal ------------------------------------------------------------------
# Removes every UFW rule that mentions a virbr* interface or a qemu-lab
# comment, whichever script added it. Works with UFW on or off.
# PURGED counts them all; FOREIGN only those this version would not write.
is_our_rule() {
  local l="$1" br
  [[ "$l" == *" out on "* ]] && return 1
  [[ "$l" =~ comment\ \'qemu-lab\ (DHCP|DNS|egress)\' ]] || return 1
  for br in "$BR_NAT" "$BR_FREE"; do
    [[ "$l" == *" in on $br "* ]] && return 0
  done
  return 1
}

ufw_purge_lab_rules() {
  PURGED=0
  FOREIGN=0
  command -v ufw >/dev/null || return 0
  local added line rest words=() n guard=0
  # Read the whole list first: ufw takes a lock and each delete is a new run
  added="$(sudo ufw show added 2>/dev/null || true)"
  while IFS= read -r line; do
    [[ "$line" == ufw\ * ]] || continue
    [[ "$line" =~ virbr|qemu-lab ]] || continue
    is_our_rule "$line" || FOREIGN=$((FOREIGN + 1))
    rest="${line#ufw }"
    rest="$(sed -E "s/ comment '[^']*'//" <<<"$rest")"
    read -r -a words <<<"$rest"
    if [[ "${words[0]}" == "route" ]]; then
      sudo ufw route delete "${words[@]:1}" >/dev/null 2>&1 || true
    else
      sudo ufw delete "${words[@]}" >/dev/null 2>&1 || true
    fi
    PURGED=$((PURGED + 1))
  done <<<"$added"
  # Anything that did not match by its spec goes by number
  if ufw_active; then
    while ((guard < 200)); do
      n="$(sudo env LC_ALL=C ufw status numbered 2>/dev/null | grep -E 'virbr|qemu-lab' \
           | sed -nE 's/^\[ *([0-9]+)\].*/\1/p' | sort -rn | head -1 || true)"
      [[ -n "$n" ]] || break
      sudo ufw --force delete "$n" >/dev/null 2>&1 || break
      guard=$((guard + 1))
    done
  fi
  return 0
}

# The July-era setup inserted drops into iptables-nft's FORWARD chain
purge_legacy_forward_rules() {
  local h
  while read -r h; do
    [[ -n "$h" ]] || continue
    sudo nft delete rule ip filter FORWARD handle "$h" >/dev/null 2>&1 || true
  done < <(sudo nft -a list chain ip filter FORWARD 2>/dev/null \
           | grep -E 'iifname "virbr[^"]*".*tailscale' | sed -nE 's/.*# handle ([0-9]+)$/\1/p' || true)
  return 0
}

remove_legacy_bits() {
  local u f script
  for u in "${LEGACY_UNITS[@]}"; do
    f="/etc/systemd/system/$u"
    [[ -e "$f" ]] || continue
    script="$(sed -n 's/^ExecStart=[-@+!:]*//p' "$f" | awk '{print $1}' | head -1 || true)"
    sudo systemctl disable --now "$u" >/dev/null 2>&1 || true
    sudo rm -f "$f"
    if [[ "$script" == /usr/local/* ]]; then sudo rm -f "$script"; fi
    ok "$u retirado" "$u removed"
  done
  for f in "${LEGACY_HELPERS[@]}"; do
    if [[ -e "$f" ]]; then sudo rm -f "$f"; ok "$f retirado" "$f removed"; fi
  done
  # AppArmor profiles from older scripts, other than the current one
  for f in /etc/apparmor.d/qemu-lab*; do
    [[ -e "$f" && "$f" != "$QEMU_PROFILE_PATH" ]] || continue
    sudo apparmor_parser -R "$f" >/dev/null 2>&1 || true
    sudo rm -f "$f"
    ok "perfil antiguo $f retirado" "old profile $f removed"
  done
  purge_legacy_forward_rules
  sudo systemctl daemon-reload
}

remove_firewall() {
  local mode="$1"
  info "Contención de red y cortafuegos" "Network containment and firewall"
  sudo systemctl disable --now vmguard.service >/dev/null 2>&1 || true
  sudo rm -f /etc/systemd/system/vmguard.service "$NFT_FILE" "$LOADER" "$HELPER"
  sudo rmdir /etc/nftables.d 2>/dev/null || true
  sudo nft delete table inet vmguard >/dev/null 2>&1 || true
  ok "vmguard y vmnet retirados" "vmguard and vmnet removed"
  remove_legacy_bits
  if command -v ufw >/dev/null; then
    ufw_purge_lab_rules
    if ((PURGED)); then ok "$PURGED reglas UFW sobre virbr* retiradas" "$PURGED UFW rules on virbr* removed"; fi
    restore_file /etc/default/ufw
    sudo ufw reload >/dev/null 2>&1 || true
    if [[ "$mode" != "reinstall" && "${UFW_WAS_ACTIVE:-1}" == "0" ]]; then
      sudo ufw disable >/dev/null 2>&1 || true
      warn "UFW desactivado: estaba apagado antes de instalar. El equipo se queda sin cortafuegos." \
           "UFW disabled: it was off before the install. The machine has no firewall now."
    fi
  fi
}

remove_profiles() {
  local f any=0
  for f in /etc/apparmor.d/qemu-lab*; do
    [[ -e "$f" ]] || continue
    any=1
    sudo apparmor_parser -R "$f" >/dev/null 2>&1 || true
    sudo rm -f "$f"
  done
  # The local file only goes if nobody wrote rules into it
  if [[ -f "$QEMU_PROFILE_LOCAL" ]] && ! grep -qvE '^[[:space:]]*(#|$)' "$QEMU_PROFILE_LOCAL"; then
    sudo rm -f "$QEMU_PROFILE_LOCAL"
  fi
  if ((any)); then ok "perfil AppArmor de QEMU retirado" "QEMU AppArmor profile removed"; fi
  return 0
}

remove_acls() {
  command -v setfacl >/dev/null || return 0
  local qu="${QEMU_USER:-libvirt-qemu}" d
  id -u "$qu" >/dev/null 2>&1 || return 0
  sudo setfacl -x "u:$qu" "$HOME"     2>/dev/null || true
  sudo setfacl -x "u:$qu" "$VMS_ROOT" 2>/dev/null || true
  for d in "$ISO_DIR" "$DISK_DIR"; do
    [[ -d "$d" ]] || continue
    sudo setfacl -R -x    "u:$qu" "$d" 2>/dev/null || true
    sudo setfacl -R -d -x "u:$qu" "$d" 2>/dev/null || true
  done
  ok "ACLs de '$qu' retiradas" "ACLs for '$qu' removed"
}

# soft: only the lab's own networks and pools. Otherwise every one of them,
# except pools a VM disk refers to by name (that VM would not boot without it).
remove_networks_and_pools() {
  local mode="$1" n p vm keep=" "
  local -A seen=()
  local nets=() pools=()
  virsh_ok || return 0
  info "Redes y pools de libvirt" "libvirt networks and pools"
  if [[ "$mode" == "soft" ]]; then
    for n in ${NETS_NEW:-} "$NET_NAT" lab-libre lab-open lab-aislada lab-isolated; do
      [[ -z "${seen[$n]:-}" ]] || continue
      seen[$n]=1
      if net_exists "$n"; then nets+=("$n"); fi
    done
    for p in ${POOLS_NEW:-} "$POOL_ISOS" lab-discos lab-disks; do
      [[ -z "${seen[pool:$p]:-}" ]] || continue
      seen[pool:$p]=1
      if pool_exists "$p"; then pools+=("$p"); fi
    done
    # 'default' only pointed at the disk folder because of the lab
    if [[ "$(pool_path "$POOL_DEFAULT")" == "$DISK_DIR" ]]; then pools+=("$POOL_DEFAULT"); fi
  else
    mapfile -t nets  < <(list_nets)
    mapfile -t pools < <(list_pools)
  fi
  while read -r vm; do
    [[ -n "$vm" ]] || continue
    while read -r p; do
      [[ -z "$p" ]] || keep+="$p "
    done < <(sudo virsh dumpxml --inactive "$vm" 2>/dev/null \
             | grep -o "<source pool='[^']*'" | sed "s/.*pool='//; s/'\$//" || true)
  done < <(list_vms)

  for n in "${nets[@]}"; do
    sudo virsh net-destroy  "$n" >/dev/null 2>&1 || true
    sudo virsh net-undefine "$n" >/dev/null 2>&1 || true
    ok "red '$n' eliminada" "network '$n' removed"
  done
  for p in "${pools[@]}"; do
    if [[ "$keep" == *" $p "* ]]; then
      warn "el pool '$p' se queda: una VM usa un volumen suyo por nombre" \
           "pool '$p' stays: a VM refers to one of its volumes by name"
      continue
    fi
    sudo virsh pool-destroy  "$p" >/dev/null 2>&1 || true
    sudo virsh pool-undefine "$p" >/dev/null 2>&1 || true
    ok "pool '$p' eliminado (sus ficheros siguen donde estaban)" "pool '$p' removed (its files stay where they were)"
  done
  # Puts back the 'default' pool the lab replaced. The disks that moved stay
  # in the disk folder, where their VMs now expect them.
  if [[ "$mode" == "soft" && -n "${DEFAULT_POOL_ORIG:-}" ]] && ! pool_exists "$POOL_DEFAULT" \
     && [[ -z "$(pool_at_path "$DEFAULT_POOL_ORIG")" ]]; then
    if sudo virsh pool-define-as "$POOL_DEFAULT" dir --target "$DEFAULT_POOL_ORIG" >/dev/null 2>&1; then
      sudo virsh pool-autostart "$POOL_DEFAULT" >/dev/null 2>&1 || true
      sudo virsh pool-start     "$POOL_DEFAULT" >/dev/null 2>&1 || true
      ok "pool '$POOL_DEFAULT' de vuelta en $DEFAULT_POOL_ORIG" "pool '$POOL_DEFAULT' back at $DEFAULT_POOL_ORIG"
    fi
  fi
  return 0
}

stop_libvirt() {
  local u d s
  for u in libvirt-guests.service libvirtd.service libvirtd.socket libvirtd-ro.socket \
           libvirtd-admin.socket libvirtd-tcp.socket libvirtd-tls.socket \
           virtlogd.service virtlogd.socket virtlogd-admin.socket \
           virtlockd.service virtlockd.socket virtlockd-admin.socket; do
    sudo systemctl disable --now "$u" >/dev/null 2>&1 || true
  done
  for d in "${MODULAR_DAEMONS[@]}"; do
    for s in "$d.service" "$d.socket" "$d-ro.socket" "$d-admin.socket"; do
      sudo systemctl disable --now "$s" >/dev/null 2>&1 || true
    done
  done
  ok "servicios de libvirt parados" "libvirt services stopped"
}

purge_packages() {
  local to=() left=() p pass
  for p in "${PKGS_PURGE[@]}"; do
    if pkg_installed "$p"; then to+=("$p"); fi
  done
  if ((${#to[@]} == 0)); then ok "no quedaban paquetes del laboratorio" "no lab packages left"; return 0; fi
  info "Desinstalando: ${to[*]}" "Removing: ${to[*]}"
  if ! sudo pacman -Rns --noconfirm "${to[@]}"; then
    # Something else depends on one of them: go one at a time, twice, since
    # the order in which they free each other is not known in advance.
    for pass in 1 2; do
      left=()
      for p in "${to[@]}"; do
        pkg_installed "$p" || continue
        sudo pacman -Rns --noconfirm "$p" >/dev/null 2>&1 || left+=("$p")
      done
    done
  fi
  if ((${#left[@]})); then
    warn "no he podido quitar ${left[*]}: otros paquetes dependen de ellos" \
         "could not remove ${left[*]}: other packages depend on them"
    warn "mira cuáles:  pacman -Qi ${left[0]} | grep -i required" \
         "see which:  pacman -Qi ${left[0]} | grep -i required"
  else
    ok "paquetes eliminados (con su configuración)" "packages removed (with their configuration)"
  fi
}

# Tables libvirt leaves behind once it is gone
clean_libvirt_nft() {
  local t
  for t in "ip libvirt_network" "ip6 libvirt_network" "inet libvirt_network"; do
    # shellcheck disable=SC2086
    sudo nft delete table $t >/dev/null 2>&1 || true
  done
  return 0
}

revert_boot() {
  if [[ "${GRUB_MODIFIED:-0}" == "1" ]]; then
    info "Restaurando la línea de kernel de GRUB" "Restoring the GRUB kernel command line"
    if [[ -n "${GRUB_CMDLINE_ORIG:-}" ]]; then
      awk -v old="$GRUB_CMDLINE_ORIG" '
        /^GRUB_CMDLINE_LINUX_DEFAULT=/ && !d { print old; d=1; next } { print }
      ' /etc/default/grub | sudo tee /etc/default/grub.lab >/dev/null
      sudo mv /etc/default/grub.lab /etc/default/grub
    else
      restore_file /etc/default/grub
    fi
    sudo grub-mkconfig -o /boot/grub/grub.cfg >/dev/null 2>&1 || warn "grub-mkconfig ha fallado" "grub-mkconfig failed"
    ok "GRUB restaurado (efectivo al reiniciar)" "GRUB restored (effective after reboot)"
  fi
  if [[ "${SDBOOT_MODIFIED:-0}" == "1" ]] && sudo test -f "$BACKUP_DIR/loader-entries.tar"; then
    sudo tar -xf "$BACKUP_DIR/loader-entries.tar" -C "${SDBOOT_DIR:-/boot/loader}"
    ok "entradas de systemd-boot restauradas" "systemd-boot entries restored"
  fi
  if [[ "${UKI_MODIFIED:-0}" == "1" ]]; then
    restore_file /etc/kernel/cmdline
    sudo mkinitcpio -P >/dev/null 2>&1 || warn "mkinitcpio ha fallado" "mkinitcpio failed"
  fi
  return 0
}

revert_system() {
  if [[ "${AA_SVC_ENABLED_BY_US:-0}" == "1" ]]; then
    sudo systemctl disable apparmor.service >/dev/null 2>&1 || true
    ok "apparmor.service desactivado (estaba así antes)" "apparmor.service disabled (as it was before)"
  fi
  if [[ "${GROUP_ADDED:-0}" == "1" ]]; then
    sudo gpasswd -d "${LAB_USER:-$USER}" libvirt >/dev/null 2>&1 || true
    ok "usuario fuera del grupo libvirt" "user removed from the libvirt group"
  fi
  return 0
}

# Clean reinstall: the facts about the original machine survive, and so do
# the per-VM internet grants, since the VMs themselves are kept.
wipe_state() {
  local mode="$1" tmp b
  if [[ "$mode" == "reinstall" ]] && sudo test -d "$STATE_DIR"; then
    tmp="$(mktemp -d)"
    sudo grep -E "^(${PRESERVE_KEYS})=" "$STATE_FILE" 2>/dev/null > "$tmp/state" || true
    for b in "${PRESERVE_BACKUPS[@]}"; do
      if sudo test -f "$BACKUP_DIR/$b"; then sudo cp -a "$BACKUP_DIR/$b" "$tmp/$b"; fi
    done
    if sudo test -f "$ALLOW_FILE"; then sudo cp -a "$ALLOW_FILE" "$tmp/allow"; fi
    sudo rm -rf "$STATE_DIR"
    ensure_dirs
    [[ ! -s "$tmp/state" ]] || sudo cp "$tmp/state" "$STATE_FILE"
    for b in "${PRESERVE_BACKUPS[@]}"; do
      if [[ -f "$tmp/$b" ]]; then sudo cp -a "$tmp/$b" "$BACKUP_DIR/$b"; fi
    done
    if [[ -f "$tmp/allow" ]]; then sudo cp -a "$tmp/allow" "$ALLOW_FILE"; fi
    sudo rm -rf "$tmp"
  else
    sudo rm -rf "$STATE_DIR"
  fi
  return 0
}

# full       everything, packages included
# soft       configuration only; qemu and libvirt stay installed
# reinstall  like full, but the boot line and original-machine facts stay
do_remove() {
  local mode="$1" s
  state_load >/dev/null 2>&1 || true
  [[ -n "$NET_FREE" ]] || names_for_lang "$UI_LANG"
  ensure_libvirt_up
  ensure_vms_off
  info "Copia de seguridad de las VMs" "Backing up the VMs"
  backup_vms
  remove_firewall "$mode"
  remove_profiles
  remove_acls
  remove_networks_and_pools "$mode"

  if [[ "$mode" == "soft" ]]; then
    if [[ "${QCONF_MODIFIED:-0}" == "1" ]]; then
      restore_file /etc/libvirt/qemu.conf
      sudo systemctl restart libvirtd.service >/dev/null 2>&1 || true
    fi
    if [[ -n "${MODULAR_WAS:-}" ]]; then
      sudo systemctl disable --now libvirtd.service libvirtd.socket >/dev/null 2>&1 || true
      for s in ${MODULAR_WAS}; do
        sudo systemctl enable --now "$s.socket" >/dev/null 2>&1 || true
      done
      ok "demonios modulares de libvirt reactivados" "modular libvirt daemons re-enabled"
    fi
  else
    stop_libvirt
    purge_packages
    clean_libvirt_nft
  fi

  if [[ "$mode" != "reinstall" ]]; then
    revert_boot
    revert_system
  fi
  wipe_state "$mode"
  # What was loaded from the old state must not leak into the new install
  NET_FREE=""; NET_ISO=""; POOL_DISKS=""
  BR_NAT="virbr-lab"; BR_ISO="virbr-iso"; BR_FREE="virbr-open"
  ok "estado del laboratorio eliminado" "lab state removed"
}

banner_removed() {
  local root="$VMS_ROOT"
  if is_es; then cat <<EOF

========================================================================
  ELIMINADO

  SIGUE EN SU SITIO (es tuyo):
    $root                      discos e ISOs
    /etc/libvirt/qemu/*.xml     definiciones de las VMs
    /var/lib/libvirt/qemu/nvram y /var/lib/libvirt/swtpm

  Copia de seguridad:  ${VM_BACKUP_DIR:-(no había VMs)}

  Si se tocó la línea de kernel, REINICIA para terminar.
========================================================================

EOF
  else cat <<EOF

========================================================================
  REMOVED

  STILL IN PLACE (it is yours):
    $root                      disks and ISOs
    /etc/libvirt/qemu/*.xml     VM definitions
    /var/lib/libvirt/qemu/nvram and /var/lib/libvirt/swtpm

  Safety copy:  ${VM_BACKUP_DIR:-(there were no VMs)}

  If the kernel command line was touched, REBOOT to finish.
========================================================================

EOF
  fi
}

# --- taking over an existing setup --------------------------------------------
repair_existing() {
  info "Corrigiendo lo que ya había" "Fixing what was already there"
  local v
  remove_legacy_bits
  # 1.0.x recorded HELPER=1; the key is harmless now but misleading
  if sudo test -f "$STATE_FILE"; then sudo sed -i '/^HELPER=/d' "$STATE_FILE"; fi
  v="$(state_get LAB_VERSION)"
  # A state file from a pre-1.0 script describes different networks and
  # rules. The facts about the original machine are still valid; the profile
  # is rebuilt from scratch in complain mode.
  if [[ -n "$v" && "$v" != "5" && "$v" != "$STATE_FORMAT" ]]; then
    state_set PROFILE_FORCE_COMPLAIN 1
    ok "estado antiguo (v$v) adaptado al formato actual" "old state (v$v) converted to the current format"
  fi
  ok "restos de scripts anteriores retirados" "leftovers from earlier scripts removed"
}

# Names follow, in this order: what the state recorded, the lab networks that
# already exist (either edition), the language chosen now.
resolve_names() {
  local s es=0 en=0 b
  s="$(state_get NET_FREE)"
  if [[ -n "$s" ]]; then
    NET_FREE="$s"
    NET_ISO="$(state_get NET_ISO)"
    POOL_DISKS="$(state_get POOL_DISKS)"
  fi
  if [[ -z "$NET_FREE" || -z "$NET_ISO" || -z "$POOL_DISKS" ]]; then
    if virsh_ok; then
      if net_exists lab-libre || net_exists lab-aislada; then es=1; fi
      if net_exists lab-open  || net_exists lab-isolated; then en=1; fi
    fi
    if   ((es && en)); then names_for_lang "$UI_LANG"
    elif ((es));       then names_for_lang es
    elif ((en));       then names_for_lang en
    else                    names_for_lang "$UI_LANG"
    fi
    if virsh_ok; then
      if pool_exists lab-discos; then POOL_DISKS="lab-discos"
      elif pool_exists lab-disks; then POOL_DISKS="lab-disks"
      fi
    fi
  fi
  if virsh_ok; then
    b="$(bridge_of_net "$NET_NAT")";  [[ -z "$b" ]] || BR_NAT="$b"
    b="$(bridge_of_net "$NET_FREE")"; [[ -z "$b" ]] || BR_FREE="$b"
    b="$(bridge_of_net "$NET_ISO")";  [[ -z "$b" ]] || BR_ISO="$b"
  fi
  state_set NET_FREE   "$NET_FREE"
  state_set NET_ISO    "$NET_ISO"
  state_set POOL_DISKS "$POOL_DISKS"
}

# --- packages and services ----------------------------------------------------
step_packages() {
  info "Paquetes" "Packages"
  local fresh=() p
  if pkg_installed qemu-full; then
    # qemu-full already contains qemu-desktop
    PKGS_BASE=("${PKGS_BASE[@]/qemu-desktop/qemu-full}")
  elif pkg_installed qemu-base && ! pkg_installed qemu-desktop; then
    die "Tienes qemu-base, que no trae la pantalla SPICE de virt-manager. Cámbialo (acepta quitar qemu-base) y vuelve a lanzarme:  sudo pacman -S qemu-desktop" \
        "You have qemu-base, which lacks the SPICE display virt-manager uses. Swap it (accept removing qemu-base) and run me again:  sudo pacman -S qemu-desktop"
  fi
  # Legacy iptables conflicts with iptables-nft and pacman asks before
  # swapping them; --noconfirm would answer no.
  if pkg_installed iptables && ! pkg_installed iptables-nft; then
    warn "hay que cambiar iptables por iptables-nft: pacman te pedirá confirmarlo" \
         "iptables has to be swapped for iptables-nft: pacman will ask you to confirm"
    sudo pacman -S --needed iptables-nft || die "Sin iptables-nft no puedo seguir." "Cannot continue without iptables-nft."
  fi
  for p in "${PKGS_BASE[@]}"; do
    pkg_installed "$p" || fresh+=("$p")
  done
  sudo pacman -S --needed --noconfirm "${PKGS_BASE[@]}" \
    || die "pacman ha fallado; revisa el mensaje de arriba." "pacman failed; see the message above."
  state_set_once PKGS_NEW "${fresh[*]:-}"
  if ((${#fresh[@]})); then ok "instalados: ${fresh[*]}" "installed: ${fresh[*]}"
  else ok "ya estaban todos" "all already present"; fi
}

step_services() {
  info "Servicios de libvirt" "libvirt services"
  local made=() mods=() s d
  # Mixing libvirtd with the per-driver daemons leaves two managers for the
  # same networks and VMs.
  for d in "${MODULAR_DAEMONS[@]}"; do
    if systemctl is-enabled --quiet "$d.socket" 2>/dev/null \
       || systemctl is-active --quiet "$d.service" 2>/dev/null; then
      mods+=("$d")
    fi
  done
  if ((${#mods[@]})); then
    warn "demonios modulares activos (${mods[*]}): paso a libvirtd, mezclarlos rompe las redes" \
         "modular daemons active (${mods[*]}): switching to libvirtd, mixing them breaks networking"
    for d in "${mods[@]}"; do
      for s in "$d.service" "$d.socket" "$d-ro.socket" "$d-admin.socket"; do
        sudo systemctl disable --now "$s" >/dev/null 2>&1 || true
      done
    done
    state_set_once MODULAR_WAS "${mods[*]}"
  fi
  for s in libvirtd.service virtlogd.socket; do
    if ! systemctl is-enabled --quiet "$s" 2>/dev/null; then
      sudo systemctl enable "$s" >/dev/null 2>&1 || true
      made+=("$s")
    fi
    sudo systemctl start "$s" >/dev/null 2>&1 || true
  done
  sudo systemctl restart virtlogd.service >/dev/null 2>&1 || true
  if systemctl is-enabled --quiet apparmor.service 2>/dev/null; then
    state_set_once AA_SVC_ENABLED_BY_US 0
  else
    sudo systemctl enable apparmor.service >/dev/null 2>&1 || true
    state_set_once AA_SVC_ENABLED_BY_US 1
  fi
  state_set_once SVC_NEW "${made[*]:-}"
  local i
  for i in 1 2 3 4 5; do virsh_ok && break; sleep 1; done
  virsh_ok || die "libvirtd no responde. Mira:  systemctl status libvirtd" \
                  "libvirtd does not answer. See:  systemctl status libvirtd"
  ok "libvirtd, virtlogd y apparmor.service activos" "libvirtd, virtlogd and apparmor.service enabled"
}

step_group() {
  info "Grupo libvirt" "libvirt group"
  if id -nG "$USER" | grep -w libvirt >/dev/null; then
    ok "ya eras miembro" "already a member"
    state_set_once GROUP_ADDED 0
  else
    sudo usermod -aG libvirt "$USER"
    state_set_once GROUP_ADDED 1
    warn "añadido al grupo: cierra sesión y vuelve a entrar para que se aplique" \
         "added to the group: log out and back in for it to apply"
    RELOGIN=1
  fi
}

# --- networks -----------------------------------------------------------------
# A fixed subnet clashes if the machine already uses it on its LAN, a VPN or
# another libvirt network, active or not.
subnet_in_use() {
  local c="$1" n
  ip -4 route show 2>/dev/null | grep -E "(^| )${c//./\\.}\\." >/dev/null && return 0
  ip -4 addr  show 2>/dev/null | grep -E "inet ${c//./\\.}\\."  >/dev/null && return 0
  while read -r n; do
    [[ -n "$n" && "$n" != "$NET_NAT" && "$n" != "$NET_FREE" ]] || continue
    [[ "$(subnet_of_network "$n")" == "$c" ]] && return 0
  done < <(list_nets)
  return 1
}

pick_subnets() {
  local c
  NAT_SUBNET="$(subnet_of_network "$NET_NAT")"
  FREE_SUBNET="$(subnet_of_network "$NET_FREE")"
  for c in "${CANDIDATE_SUBNETS[@]}"; do
    [[ -n "$NAT_SUBNET" && -n "$FREE_SUBNET" ]] && break
    [[ "$c" == "$NAT_SUBNET" || "$c" == "$FREE_SUBNET" ]] && continue
    subnet_in_use "$c" && continue
    if [[ -z "$NAT_SUBNET" ]]; then NAT_SUBNET="$c"; else FREE_SUBNET="$c"; fi
  done
  if [[ -z "$NAT_SUBNET" || -z "$FREE_SUBNET" ]]; then
    warn "quedan pocas subredes libres; uso las de por defecto" "few free subnets left; using the defaults"
    [[ -n "$NAT_SUBNET"  ]] || NAT_SUBNET="${CANDIDATE_SUBNETS[0]}"
    [[ -n "$FREE_SUBNET" ]] || FREE_SUBNET="${CANDIDATE_SUBNETS[1]}"
  fi
  BRIDGE_IP="${NAT_SUBNET}.1"
  FREE_IP="${FREE_SUBNET}.1"
}

# $1 name, $2 XML, $3 short description for the message
define_net() {
  local name="$1" xml="$2" what="$3" tmp
  if net_exists "$name"; then
    ok "red '$name' ya existía" "network '$name' already existed"
  else
    tmp="$(mktemp)"
    printf '%s\n' "$xml" > "$tmp"
    if ! sudo virsh net-define "$tmp" >/dev/null; then
      rm -f "$tmp"
      die "No he podido definir la red $name." "Could not define network $name."
    fi
    rm -f "$tmp"
    NETS_MADE+=("$name")
    ok "red '$name' creada ($what)" "network '$name' created ($what)"
  fi
  sudo virsh net-autostart "$name" >/dev/null 2>&1 || true
  sudo virsh net-start     "$name" >/dev/null 2>&1 || true
  if ! net_active "$name"; then
    warn "la red '$name' no arranca; mira el motivo con:  sudo virsh net-start $name" \
         "network '$name' will not start; see why with:  sudo virsh net-start $name"
  fi
}

dns_block() {
  local a
  printf '  <dns>\n'
  for a in "${DNS_FORWARDERS[@]}"; do printf "    <forwarder addr='%s'/>\n" "$a"; done
  printf '  </dns>'
}

# Is any running VM plugged into network $1?
net_in_use() {
  local vm
  while read -r vm; do
    [[ -n "$vm" ]] || continue
    if sudo env LC_ALL=C virsh domiflist "$vm" 2>/dev/null \
       | awk -v n="$1" '$2 == "network" && $3 == n {f = 1} END {exit !f}'; then
      return 0
    fi
  done < <(running_vms)
  return 1
}

# Networks made by earlier versions let dnsmasq forward to the host's
# resolvers. Adds the lab's own and, when no running VM depends on the
# network, restarts it so the change applies now.
ensure_dns() {
  local n="$1" tmp
  net_exists "$n" || return 0
  tmp="$(mktemp)"
  if sudo virsh net-dumpxml --inactive "$n" > "$tmp" 2>/dev/null \
     && ! grep "<forwarder addr=" "$tmp" >/dev/null; then
    if grep '<dns' "$tmp" >/dev/null; then
      warn "'$n' tiene su propia configuración DNS: no la toco" "'$n' has DNS settings of its own: left alone"
      rm -f "$tmp"; return 0
    fi
    BLOCK="$(dns_block)" awk '
      !d && /<ip[ >]/      { print ENVIRON["BLOCK"]; d = 1 }
      !d && /<\/network>/ { print ENVIRON["BLOCK"]; d = 1 }
      { print }' "$tmp" > "$tmp.new"
    if ! sudo virsh net-define "$tmp.new" >/dev/null 2>&1; then
      warn "no he podido darle DNS propio a '$n'" "could not give '$n' its own DNS"
      rm -f "$tmp" "$tmp.new"; return 0
    fi
    ok "'$n' resuelve con ${DNS_FORWARDERS[*]}, no con el DNS de tu equipo" \
       "'$n' resolves through ${DNS_FORWARDERS[*]}, not your machine's DNS"
  fi
  rm -f "$tmp" "$tmp.new"
  # A running network keeps its old settings until it restarts
  net_active "$n" || return 0
  sudo virsh net-dumpxml "$n" 2>/dev/null | grep "<forwarder addr=" >/dev/null && return 0
  if net_in_use "$n"; then
    warn "hay VMs encendidas en '$n': el DNS nuevo se aplica cuando las apagues y me relances" \
         "VMs are running on '$n': the new DNS applies once you shut them down and run me again"
    return 0
  fi
  sudo virsh net-destroy "$n" >/dev/null 2>&1 || true
  sudo virsh net-start   "$n" >/dev/null 2>&1 \
    || warn "la red '$n' no ha vuelto a arrancar:  sudo virsh net-start $n" \
            "network '$n' did not come back up:  sudo virsh net-start $n"
}

step_networks() {
  info "Redes del laboratorio" "Lab networks"
  pick_subnets
  NETS_MADE=()
  # libvirt's own 'default' network is left alone: vmguard filters every
  # virbr* interface, so it is covered too.
  define_net "$NET_NAT" "<network>
  <name>$NET_NAT</name>
  <forward mode='nat'><nat><port start='1024' end='65535'/></nat></forward>
  <bridge name='$BR_NAT' stp='on' delay='0'/>
$(dns_block)
  <ip address='$BRIDGE_IP' netmask='255.255.255.0'>
    <dhcp><range start='${NAT_SUBNET}.100' end='${NAT_SUBNET}.200'/></dhcp>
  </ip>
</network>" "$BR_NAT, ${NAT_SUBNET}.0/24"

  # Same as lab-nat but exempt from the allowlist; every other filter holds
  define_net "$NET_FREE" "<network>
  <name>$NET_FREE</name>
  <forward mode='nat'><nat><port start='1024' end='65535'/></nat></forward>
  <bridge name='$BR_FREE' stp='on' delay='0'/>
$(dns_block)
  <ip address='$FREE_IP' netmask='255.255.255.0'>
    <dhcp><range start='${FREE_SUBNET}.100' end='${FREE_SUBNET}.200'/></dhcp>
  </ip>
</network>" "$BR_FREE, ${FREE_SUBNET}.0/24"

  # Air gap: no <forward>, no <ip>. No NAT, no dnsmasq, no host address.
  define_net "$NET_ISO" "<network>
  <name>$NET_ISO</name>
  <bridge name='$BR_ISO' stp='on' delay='0'/>
</network>" "$(pick "$BR_ISO, sin IP ni DHCP" "$BR_ISO, no IP, no DHCP")"

  ensure_dns "$NET_NAT"
  ensure_dns "$NET_FREE"

  if sudo virsh net-dumpxml "$NET_ISO" 2>/dev/null | grep -E '<ip |<forward' >/dev/null; then
    warn "'$NET_ISO' tiene IP o salida: no es un air gap real. Bórrala y vuelve a lanzarme." \
         "'$NET_ISO' has an IP or a forward mode: not a real air gap. Delete it and run me again."
  fi

  state_set_once NETS_NEW "${NETS_MADE[*]:-}"
  state_set BR_NAT    "$BR_NAT"
  state_set BR_ISO    "$BR_ISO"
  state_set BR_FREE   "$BR_FREE"
  state_set BRIDGE_IP "$BRIDGE_IP"
  state_set FREE_IP   "$FREE_IP"
  state_set NAT_SUBNET "$NAT_SUBNET"
}

# Points VMs away from networks that no longer exist (or that are listed in
# $1) to their lab equivalent. Only the persistent definition changes; a
# running VM picks it up on its next start.
relink_vms() {
  local force=" ${1:-} " existing vm tmp n target changed
  virsh_ok || return 0
  existing=" $(list_nets | tr '\n' ' ') "
  while read -r vm; do
    [[ -n "$vm" ]] || continue
    tmp="$(mktemp)"
    if ! sudo virsh dumpxml --inactive --security-info "$vm" > "$tmp" 2>/dev/null; then
      rm -f "$tmp"; continue
    fi
    changed=0
    while read -r n; do
      [[ -n "$n" ]] || continue
      if [[ "$existing" == *" $n "* && "$force" != *" $n "* ]]; then continue; fi
      target="$(net_alias "$n")"
      [[ "$target" != "$n" ]] || continue
      sed -i "s|<source network='$(sed_escape "$n")'|<source network='$target'|g" "$tmp"
      changed=1
      ok "$vm: red '$n' → '$target'" "$vm: network '$n' -> '$target'"
    done < <(grep -o "<source network='[^']*'" "$tmp" | sed "s/^<source network='//; s/'\$//" | sort -u || true)
    if ((changed)); then
      sudo virsh define "$tmp" >/dev/null 2>&1 \
        || warn "no he podido actualizar '$vm'" "could not update '$vm'"
    fi
    rm -f "$tmp"
  done < <(list_vms)
  return 0
}

# Both editions installed at once: keep one set of networks, move the VMs.
cleanup_counterparts() {
  local others=() n
  for n in lab-libre lab-open; do
    if [[ "$n" != "$NET_FREE" ]] && net_exists "$n"; then others+=("$n"); fi
  done
  for n in lab-aislada lab-isolated; do
    if [[ "$n" != "$NET_ISO" ]] && net_exists "$n"; then others+=("$n"); fi
  done
  ((${#others[@]})) || return 0
  info "Redes duplicadas de la otra edición" "Duplicate networks from the other edition"
  relink_vms "${others[*]}"
  if [[ -n "$(running_vms)" ]]; then
    warn "hay VMs encendidas: no quito ${others[*]} hasta que las apagues y me relances" \
         "VMs are running: ${others[*]} stay until you shut them down and run me again"
    return 0
  fi
  for n in "${others[@]}"; do
    sudo virsh net-destroy  "$n" >/dev/null 2>&1 || true
    sudo virsh net-undefine "$n" >/dev/null 2>&1 || true
    ok "red '$n' eliminada" "network '$n' removed"
  done
}

# --- firewall -----------------------------------------------------------------
step_ufw() {
  info "UFW"
  if ufw_active; then state_set_once UFW_WAS_ACTIVE 1; else state_set_once UFW_WAS_ACTIVE 0; fi
  backup_file /etc/default/ufw
  # Outgoing is left as it is: a stricter policy of yours stays stricter.
  sudo ufw default deny incoming >/dev/null
  sudo ufw default deny routed   >/dev/null
  if sudo grep -q '^DEFAULT_FORWARD_POLICY=' /etc/default/ufw; then
    sudo sed -i 's/^DEFAULT_FORWARD_POLICY=.*/DEFAULT_FORWARD_POLICY="DROP"/' /etc/default/ufw
  fi
  systemctl is-enabled --quiet ufw.service 2>/dev/null \
    || sudo systemctl enable ufw.service >/dev/null 2>&1 || true
  sudo ufw --force enable >/dev/null

  # Start from a clean slate: rules from earlier runs or other scripts,
  # including ones tied to an outbound interface that no longer applies.
  ufw_purge_lab_rules
  if ((FOREIGN)); then
    ok "$FOREIGN reglas antiguas sobre virbr* retiradas (de otras versiones o a mano)" \
       "$FOREIGN old rules on virbr* removed (from other versions or added by hand)"
  fi

  local br gw
  for br in "$BR_NAT" "$BR_FREE"; do
    if [[ "$br" == "$BR_NAT" ]]; then gw="$BRIDGE_IP"; else gw="$FREE_IP"; fi
    # DHCP goes to broadcast, it cannot be narrowed by destination
    sudo ufw allow in on "$br" to any port 67 proto udp comment 'qemu-lab DHCP' >/dev/null
    sudo ufw allow in on "$br" to "$gw" port 53 proto udp comment 'qemu-lab DNS' >/dev/null
    sudo ufw allow in on "$br" to "$gw" port 53 proto tcp comment 'qemu-lab DNS' >/dev/null
    # UFW opens forwarding and vmguard decides. Not tied to one outbound
    # interface, so a laptop moving between wifi, cable or tethering keeps
    # working; vmguard is what keeps VMs off the LAN, the tailnet and IPv6.
    sudo ufw route allow in on "$br" comment 'qemu-lab egress' >/dev/null
  done
  state_set UFW_RULES 1
  ok "deny incoming / deny routed; DHCP y DNS solo hacia el bridge" \
     "deny incoming / deny routed; DHCP and DNS only towards the bridge"
}

# The ruleset. $1 is the MSS clamp for the Tailscale tunnel, or empty when
# this nftables cannot do it.
vmguard_rules() {
  local mss="$1"
  cat <<EOF
# vmguard - network containment for the lab VMs
# Generated by qemu-secure-lab $SCRIPT_VERSION. Rewritten on every run.
#
# Priority -10: evaluated before UFW and libvirt's own tables. A drop here is
# final; an accept does not exempt a packet from later rules.
#
# The vm_inet set holds the MACs allowed out on $NET_NAT, managed by vmnet.

table inet vmguard
delete table inet vmguard
table inet vmguard {

    # MACs allowed out. Empty means no $NET_NAT VM reaches the internet.
    set vm_inet {
        type ether_addr
    }

    # Not public internet: LAN, tailnet, zerotier, link-local, multicast
    set private_v4 {
        type ipv4_addr
        flags interval
        elements = {
            0.0.0.0/8,
            10.0.0.0/8,
            100.64.0.0/10,
            127.0.0.0/8,
            169.254.0.0/16,
            172.16.0.0/12,
            192.0.0.0/24,
            192.168.0.0/16,
            198.18.0.0/15,
            224.0.0.0/4,
            240.0.0.0/4
        }
    }

    # ------------------------------------------------------------ VM -> HOST
    chain vm_host {
        # The isolated bridge does not talk to the host at all
        iifname "$BR_ISO" counter drop

        # DHCP: broadcast destination, cannot be narrowed by IP
        udp dport 67 accept

        # The open network resolves freely: it already has outbound access
        iifname "$BR_FREE" udp dport 53 fib daddr type local accept
        iifname "$BR_FREE" tcp dport 53 fib daddr type local accept

        # Elsewhere DNS follows the allowlist. Otherwise a VM without access
        # could still leak data inside DNS names, since dnsmasq forwards them.
        ether saddr @vm_inet udp dport 53 fib daddr type local accept
        ether saddr @vm_inet tcp dport 53 fib daddr type local accept

        # Every other host service is out of reach, ICMP included
        counter drop
    }

    chain input {
        type filter hook input priority -10; policy accept;
        iifname "virbr*" jump vm_host
    }

    # ------------------------------------------------- VM -> REST OF THE WORLD
    chain vm_out {
        # Air gap: only between VMs on the isolated bridge
        iifname "$BR_ISO" oifname "$BR_ISO" accept
        iifname "$BR_ISO" counter drop

        # Multi-machine exercises within one bridge
        iifname "$BR_NAT" oifname "$BR_NAT" accept
        iifname "$BR_FREE" oifname "$BR_FREE" accept

        # Never from one VM bridge to another
        oifname "virbr*" counter drop

        # Tailscale. With an exit node, the host's default route goes through
        # tailscale0 and that is the VMs' only way out. They may take it
        # towards the public internet only: tailnet addresses (MagicDNS
        # included) fall under private_v4 below, and IPv6, the tailnet's
        # fd7a:115c:a1e0::/48 included, is cut altogether. The tunnel's MTU is
        # 1280: the MSS clamp keeps TCP from stalling on big packets.
${mss}

        # ZeroTier stays closed
        oifname "zt*" counter drop

        # The host's private ranges are off limits
        ip daddr @private_v4 counter drop

        # IPv6 cut entirely: the lab networks do not use it
        meta nfproto ipv6 counter drop

        # Outbound mail
        tcp dport { 25, 465, 587, 2525 } counter drop

        # Lateral movement: SMB, NetBIOS, RPC, RDP
        tcp dport { 135, 137, 138, 139, 445, 3389 } counter drop
        udp dport { 137, 138, 139, 445 } counter drop

        # Keeps the host's public IP off scanning blocklists
        ct state new limit rate over 100/second burst 200 packets counter drop

        # The open network goes out without a per-MAC grant
        iifname "$BR_FREE" accept

        # Everywhere else, outbound access depends on the allowlist
        ether saddr @vm_inet accept
        counter drop
    }

    # ---------------------------------------------------------- WORLD -> VM
    chain vm_in {
        # Replies to what the VM started itself
        ct state established,related accept
        # Nothing outside opens connections towards a VM
        counter drop
    }

    chain forward {
        type filter hook forward priority -10; policy accept;
        iifname "virbr*" jump vm_out
        oifname "virbr*" jump vm_in
    }
}
EOF
}

step_vmguard() {
  info "vmguard (contención de red de las VMs)" "vmguard (VM network containment)"
  local tmp mss
  mss='        oifname "tailscale*" tcp flags syn tcp option maxseg size set rt mtu'
  sudo mkdir -p /etc/nftables.d
  tmp="$(mktemp)"
  vmguard_rules "$mss" > "$tmp"
  if ! sudo nft -c -f "$tmp" >/dev/null 2>&1; then
    vmguard_rules "" > "$tmp"
    warn "este nftables no acepta el ajuste de MSS: vmguard sigue sin él" \
         "this nftables rejects the MSS clamp: vmguard carries on without it"
  fi
  sudo tee "$NFT_FILE" < "$tmp" > /dev/null
  rm -f "$tmp"

  # Loader: applies the ruleset and puts back the granted MACs, so grants
  # survive a host reboot.
  {
    printf '#!/usr/bin/env bash\n'
    printf '# Loads vmguard and restores the per-VM internet grants.\n'
    printf '# Generated by qemu-secure-lab %s\n' "$SCRIPT_VERSION"
    printf 'NFT_FILE=%q\nALLOW=%q\n' "$NFT_FILE" "$ALLOW_FILE"
    cat <<'EOF'
set -euo pipefail
/usr/bin/nft -f "$NFT_FILE"
if [[ -r "$ALLOW" ]]; then
  while read -r mac _ || [[ -n "${mac:-}" ]]; do
    [[ "$mac" =~ ^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$ ]] || continue
    /usr/bin/nft add element inet vmguard vm_inet "{ $mac }" 2>/dev/null || true
  done < "$ALLOW"
fi
EOF
  } | sudo tee "$LOADER" >/dev/null
  sudo chmod 755 "$LOADER"

  sudo tee /etc/systemd/system/vmguard.service > /dev/null <<EOF
[Unit]
Description=Network containment for the lab VMs (vmguard)
Documentation=file://$NFT_FILE
After=network-pre.target nftables.service ufw.service
Before=network.target libvirtd.service
Wants=network-pre.target

[Service]
Type=oneshot
ExecStart=$LOADER
ExecStop=/usr/bin/nft delete table inet vmguard
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

  sudo touch "$ALLOW_FILE"
  sudo chmod 600 "$ALLOW_FILE"
  sudo systemctl daemon-reload
  sudo systemctl enable  vmguard.service >/dev/null 2>&1 || true
  sudo systemctl restart vmguard.service || true
  sudo nft list table inet vmguard >/dev/null 2>&1 \
    || die "vmguard no ha cargado. Mira el error con:  sudo nft -f $NFT_FILE" \
           "vmguard failed to load. See the error with:  sudo nft -f $NFT_FILE"
  state_set VMGUARD 1
  ok "vmguard activo (sin permiso, ninguna VM de $NET_NAT sale a internet)" \
     "vmguard active (without a grant, no $NET_NAT VM reaches the internet)"
  ok "con un exit node de Tailscale, las VMs con salida van por él (solo a internet)" \
     "with a Tailscale exit node, VMs with access go through it (internet only)"
}

# --- vmnet helper -------------------------------------------------------------
step_helper() {
  info "Control de internet por VM ($HELPER)" "Per-VM internet control ($HELPER)"
  {
    printf '#!/usr/bin/env bash\n'
    cat <<EOF
# vmnet - grant or revoke internet access to a VM on $NET_NAT, at runtime.
# Generated by qemu-secure-lab $SCRIPT_VERSION
#
#   vmnet list          status of every VM
#   vmnet on  <vm>      grant access
#   vmnet off <vm>      revoke it (name resolution goes with it)
#   vmnet off-all       cut everyone off
#
# Grants are kept in $ALLOW_FILE and survive reboots.
EOF
    printf 'L=%q\nALLOW=%q\nNET_NAT=%q\nNET_ISO=%q\nNET_FREE=%q\n' \
      "$UI_LANG" "$ALLOW_FILE" "$NET_NAT" "$NET_ISO" "$NET_FREE"
    cat <<'EOF'
set -euo pipefail

t() { if [[ "$L" == es ]]; then printf '%s' "$1"; else printf '%s' "$2"; fi; }

iflist() {
  sudo env LC_ALL=C virsh domiflist "$1" 2>/dev/null \
    | awk 'tolower($NF) ~ /^([0-9a-f]{2}:){5}[0-9a-f]{2}$/'
}
macs_of() { iflist "$1" | awk '{print tolower($NF)}'; }
nets_of() { iflist "$1" | awk '$2 == "network" {print $3}'; }
vm_exists() { sudo virsh dominfo "$1" &>/dev/null; }
in_set() { sudo nft list set inet vmguard vm_inet 2>/dev/null | grep -i "$1" >/dev/null; }

case "${1:-}" in
  on)
    vm="${2:-}"; [[ -n "$vm" ]] || { echo "$(t 'uso' 'usage'): vmnet on <vm>"; exit 1; }
    vm_exists "$vm" || { echo "$(t "No existe la VM '$vm'. Prueba: sudo virsh list --all" "No such VM '$vm'. Try: sudo virsh list --all")"; exit 1; }
    macs="$(macs_of "$vm" || true)"
    [[ -n "$macs" ]] || { echo "$(t "'$vm' no tiene interfaz de red." "'$vm' has no network interface.")"; exit 1; }
    nets="$(nets_of "$vm" || true)"
    if grep -qx "$NET_ISO" <<<"$nets"; then
      echo "[!] $(t "'$vm' está en '$NET_ISO' (air gap): esa red no tiene salida, el permiso no hace nada." "'$vm' is on '$NET_ISO' (air gap): that network has no way out, the grant does nothing.")"
    elif grep -qx "$NET_FREE" <<<"$nets"; then
      echo "[!] $(t "'$vm' ya está en '$NET_FREE', que sale sin permiso." "'$vm' is already on '$NET_FREE', which gets out without a grant.")"
    elif ! grep -qx "$NET_NAT" <<<"$nets"; then
      echo "[!] $(t "'$vm' no está en '$NET_NAT': el permiso solo sirve en esa red. Cámbiala en virt-manager." "'$vm' is not on '$NET_NAT': grants only work there. Switch it in virt-manager.")"
    fi
    for m in $macs; do
      sudo nft add element inet vmguard vm_inet "{ $m }" 2>/dev/null || true
      grep -qi "^$m " "$ALLOW" 2>/dev/null || echo "$m $vm" | sudo tee -a "$ALLOW" >/dev/null
    done
    echo "[on]  $(t "'$vm' tiene internet" "'$vm' has internet access")"
    ;;
  off)
    vm="${2:-}"; [[ -n "$vm" ]] || { echo "$(t 'uso' 'usage'): vmnet off <vm>"; exit 1; }
    macs="$(macs_of "$vm" || true)"
    # The VM may be gone: look it up by name in the grants file
    [[ -n "$macs" ]] || macs="$(sudo awk -v v="$vm" '$2==v{print $1}' "$ALLOW" 2>/dev/null || true)"
    [[ -n "$macs" ]] || { echo "$(t "No encuentro MACs de '$vm'." "No MACs found for '$vm'.")"; exit 1; }
    for m in $macs; do
      sudo nft delete element inet vmguard vm_inet "{ $m }" 2>/dev/null || true
      sudo sed -i "/^$m /Id" "$ALLOW" 2>/dev/null || true
    done
    echo "[off] $(t "'$vm' ya no tiene internet" "'$vm' no longer has internet access")"
    ;;
  off-all)
    sudo nft flush set inet vmguard vm_inet 2>/dev/null || true
    sudo truncate -s 0 "$ALLOW" 2>/dev/null || true
    echo "[off] $(t 'ninguna VM tiene internet' 'no VM has internet access')"
    ;;
  list|status|"")
    printf '%-28s %-20s %s\n' "VM" "$(t RED NETWORK)" "INTERNET"
    printf '%-28s %-20s %s\n' "---------------------------" "-------------------" "--------"
    while read -r vm; do
      [[ -n "$vm" ]] || continue
      net="$(nets_of "$vm" | paste -sd, - || true)"
      st="$(t no no)"
      if grep -qx "$NET_FREE" < <(nets_of "$vm"); then
        st="$(t 'SÍ (red libre)' 'YES (open net)')"
      elif grep -qx "$NET_NAT" < <(nets_of "$vm"); then
        for m in $(macs_of "$vm" || true); do
          if in_set "$m"; then st="$(t SÍ YES)"; fi
        done
      fi
      printf '%-28s %-20s %s\n' "$vm" "${net:--}" "$st"
    done < <(sudo virsh list --all --name 2>/dev/null | sed '/^$/d')
    ;;
  *)
    echo "$(t 'uso' 'usage'): vmnet on|off <vm> | list | off-all"
    exit 1
    ;;
esac
EOF
  } | sudo tee "$HELPER" >/dev/null
  sudo chmod 755 "$HELPER"
  state_set HELPER_INSTALLED 1
  ok "vmnet list | vmnet on <vm> | vmnet off <vm>"
}

# --- storage ------------------------------------------------------------------
# libvirt refuses two pools on one directory, and virt-manager creates one
# just by browsing to a folder: look them up by path, not by name.
pool_at_path() {
  local path="$1" p t
  while read -r p; do
    [[ -n "$p" ]] || continue
    t="$(sudo virsh pool-dumpxml "$p" 2>/dev/null | sed -n 's:.*<path>\(.*\)</path>.*:\1:p' | head -1 || true)"
    if [[ "$t" == "$path" ]]; then echo "$p"; return 0; fi
  done < <(list_pools)
  return 0
}

add_pool() {
  local name="$1" path="$2" other
  other="$(pool_at_path "$path")"
  if [[ -n "$other" && "$other" != "$name" ]]; then
    ok "reutilizo el pool '$other', que ya apunta a $path" "reusing pool '$other', which already points at $path"
    sudo virsh pool-autostart "$other" >/dev/null 2>&1 || true
    sudo virsh pool-start     "$other" >/dev/null 2>&1 || true
    return 0
  fi
  if pool_exists "$name"; then
    ok "pool '$name' ya existía" "pool '$name' already existed"
  else
    sudo virsh pool-define-as "$name" dir --target "$path" >/dev/null
    POOLS_MADE+=("$name")
    ok "pool '$name' -> $path"
  fi
  sudo virsh pool-autostart "$name" >/dev/null 2>&1 || true
  sudo virsh pool-start     "$name" >/dev/null 2>&1 || true
}

# Target folder of a pool, empty if the pool does not exist
pool_path() {
  pool_exists "$1" || return 0
  sudo virsh pool-dumpxml "$1" 2>/dev/null | sed -n 's:.*<path>\(.*\)</path>.*:\1:p' | head -1 || true
}

# Pools some VM disk refers to by name, one per line
pools_in_use() {
  local vm
  while read -r vm; do
    [[ -n "$vm" ]] || continue
    sudo virsh dumpxml --inactive "$vm" 2>/dev/null </dev/null \
      | grep -o "<source pool='[^']*'" | sed "s/.*pool='//; s/'\$//" || true
  done < <(list_vms)
}

# virt-manager creates every new disk in the pool called 'default', whatever
# other pools exist: 'default' becomes the disk folder. The pool it replaces
# keeps its files; its path is recorded so its VM disks can move over and a
# soft removal can put it back. Fails if the pools could not be changed.
setup_default_pool() {
  local cur other used p
  cur="$(pool_path "$POOL_DEFAULT")"
  if [[ "$cur" != "$DISK_DIR" ]]; then
    other="$(pool_at_path "$DISK_DIR")"
    used=$'\n'"$(pools_in_use | sort -u)"$'\n'
    for p in "$POOL_DEFAULT" "$other"; do
      [[ -n "$p" ]] && pool_exists "$p" || continue
      if [[ "$used" == *$'\n'"$p"$'\n'* ]]; then
        warn "una VM usa un volumen del pool '$p' por su nombre: dejo los pools como están" \
             "a VM refers to a volume of pool '$p' by name: leaving the pools as they are"
        warn "    al crear una VM, elige el disco en $DISK_DIR a mano" \
             "    when creating a VM, pick the disk in $DISK_DIR by hand"
        [[ -n "$other" ]] || add_pool "$POOL_DISKS" "$DISK_DIR" || true
        return 1
      fi
    done
    if [[ -n "$cur" ]]; then
      state_set_once DEFAULT_POOL_ORIG "$cur"
      sudo virsh pool-destroy  "$POOL_DEFAULT" >/dev/null 2>&1 || true
      sudo virsh pool-undefine "$POOL_DEFAULT" >/dev/null 2>&1 || true
    fi
    if [[ -n "$other" ]]; then
      sudo virsh pool-destroy  "$other" >/dev/null 2>&1 || true
      sudo virsh pool-undefine "$other" >/dev/null 2>&1 || true
    fi
    if ! sudo virsh pool-define-as "$POOL_DEFAULT" dir --target "$DISK_DIR" >/dev/null 2>&1; then
      # Put back what was there
      if [[ -n "$cur" ]]; then
        sudo virsh pool-define-as "$POOL_DEFAULT" dir --target "$cur" >/dev/null 2>&1 || true
      fi
      if [[ -n "$other" ]]; then
        sudo virsh pool-define-as "$other" dir --target "$DISK_DIR" >/dev/null 2>&1 || true
      fi
      for p in "$POOL_DEFAULT" "$other"; do
        [[ -n "$p" ]] || continue
        sudo virsh pool-autostart "$p" >/dev/null 2>&1 || true
        sudo virsh pool-start     "$p" >/dev/null 2>&1 || true
      done
      warn "no he podido apuntar el pool '$POOL_DEFAULT' a $DISK_DIR: los pools siguen como estaban" \
           "could not point pool '$POOL_DEFAULT' at $DISK_DIR: the pools stay as they were"
      return 1
    fi
    if [[ -n "$other" ]]; then
      ok "pool '$other' retirado: '$POOL_DEFAULT' ocupa su carpeta" \
         "pool '$other' retired: '$POOL_DEFAULT' takes over its folder"
    fi
    if [[ -n "$cur" ]]; then
      ok "pool '$POOL_DEFAULT' ya no apunta a $cur (lo que hay ahí sigue en su sitio)" \
         "pool '$POOL_DEFAULT' no longer points at $cur (what is there stays put)"
    fi
  fi
  sudo virsh pool-autostart "$POOL_DEFAULT" >/dev/null 2>&1 || true
  sudo virsh pool-start     "$POOL_DEFAULT" >/dev/null 2>&1 || true
  ok "pool '$POOL_DEFAULT' -> $DISK_DIR: virt-manager crea ahí las VMs nuevas" \
     "pool '$POOL_DEFAULT' -> $DISK_DIR: virt-manager creates new VMs there"
  return 0
}

# A value escaped the way libvirt writes it inside an XML attribute
xml_attr() {
  printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' \
                         -e "s/'/\&apos;/g" -e 's/"/\&quot;/g'
}

# $1 file with libvirt XML, then pairs of old and new disk paths
xml_swap_paths() {
  local f="$1" xml o n
  shift
  xml="$(<"$f")"
  while (($# >= 2)); do
    o="file='$(xml_attr "$1")'"
    n="file='$(xml_attr "$2")'"
    xml="${xml//"$o"/"$n"}"
    shift 2
  done
  printf '%s\n' "$xml" > "$f"
}

# $1 file with libvirt XML, then the paths that must appear in it
xml_has_paths() {
  local f="$1"
  shift
  while (($#)); do
    grep -F -- "file='$(xml_attr "$1")'" "$f" >/dev/null || return 1
    shift
  done
}

# Every backing file under a disk image, one per line, absolute
bases_of() {
  local f="$1" line b
  while IFS= read -r line; do
    b="${line#backing file: }"
    if [[ "$b" == *" (actual path: "*")" ]]; then
      b="${b##* (actual path: }"
      b="${b%)}"
    fi
    [[ "$b" == /* ]] || b="$(dirname "$f")/$b"
    printf '%s\n' "$b"
  done < <(sudo qemu-img info -U --backing-chain "$f" 2>/dev/null </dev/null | grep '^backing file: ' || true)
}

has_external_snapshots() {
  local vm="$1" s
  while read -r s; do
    [[ -n "$s" ]] || continue
    if sudo virsh snapshot-dumpxml "$vm" "$s" 2>/dev/null </dev/null | grep "snapshot='external'" >/dev/null; then
      return 0
    fi
  done < <(sudo virsh snapshot-list --name "$vm" 2>/dev/null </dev/null | sed '/^$/d' || true)
  return 1
}

vm_is_up() {
  sudo env LC_ALL=C virsh domstate "$1" 2>/dev/null </dev/null \
    | grep -E '^(running|paused|in shutdown|pmsuspended)' >/dev/null
}

# $1 VM, then the destinations of the disks to put back where they were
undo_moves() {
  local vm="$1" src dest
  shift
  while (($# >= 2)); do
    src="$1"; dest="$2"; shift 2
    if sudo mv -n "$dest" "$src" </dev/null 2>/dev/null; then continue; fi
    bad "$vm: no he podido devolver $dest a $src: hazlo a mano antes de arrancarla" \
        "$vm: could not put $dest back at $src: do it by hand before starting it"
  done
}

# Disks created before 'default' moved are still in libvirt's own folder.
# Each VM's disks move into DISK_DIR together with its definition and its
# snapshots. Nothing is forced: a disk shared by several VMs, one with a
# backing file or serving as one, and VMs with external snapshots stay where
# they are, with a warning. Disks are moved, never copied nor deleted.
migrate_disks() {
  virsh_ok || return 0
  local orig d p vm dtype dev _tgt src dest b i s cur tmp need avail why moving=0
  local -a from=() vms=() pv=() pd=() ps=() todo=() busy=() stopped=() list=() pairs=() dests=() snaps=()
  local -A refs=() owner=() based=() isbase=() taken=() out=() skipvm=()

  orig="$(state_get DEFAULT_POOL_ORIG)"
  for d in "$LIBVIRT_IMAGES" "$orig"; do
    [[ -n "$d" && "$d" != "$DISK_DIR" ]] || continue
    for p in "${from[@]}"; do [[ "$p" != "$d" ]] || continue 2; done
    from+=("$d")
  done
  ((${#from[@]})) || return 0

  mapfile -t vms < <(list_vms)
  for vm in "${vms[@]}"; do
    [[ -n "$vm" ]] || continue
    while read -r dtype dev _tgt src; do
      [[ "$dtype" == "file" && -n "$src" && "$src" != "-" ]] || continue
      refs["$src"]=$(( ${refs["$src"]:-0} + 1 ))
      pv+=("$vm"); pd+=("$dev"); ps+=("$src")
    done < <(sudo env LC_ALL=C virsh domblklist --inactive --details "$vm" 2>/dev/null </dev/null \
             | awk 'NR > 2 && NF >= 4' || true)
  done

  for i in "${!ps[@]}"; do
    [[ "${pd[$i]}" == "disk" ]] || continue
    src="${ps[$i]}"
    for d in "${from[@]}"; do
      if [[ "$src" == "$d/"* && "${src#"$d/"}" != */* ]]; then owner["$src"]="${pv[$i]}"; fi
    done
  done
  ((${#owner[@]})) || return 0

  info "Discos de VMs fuera de $DISK_DIR" "VM disks outside $DISK_DIR"
  if ! command -v qemu-img >/dev/null; then
    warn "falta qemu-img: sin él no puedo mover los discos con seguridad" \
         "qemu-img is missing: without it the disks cannot be moved safely"
    return 0
  fi

  for src in "${!refs[@]}"; do
    sudo test -f "$src" || continue
    while IFS= read -r b; do
      [[ -n "$b" ]] || continue
      based["$src"]=1
      isbase["$b"]=1
    done < <(bases_of "$src")
  done

  while IFS= read -r vm; do
    [[ -n "$vm" ]] || continue
    if has_external_snapshots "$vm"; then
      skipvm["$vm"]=1
      warn "$vm: tiene snapshots externos; sus discos se quedan donde están" \
           "$vm: has external snapshots; its disks stay where they are"
    fi
  done < <(printf '%s\n' "${owner[@]}" | sort -u)

  while IFS= read -r src; do
    [[ -n "$src" ]] || continue
    vm="${owner[$src]}"
    [[ -z "${skipvm[$vm]:-}" ]] || continue
    if ! sudo test -f "$src" || sudo test -L "$src"; then continue; fi
    dest="$DISK_DIR/${src##*/}"
    why=""
    if (( ${refs[$src]} > 1 )); then
      why="$(pick "lo usa más de una VM" "more than one VM uses it")"
    elif [[ -n "${based[$src]:-}" ]]; then
      why="$(pick "depende de un disco base (backing file)" "it depends on a backing file")"
    elif [[ -n "${isbase[$src]:-}" ]]; then
      why="$(pick "es el disco base de otro" "it is the backing file of another disk")"
    elif sudo test -e "$dest" || [[ -n "${taken[$dest]:-}" ]]; then
      why="$(pick "ya hay un fichero con ese nombre en $DISK_DIR" "a file with that name already exists in $DISK_DIR")"
    fi
    if [[ -n "$why" ]]; then
      warn "$vm: $src se queda donde está: $why" "$vm: $src stays where it is: $why"
      continue
    fi
    taken["$dest"]=1
    out["$vm"]+="$src"$'\n'
  done < <(printf '%s\n' "${!owner[@]}" | sort)
  ((${#out[@]})) || return 0

  mapfile -t todo < <(printf '%s\n' "${!out[@]}" | sort)
  for vm in "${todo[@]}"; do
    if vm_is_up "$vm"; then busy+=("$vm"); fi
  done
  if ((${#busy[@]})); then
    warn "para mover sus discos hay que apagar estas VMs:" "these VMs must shut down to move their disks:"
    for vm in "${busy[@]}"; do printf '        - %s\n' "$vm"; done
    if ((ASSUME_YES)) || confirm "    ¿Las apago de forma ordenada? [s/N] " "    Shut them down cleanly? [y/N] "; then
      for vm in "${busy[@]}"; do
        sudo virsh resume   "$vm" >/dev/null 2>&1 </dev/null || true
        sudo virsh shutdown "$vm" >/dev/null 2>&1 </dev/null || true
      done
      say "    esperando a que se apaguen (hasta 3 minutos)..." \
          "    waiting for them to shut down (up to 3 minutes)..."
      for ((i = 0; i < 90; i++)); do
        moving=0
        for vm in "${busy[@]}"; do if vm_is_up "$vm"; then moving=1; fi; done
        ((moving)) || break
        sleep 2
      done
    fi
    for vm in "${busy[@]}"; do
      if vm_is_up "$vm"; then
        unset -v 'out[$vm]'
        warn "$vm: sigue encendida; sus discos se quedan donde están. Apágala y vuelve a lanzarme." \
             "$vm: still running; its disks stay where they are. Shut it down and run me again."
      else
        stopped+=("$vm")
        ok "$vm apagada" "$vm shut down"
      fi
    done
  fi
  ((${#out[@]})) || return 0

  backup_vms
  for vm in "${todo[@]}"; do
    [[ -n "${out[$vm]:-}" ]] || continue
    mapfile -t list < <(printf '%s' "${out[$vm]}" | sed '/^$/d')

    # Within one filesystem mv renames; across filesystems (or btrfs
    # subvolumes) it copies first, so the space must be there.
    need=0
    for src in "${list[@]}"; do
      if [[ "$(sudo stat -c %d "$(dirname "$src")")" != "$(stat -c %d "$DISK_DIR")" ]]; then
        need=$(( need + $(sudo du -B1 "$src" | cut -f1) ))
      fi
    done
    avail="$(df -B1 --output=avail "$DISK_DIR" | tail -1 | tr -d ' ')"
    if (( need > 0 && need + 1073741824 > avail )); then
      warn "$vm: no hay espacio libre en $DISK_DIR para sus discos; se quedan donde están" \
           "$vm: not enough free space in $DISK_DIR for its disks; they stay where they are"
      continue
    fi

    pairs=(); dests=()
    for src in "${list[@]}"; do
      dest="$DISK_DIR/${src##*/}"
      say "    $vm: moviendo $src ..." "    $vm: moving $src ..."
      if sudo mv -n "$src" "$dest" </dev/null && sudo test -f "$dest" && ! sudo test -e "$src"; then
        pairs+=("$src" "$dest"); dests+=("$dest")
      else
        bad "$vm: no he podido mover $src; la VM se queda como estaba" \
            "$vm: could not move $src; the VM stays as it was"
        if sudo test -e "$src" && sudo test -e "$dest"; then
          warn "    revisa $dest: puede ser una copia a medias" "    check $dest: it may be a partial copy"
        fi
        undo_moves "$vm" "${pairs[@]}"
        pairs=()
        break
      fi
    done
    ((${#pairs[@]})) || continue

    tmp="$(mktemp)"
    if sudo virsh dumpxml --inactive --security-info "$vm" > "$tmp" 2>/dev/null </dev/null \
       && xml_swap_paths "$tmp" "${pairs[@]}" \
       && xml_has_paths "$tmp" "${dests[@]}" \
       && sudo virsh define "$tmp" >/dev/null 2>&1 </dev/null; then
      ok "$vm: discos en $DISK_DIR" "$vm: disks in $DISK_DIR"
    else
      bad "$vm: no he podido actualizar su definición; devuelvo los discos a su sitio" \
          "$vm: could not update its definition; putting the disks back"
      undo_moves "$vm" "${pairs[@]}"
      rm -f "$tmp"
      continue
    fi

    # Snapshots keep a copy of the definition: reverting to one with the old
    # path would lose the disk.
    cur="$(sudo virsh snapshot-current --name "$vm" 2>/dev/null </dev/null || true)"
    mapfile -t snaps < <(sudo virsh snapshot-list --name --topological "$vm" 2>/dev/null </dev/null | sed '/^$/d' || true)
    for s in "${snaps[@]}"; do
      if sudo virsh snapshot-dumpxml --security-info "$vm" "$s" > "$tmp" 2>/dev/null </dev/null \
         && xml_swap_paths "$tmp" "${pairs[@]}" \
         && sudo virsh snapshot-create "$vm" --xmlfile "$tmp" --redefine >/dev/null 2>&1 </dev/null; then
        continue
      fi
      warn "$vm: no he podido actualizar el snapshot '$s'; volver a él apuntaría a la ruta antigua" \
           "$vm: could not update snapshot '$s'; reverting to it would point at the old path"
    done
    if [[ -n "$cur" ]]; then sudo virsh snapshot-current "$vm" "$cur" >/dev/null 2>&1 </dev/null || true; fi
    if ((${#snaps[@]})); then
      ok "$vm: ${#snaps[@]} snapshot(s) actualizados" "$vm: ${#snaps[@]} snapshot(s) updated"
    fi
    rm -f "$tmp"
  done
  sudo virsh pool-refresh "$POOL_DEFAULT" >/dev/null 2>&1 || true

  # What was running before goes back on, from wherever its disks are now
  for vm in "${stopped[@]}"; do
    if sudo virsh start "$vm" >/dev/null 2>&1 </dev/null; then
      ok "$vm arrancada de nuevo" "$vm started again"
    else
      warn "$vm no arranca. Mira el motivo con:  sudo virsh start '$vm'" \
           "$vm does not start. See why with:  sudo virsh start '$vm'"
    fi
  done
  return 0
}

step_pools() {
  info "Carpetas y pools de almacenamiento" "Storage folders and pools"
  POOLS_MADE=()
  mkdir -p "$ISO_DIR" "$DISK_DIR"
  chmod 700 "$VMS_ROOT"
  add_pool "$POOL_ISOS" "$ISO_DIR" || warn "no he podido preparar el pool de ISOs" "could not set up the ISO pool"
  if setup_default_pool; then
    migrate_disks || warn "no he podido revisar los discos fuera de $DISK_DIR" \
                          "could not check the disks outside $DISK_DIR"
  fi
  state_set_once POOLS_NEW "${POOLS_MADE[*]:-}"
}

# --- QEMU without root --------------------------------------------------------
# Left alone, libvirt runs system VMs as root. Arch ships the libvirt-qemu
# account but leaves the directives commented out.
step_deprivilege() {
  info "Quitando el root a QEMU" "Dropping root from QEMU"
  local QCONF=/etc/libvirt/qemu.conf QUSER QGROUP
  sudo test -f "$QCONF" || { warn "no existe $QCONF; me salto este paso" "$QCONF not found; skipping"; return 0; }

  # user = "root" is the same as never having dropped root
  if sudo grep -qE '^(user|group)[[:space:]]*=[[:space:]]*"?root"?[[:space:]]*$' "$QCONF"; then
    backup_file "$QCONF"
    sudo sed -i -E 's/^(user|group)([[:space:]]*=[[:space:]]*)"?root"?[[:space:]]*$/\1\2"libvirt-qemu"/' "$QCONF"
    state_set_once QCONF_MODIFIED 1
    ok "qemu.conf pedía root: corregido" "qemu.conf asked for root: fixed"
  fi
  if sudo grep -qE '^(user|group)[[:space:]]*=' "$QCONF"; then
    ok "user/group ya estaban activos en qemu.conf" "user/group were already active in qemu.conf"
  else
    backup_file "$QCONF"
    # Only the real directives: no indentation, no trailing comment
    sudo sed -i -E '/^#(user|group|dynamic_ownership)[[:space:]]*=[^#]*$/ s/^#//' "$QCONF"
    state_set_once QCONF_MODIFIED 1
  fi

  # Arch builds libvirt without its AppArmor driver: asking for it stops
  # every VM from booting. Confinement comes from our own profile instead.
  if sudo grep -qE '^[[:space:]]*security_driver[[:space:]]*=.*apparmor' "$QCONF"; then
    backup_file "$QCONF"
    sudo sed -i -E 's/^([[:space:]]*security_driver[[:space:]]*=.*apparmor.*)$/#\1/' "$QCONF"
    state_set_once QCONF_MODIFIED 1
    ok "security_driver = apparmor desactivado (libvirt de Arch no lo soporta)" \
       "security_driver = apparmor disabled (Arch's libvirt does not support it)"
  fi

  # Filters which syscalls QEMU may make to the host kernel
  if ! sudo grep -qE '^seccomp_sandbox[[:space:]]*=[[:space:]]*1' "$QCONF"; then
    backup_file "$QCONF"
    sudo sed -i -E '/^seccomp_sandbox[[:space:]]*=/d' "$QCONF"
    echo 'seccomp_sandbox = 1' | sudo tee -a "$QCONF" >/dev/null
    state_set_once QCONF_MODIFIED 1
    ok "seccomp_sandbox activado" "seccomp_sandbox enabled"
  fi

  QUSER="$(sudo grep -E '^user[[:space:]]*=' "$QCONF" | head -1 \
           | sed -E 's/^user[[:space:]]*=[[:space:]]*"?([^"[:space:]]*)"?.*/\1/' || true)"
  QGROUP="$(sudo grep -E '^group[[:space:]]*=' "$QCONF" | head -1 \
           | sed -E 's/^group[[:space:]]*=[[:space:]]*"?([^"[:space:]]*)"?.*/\1/' || true)"
  if [[ -z "$QUSER" || -z "$QGROUP" ]] || ! id -u "$QUSER" &>/dev/null; then
    warn "no hay user/group válidos en $QCONF. Descoméntalos a mano." \
         "no valid user/group in $QCONF. Uncomment them by hand."
    return 0
  fi
  state_set QEMU_USER  "$QUSER"
  state_set QEMU_GROUP "$QGROUP"

  # Traverse only (--x, no listing) on the way in; real access only to the
  # disk and ISO folders.
  if command -v setfacl >/dev/null; then
    sudo setfacl    -m "u:${QUSER}:--x" "$HOME"                    2>/dev/null || true
    sudo setfacl    -m "u:${QUSER}:--x" "$VMS_ROOT"                2>/dev/null || true
    sudo setfacl -R -m "u:${QUSER}:rwx" "$ISO_DIR" "$DISK_DIR"     2>/dev/null || true
    sudo setfacl -R -d -m "u:${QUSER}:rwx" "$ISO_DIR" "$DISK_DIR"  2>/dev/null || true
    state_set ACL_APPLIED 1
    ok "ACLs: '$QUSER' solo ve tus discos e ISOs, nada más de tu HOME" \
       "ACLs: '$QUSER' sees only your disks and ISOs, nothing else in HOME"
  else
    warn "falta setfacl: sin ACLs las VMs no podrán abrir sus discos" \
         "setfacl missing: without ACLs the VMs cannot open their disks"
  fi

  if sudo systemctl restart libvirtd.service && systemctl is-active --quiet libvirtd.service; then
    ok "QEMU correrá como $QUSER:$QGROUP (ya no root)" "QEMU will run as $QUSER:$QGROUP (no longer root)"
    state_set QEMU_USER_HARDENED 1
  else
    warn "libvirtd no arranca así: devuelvo qemu.conf a como estaba" \
         "libvirtd will not start like this: putting qemu.conf back"
    restore_file "$QCONF"
    sudo systemctl restart libvirtd.service || true
    state_set QEMU_USER_HARDENED 0
  fi
  local i
  for i in 1 2 3 4 5; do virsh_ok && break; sleep 1; done
}

# --- AppArmor on the kernel command line --------------------------------------
sdboot_loader_dir() {
  local d
  for d in /boot /efi /boot/efi; do
    if sudo find "$d/loader/entries" -maxdepth 1 -name '*.conf' 2>/dev/null | grep . >/dev/null; then
      echo "$d/loader"; return 0
    fi
  done
  return 0
}

# /boot is often the ESP mounted with umask 0077: without sudo every test
# fails and detection falls through to "unknown".
detect_bootloader() {
  if sudo test -f /boot/grub/grub.cfg && command -v grub-mkconfig >/dev/null; then
    echo grub
  elif [[ -n "$(sdboot_loader_dir)" ]] && command -v bootctl >/dev/null; then
    echo systemd-boot
  elif sudo test -f /etc/kernel/cmdline && command -v mkinitcpio >/dev/null; then
    echo uki
  else
    echo unknown
  fi
}

build_lsm() {
  local base
  if grep -qE '(^| )lsm=' /proc/cmdline; then
    base="$(tr ' ' '\n' < /proc/cmdline | grep '^lsm=' | head -1 | cut -d= -f2- || true)"
  else
    base="$(cat /sys/kernel/security/lsm 2>/dev/null || echo 'landlock,lockdown,yama,integrity,bpf')"
  fi
  if [[ ",$base," == *,apparmor,* ]]; then
    printf '%s' "$base"
  elif [[ ",$base," == *,bpf,* ]]; then
    printf '%s' "${base/bpf/apparmor,bpf}"
  else
    printf '%s,apparmor' "$base"
  fi
}

cmdline_grub() {
  local lsm_str="$1" line val newline
  backup_file /etc/default/grub
  line="$(grep -E '^GRUB_CMDLINE_LINUX_DEFAULT=' /etc/default/grub | head -1 || true)"
  if [[ -z "$line" ]]; then
    printf 'GRUB_CMDLINE_LINUX_DEFAULT="lsm=%s"\n' "$lsm_str" | sudo tee -a /etc/default/grub >/dev/null
    state_set_once GRUB_CMDLINE_ORIG ""
  else
    state_set_once GRUB_CMDLINE_ORIG "$line"
    val="${line#GRUB_CMDLINE_LINUX_DEFAULT=}"
    val="${val%\"}"; val="${val#\"}"
    val="$(printf '%s' "$val" | sed -E 's/(^| )lsm=[^ ]*//g' | tr -s ' ' | sed -E 's/^ | $//g')"
    newline="GRUB_CMDLINE_LINUX_DEFAULT=\"${val:+$val }lsm=$lsm_str\""
    awk -v new="$newline" '
      /^GRUB_CMDLINE_LINUX_DEFAULT=/ && !d { print new; d=1; next } { print }
    ' /etc/default/grub | sudo tee /etc/default/grub.lab >/dev/null
    sudo mv /etc/default/grub.lab /etc/default/grub
  fi
  state_set GRUB_MODIFIED 1
  sudo grub-mkconfig -o /boot/grub/grub.cfg >/dev/null 2>&1 \
    || die "grub-mkconfig ha fallado. Revisa /etc/default/grub" "grub-mkconfig failed. Check /etc/default/grub"
  ok "GRUB actualizado con lsm=$lsm_str" "GRUB updated with lsm=$lsm_str"
}

cmdline_sdboot() {
  local lsm_str="$1" dir f
  dir="$(sdboot_loader_dir)"
  ensure_dirs
  sudo test -f "$BACKUP_DIR/loader-entries.tar" \
    || sudo tar -cf "$BACKUP_DIR/loader-entries.tar" -C "$dir" entries
  while read -r f; do
    [[ -n "$f" ]] || continue
    sudo sed -i -E "/^options /{s/(^| )lsm=[^ ]*//g; s/\$/ lsm=$lsm_str/}" "$f"
  done < <(sudo find "$dir/entries" -maxdepth 1 -name '*.conf' 2>/dev/null)
  state_set_once SDBOOT_DIR "$dir"
  state_set SDBOOT_MODIFIED 1
  ok "entradas de systemd-boot actualizadas con lsm=$lsm_str" "systemd-boot entries updated with lsm=$lsm_str"
}

cmdline_uki() {
  local lsm_str="$1"
  backup_file /etc/kernel/cmdline
  sudo sed -i -E "s/(^| )lsm=[^ ]*//g; s/\$/ lsm=$lsm_str/" /etc/kernel/cmdline
  state_set UKI_MODIFIED 1
  sudo mkinitcpio -P >/dev/null 2>&1 || warn "mkinitcpio ha fallado; regenera la UKI a mano" "mkinitcpio failed; rebuild the UKI by hand"
  ok "/etc/kernel/cmdline actualizado con lsm=$lsm_str" "/etc/kernel/cmdline updated with lsm=$lsm_str"
}

step_apparmor_kernel() {
  info "Preparando AppArmor en la línea de kernel" "Preparing AppArmor on the kernel command line"
  local lsm_str loader prev_boot
  # Already asked for it and rebooted, yet it is not active: the boot entry
  # used is not the one that was edited. Repeating would loop forever.
  prev_boot="$(state_get LSM_BOOT_ID)"
  if [[ -n "$prev_boot" && "$prev_boot" != "$(cat /proc/sys/kernel/random/boot_id)" ]] \
     && ! grep -q 'apparmor' /proc/cmdline; then
    warn "ya reiniciaste, pero el kernel arrancó sin lsm=...apparmor." \
         "you already rebooted, but the kernel booted without lsm=...apparmor."
    warn "¿Arrancaste otra entrada u otro kernel? Tu línea actual:" \
         "Did you boot another entry or kernel? Your current line:"
    sed 's/^/        /' /proc/cmdline
  fi
  lsm_str="$(build_lsm)"
  loader="$(detect_bootloader)"
  state_set BOOTLOADER "$loader"
  case "$loader" in
    grub)         cmdline_grub   "$lsm_str" ;;
    systemd-boot) cmdline_sdboot "$lsm_str" ;;
    uki)          cmdline_uki    "$lsm_str" ;;
    *) warn "no reconozco el gestor de arranque; añade esto a mano: lsm=$lsm_str" \
            "bootloader not recognised; add this by hand: lsm=$lsm_str" ;;
  esac
  state_set LSM_WANTED "$lsm_str"
  state_set LSM_BOOT_ID "$(cat /proc/sys/kernel/random/boot_id)"
}

# --- QEMU AppArmor profile ----------------------------------------------------
# AppArmor confines by executable path, so one profile on the QEMU binary
# covers every VM without libvirt's help. Arch builds libvirt without
# virt-aa-helper, so there is no per-VM confinement: the profile shields the
# host from the VMs, not the VMs from each other.
rules_3d() {
  cat <<'BLOCK3D'
  # >>> 3D acceleration: begin
  # Gives QEMU write access to the host GPU render node: an escape from the
  # guest into QEMU would reach the kernel graphics driver.
  /dev/dri/ r,
  /dev/dri/** rw,
  /sys/class/drm/ r,
  /sys/devices/**/drm/** r,
  /sys/devices/pci[0-9]*/** r,
  /usr/share/libdrm/** r,
  /usr/share/drirc.d/ r,
  /usr/share/drirc.d/** r,
  /usr/share/glvnd/ r,
  /usr/share/glvnd/** r,
  /etc/drirc r,
  # <<< 3D acceleration: end
BLOCK3D
}

# $1 flags, $2 = 1 with the 3D rules
profile_body() {
  cat <<PROFILE
# AppArmor profile shared by every lab VM.
# Generated by qemu-secure-lab ${SCRIPT_VERSION}. Rewritten when the template
# changes: put rules of your own in ${QEMU_PROFILE_LOCAL}
# qsl-profile-rev: ${PROFILE_REV}
#
# What it blocks (or would block, in complain mode):
#   sudo journalctl -k --since '-2 hours' | grep -E 'apparmor="(DENIED|ALLOWED)"' | grep qemu-lab

#include <tunables/global>

profile qemu-lab-qemu ${QEMU_BIN} flags=($1) {
  #include <abstractions/base>

  capability chown,
  capability dac_override,
  capability dac_read_search,
  capability fowner,
  capability fsetid,
  capability ipc_lock,
  capability kill,
  capability mknod,
  capability net_bind_service,
  capability net_raw,
  capability setgid,
  capability setuid,
  capability sys_chroot,
  capability sys_resource,

  network inet stream,
  network inet dgram,
  network inet6 stream,
  network inet6 dgram,
  network netlink raw,
  network unix stream,
  network unix dgram,

  deny ptrace (read, trace) peer=unconfined,

  ${QEMU_BIN} mr,
  /usr/{lib,lib64}/qemu/** mr,
  /usr/share/qemu/** r,
  /usr/share/seabios/** r,
  # QEMU locks the UEFI firmware even though it only reads it (k): without
  # it every UEFI VM, Windows 11 included, fails with "Failed to lock byte"
  /usr/share/edk2*/** rk,
  /usr/share/OVMF/** rk,
  /usr/share/swtpm/** r,

  /dev/kvm rw,
  /dev/net/tun rw,
  /dev/vhost-net rw,
  /dev/vhost-vsock rw,
  /dev/rtc0 r,
  /dev/hpet r,
  /dev/urandom r,
  /dev/random r,
  /dev/null rw,
  /dev/zero rw,
  /dev/ptmx rw,
  /dev/pts/* rw,
  /dev/vfio/** rw,

  # USB passthrough: libvirt hands the device node over, but QEMU still
  # has to enumerate and open it.
  /dev/ r,
  /dev/bus/ r,
  /dev/bus/usb/ r,
  /dev/bus/usb/** rw,
  /sys/bus/ r,
  /sys/bus/usb/devices/ r,
  /sys/class/ r,
  /sys/devices/**/usb*/** r,

  /var/lib/libvirt/qemu/** rwk,
  /var/lib/libvirt/images/** rwk,
  /var/lib/swtpm-localca/** r,
  /var/cache/libvirt/qemu/** rwk,
  /var/log/libvirt/qemu/** w,
  /var/run/libvirt/** rw,
  /run/libvirt/** rw,

  /proc/sys/vm/overcommit_memory r,
  /proc/sys/vm/max_map_count r,
  /proc/sys/kernel/yama/ptrace_scope r,
  /sys/devices/system/cpu/** r,
  /sys/devices/system/node/ r,
  /sys/devices/system/node/** r,
  /sys/module/kvm*/** r,
  /sys/module/vhost/parameters/** r,
  /sys/firmware/acpi/** r,
  /etc/libnl/classid r,
  /etc/sasl2/qemu.conf r,
  owner @{PROC}/@{pid}/status r,
  owner @{PROC}/@{pid}/task/*/comm rw,

  # The only places in your home QEMU can reach: the disk folder (any file,
  # backing files and subfolders included) and the ISO folder, read-only.
  # k is the lock permission: QEMU locks the CD-ROM too, even read-only.
  owner "${DISK_DIR}/**" rwk,
  owner "${ISO_DIR}/**" rk,

  include if exists <local/${QEMU_PROFILE_NAME}>
PROFILE
  if [[ "$2" == "1" ]]; then echo; rules_3d; fi
  echo "}"
}

# $1 complain|enforce, $2 = 1 with the 3D rules
write_profile() {
  local flags="attach_disconnected"
  if [[ "$1" == "complain" ]]; then flags+=",complain"; fi
  QEMU_BIN="$(detect_qemu_bin)" || die "no encuentro qemu-system-x86_64" "qemu-system-x86_64 not found"
  profile_body "$flags" "$2" | sudo tee "$QEMU_PROFILE_PATH" >/dev/null
  if ! sudo test -f "$QEMU_PROFILE_LOCAL"; then
    sudo mkdir -p "$(dirname "$QEMU_PROFILE_LOCAL")"
    printf '# Your own rules for the qemu-lab profile. This file is never rewritten.\n# Tus propias reglas para el perfil qemu-lab. Este fichero no se reescribe.\n' \
      | sudo tee "$QEMU_PROFILE_LOCAL" >/dev/null
  fi
}

# Rewrites the profile; if the new one does not load, the old one comes back.
# $1 complain|enforce, $2 = 1 with the 3D rules
apply_profile() {
  local tmp=""
  if sudo test -f "$QEMU_PROFILE_PATH"; then
    tmp="$(mktemp)"
    sudo cat "$QEMU_PROFILE_PATH" > "$tmp"
  fi
  write_profile "$1" "$2"
  if ! sudo apparmor_parser -r "$QEMU_PROFILE_PATH" >/dev/null; then
    if [[ -n "$tmp" ]]; then
      sudo cp "$tmp" "$QEMU_PROFILE_PATH"
      sudo apparmor_parser -r "$QEMU_PROFILE_PATH" >/dev/null 2>&1 || true
      rm -f "$tmp"
    fi
    die "el perfil no carga; he dejado el anterior. Revisa $QEMU_PROFILE_LOCAL" \
        "the profile will not load; the previous one is back. Check $QEMU_PROFILE_LOCAL"
  fi
  [[ -z "$tmp" ]] || rm -f "$tmp"
  state_set QEMU_PROFILE_INSTALLED 1
  state_set GRAPHICS_3D "$2"
  if [[ "$1" == "complain" ]]; then state_set QEMU_PROFILE_ENFORCED 0; else state_set QEMU_PROFILE_ENFORCED 1; fi
}

# What the kernel has loaded wins; the file is only the fallback.
profile_in_complain() {
  if sudo test -r /sys/kernel/security/apparmor/profiles; then
    sudo grep -qE '^qemu-lab-qemu \(complain\)' /sys/kernel/security/apparmor/profiles && return 0
    sudo grep -qE '^qemu-lab-qemu \(enforce\)'  /sys/kernel/security/apparmor/profiles && return 1
  fi
  sudo grep -qE 'flags=\(attach_disconnected,complain\)' "$QEMU_PROFILE_PATH" 2>/dev/null
}

# Either edition's marker counts
has_3d() {
  sudo grep -qE '>>> (3D acceleration: begin|aceleracion 3D: inicio)' "$QEMU_PROFILE_PATH" 2>/dev/null
}

current_mode() { if profile_in_complain; then echo complain; else echo enforce; fi; }

# Marks how far back the log review looks. Unbounded, it drags in entries
# from earlier versions of the profile that are already fixed.
stamp_complain() { state_set AA_SINCE "$(date '+%Y-%m-%d %H:%M:%S')"; }

# In complain mode AppArmor logs ALLOWED, not DENIED; both are matched.
log_entries() {
  local since
  since="$(state_get AA_SINCE)"
  [[ -n "$since" ]] || since="-2 days"
  # QEMU reads /proc/<pid>/cmdline of whoever stops it, only to name it in
  # its log. Harmless, and it stays denied: not worth holding enforce back.
  sudo journalctl -k --since "$since" 2>/dev/null \
    | grep -E 'apparmor="(DENIED|ALLOWED)"' | grep -i 'qemu-lab' \
    | grep -vE 'name="/proc/[0-9]+/cmdline"' || true
}

# Without a VM started since complain mode began, an empty log proves nothing
# A start that failed also writes to the log, so a newer log is not enough:
# the last start of the VM must not have ended in "reason=failed".
vm_started_since() {
  local since f last
  since="$(state_get AA_SINCE)"
  [[ -n "$since" ]] || return 0
  while IFS= read -r f; do
    [[ -n "$f" ]] || continue
    last="$(sudo grep -E ': (starting up|shutting down)' "$f" 2>/dev/null | tail -1 || true)"
    [[ -n "$last" && "$last" != *"reason=failed"* ]] && return 0
  done < <(sudo find /var/log/libvirt/qemu -maxdepth 1 -name '*.log' -newermt "$since" 2>/dev/null || true)
  return 1
}

ensure_profile() {
  PROFILE_JUST_COMPLAINED=0
  local rev mode with3d=0 force
  if ! sudo test -f "$QEMU_PROFILE_PATH"; then
    info "Perfil AppArmor de QEMU (modo registro)" "QEMU AppArmor profile (complain mode)"
    apply_profile complain 0
    stamp_complain
    PROFILE_JUST_COMPLAINED=1
    state_set PROFILE_FORCE_COMPLAIN 0
    ok "perfil cargado en modo REGISTRO (apunta lo que bloquearía, aún no bloquea)" \
       "profile loaded in COMPLAIN mode (logs what it would block, blocks nothing yet)"
    return 0
  fi
  force="$(state_get PROFILE_FORCE_COMPLAIN)"
  rev="$(sudo sed -n 's/^# qsl-profile-rev: *//p' "$QEMU_PROFILE_PATH" 2>/dev/null | head -1 || true)"
  if [[ "$rev" == "$PROFILE_REV" && "$force" != "1" ]]; then
    sudo apparmor_parser -r "$QEMU_PROFILE_PATH" >/dev/null 2>&1 || true
    return 0
  fi
  if has_3d; then with3d=1; fi
  if [[ "$force" == "1" ]]; then mode=complain; else mode="$(current_mode)"; fi
  info "Actualizando el perfil AppArmor de QEMU" "Updating the QEMU AppArmor profile"
  # Earlier versions told you to add rules at the end of the profile itself
  ensure_dirs
  sudo cp -a "$QEMU_PROFILE_PATH" "$BACKUP_DIR/profile-before-$SCRIPT_VERSION"
  apply_profile "$mode" "$with3d"
  if [[ "$mode" == "complain" ]]; then
    stamp_complain
    PROFILE_JUST_COMPLAINED=1
    ok "perfil nuevo en modo registro" "new profile in complain mode"
  else
    ok "perfil nuevo, sigue bloqueando" "new profile, still enforcing"
  fi
  if ((with3d)); then warn "se conservan las reglas 3D que tenías" "the 3D rules you had are kept"; fi
  say "      el anterior está en $BACKUP_DIR/profile-before-$SCRIPT_VERSION" \
      "      the previous one is in $BACKUP_DIR/profile-before-$SCRIPT_VERSION"
  say "      si le habías añadido reglas, pásalas a $QEMU_PROFILE_LOCAL" \
      "      if you had added rules to it, move them to $QEMU_PROFILE_LOCAL"
  state_set PROFILE_FORCE_COMPLAIN 0
}

no_profile() { die "No hay perfil instalado. Lanza primero:  $SELF" "No profile installed. Run first:  $SELF"; }

switch_to_enforce() {
  sudo test -f "$QEMU_PROFILE_PATH" || no_profile
  if ! profile_in_complain; then ok "el perfil ya estaba bloqueando" "the profile was already enforcing"; return 0; fi
  local w=0; if has_3d; then w=1; fi
  apply_profile enforce "$w"
  ok "perfil de QEMU BLOQUEANDO" "QEMU profile now ENFORCING"
}

switch_to_complain() {
  sudo test -f "$QEMU_PROFILE_PATH" || no_profile
  if profile_in_complain; then ok "el perfil ya estaba en modo registro" "the profile was already in complain mode"; return 0; fi
  local w=0; if has_3d; then w=1; fi
  apply_profile complain "$w"
  stamp_complain
  ok "perfil en modo REGISTRO (apunta, no bloquea)" "profile back in COMPLAIN mode (logging, not blocking)"
}

enable_3d() {
  sudo test -f "$QEMU_PROFILE_PATH" || no_profile
  if has_3d; then ok "las reglas 3D ya estaban puestas" "the 3D rules were already in place"; return 0; fi
  apply_profile "$(current_mode)" 1
  ok "reglas de aceleración 3D añadidas al perfil" "3D acceleration rules added to the profile"
  echo
  warn "esto abre el nodo de render de tu GPU al proceso QEMU." "this opens your GPU render node to the QEMU process."
  warn "quítalo con:  $SELF no3d" "remove it with:  $SELF no3d"
  echo
  say "  Falta la parte de la VM: en virt-manager, con la máquina apagada," \
      "  The VM side is still missing: in virt-manager, with the machine off,"
  say "  Pantalla Spice -> OpenGL marcado y Tipo de escucha en 'Ninguno'," \
      "  Spice Display -> OpenGL ticked and Listen type set to 'None',"
  say "  y en Vídeo Virtio -> Aceleración 3D marcada." \
      "  and Video Virtio -> 3D acceleration ticked."
}

disable_3d() {
  sudo test -f "$QEMU_PROFILE_PATH" || no_profile
  if ! has_3d; then ok "las reglas 3D no estaban puestas" "the 3D rules were not in place"; return 0; fi
  apply_profile "$(current_mode)" 0
  ok "reglas 3D quitadas; el nodo de render vuelve a estar fuera de alcance" \
     "3D rules removed; the render node is out of reach again"
  warn "quita también OpenGL de la pantalla SPICE o la VM no arrancará" \
       "turn OpenGL off on the SPICE display too, or the VM will not start"
}

# --- checking the VMs ---------------------------------------------------------
# $1 path, $2 device (disk, cdrom, floppy...)
path_allowed() {
  local p="$1" dev="$2"
  case "$p" in
    /var/lib/libvirt/images/*|/var/lib/libvirt/qemu/*) return 0 ;;
    "$DISK_DIR"/*) return 0 ;;
    "$ISO_DIR"/*) [[ "$dev" == "cdrom" || "$dev" == "floppy" ]] && return 0 ;;
  esac
  return 1
}

# Anything that lets a VM around the isolation, VM by VM
audit_vms() {
  virsh_ok || return 0
  local vm _if type src _model _mac dtype dev _tgt dsrc br issues=0 vms
  local lab=" $NET_NAT $NET_FREE $NET_ISO "
  vms="$(list_vms)"
  [[ -n "$vms" ]] || return 0
  info "Revisando tus VMs" "Checking your VMs"
  while read -r vm; do
    [[ -n "$vm" ]] || continue
    while read -r _if type src _model _mac; do
      case "$type" in
        network)
          [[ "$lab" == *" $src "* ]] && continue
          br="$(bridge_of_net "$src")"
          if ! net_exists "$src"; then
            warn "$vm: usa la red '$src', que no existe: no arrancará. Pásala a $NET_FREE o $NET_NAT en virt-manager." \
                 "$vm: uses network '$src', which does not exist: it will not boot. Move it to $NET_FREE or $NET_NAT in virt-manager."
          elif [[ "$br" == virbr* ]]; then
            warn "$vm: está en la red '$src'. vmguard la filtra, pero no tiene salida. Pásala a $NET_FREE o $NET_NAT en virt-manager." \
                 "$vm: on network '$src'. vmguard filters it, but it has no way out. Move it to $NET_FREE or $NET_NAT in virt-manager."
          else
            bad "$vm: red '$src' (bridge ${br:-?}) FUERA de vmguard: sin filtrar" \
                "$vm: network '$src' (bridge ${br:-?}) OUTSIDE vmguard: unfiltered"
          fi
          issues=$((issues + 1)) ;;
        bridge)
          bad "$vm: conectada directa al bridge '$src' del host: se salta vmguard y ve tu LAN" \
              "$vm: attached straight to host bridge '$src': it bypasses vmguard and sees your LAN"
          issues=$((issues + 1)) ;;
        direct)
          bad "$vm: macvtap sobre '$src': se salta vmguard y ve tu LAN" \
              "$vm: macvtap on '$src': it bypasses vmguard and sees your LAN"
          issues=$((issues + 1)) ;;
        user)
          bad "$vm: red de usuario (SLIRP/passt): sale como el propio QEMU y vmguard no la ve" \
              "$vm: user-mode networking (SLIRP/passt): traffic leaves as QEMU itself and vmguard never sees it"
          issues=$((issues + 1)) ;;
      esac
    done < <(sudo env LC_ALL=C virsh domiflist "$vm" 2>/dev/null \
             | awk 'tolower($NF) ~ /^([0-9a-f]{2}:){5}[0-9a-f]{2}$/' || true)

    while read -r dtype dev _tgt dsrc; do
      [[ -n "$dsrc" && "$dsrc" != "-" ]] || continue
      if [[ "$dtype" != "file" ]]; then
        warn "$vm: disco de tipo '$dtype' ($dsrc): el perfil AppArmor no lo cubre" \
             "$vm: '$dtype' disk ($dsrc): the AppArmor profile does not cover it"
        issues=$((issues + 1)); continue
      fi
      if ! sudo test -e "$dsrc"; then
        warn "$vm: $dsrc no existe: la VM no arrancará" \
             "$vm: $dsrc does not exist: the VM will not boot"
        issues=$((issues + 1)); continue
      fi
      if ! path_allowed "$dsrc" "$dev"; then
        warn "$vm: $dsrc está fuera de las rutas permitidas: con AppArmor bloqueando no arrancará." \
             "$vm: $dsrc is outside the allowed paths: with AppArmor enforcing it will not boot."
        warn "    muévelo a $DISK_DIR (discos) o $ISO_DIR (ISOs)" \
             "    move it to $DISK_DIR (disks) or $ISO_DIR (ISOs)"
        issues=$((issues + 1))
      fi
    done < <(sudo env LC_ALL=C virsh domblklist --details "$vm" 2>/dev/null | awk 'NR > 2 && NF >= 4' || true)

    if sudo virsh dumpxml --inactive "$vm" 2>/dev/null | grep '<filesystem' >/dev/null; then
      warn "$vm: tiene una carpeta compartida con el host; quítala si vas a ejecutar algo peligroso" \
           "$vm: shares a folder with the host; remove it before running anything dangerous"
      issues=$((issues + 1))
    fi
  done <<<"$vms"
  if ((issues == 0)); then ok "ninguna VM se salta el aislamiento" "no VM bypasses the isolation"; fi
  return 0
}

# --- main flow ----------------------------------------------------------------
cmd_install() {
  need_user
  check_firewall
  check_kvm
  check_nftables_service
  load_paths
  detect_existing

  ACTION="${FORCED_ACTION:-}"
  if [[ -z "$ACTION" ]]; then
    case "$EXISTING_KIND" in
      none|current) ACTION="install" ;;
      *)            choose_existing_action ;;
    esac
  elif [[ "$EXISTING_KIND" == "none" ]]; then
    ACTION="install"
  elif [[ "$ACTION" != "repair" ]] && ! ((ASSUME_YES)); then
    info "Esto es lo que hay ahora" "This is what is there now"
    print_found
    warn "se quitarán paquetes, redes, pools, cortafuegos y configuración de libvirt (las VMs se quedan)" \
         "packages, networks, pools, firewall rules and libvirt configuration will go (VMs stay)"
    confirm_word || { say "Cancelado." "Cancelled."; exit 0; }
  fi

  local relink_force=""
  case "$ACTION" in
    remove)
      do_remove full
      banner_removed
      return 0 ;;
    reinstall)
      do_remove reinstall
      # A clean install has no 'default' network of its own: its VMs move to
      # lab-nat, which gives them internet only once granted.
      relink_force="default" ;;
    repair)
      repair_existing ;;
  esac

  state_set LAB_VERSION "$STATE_FORMAT"
  state_set UI_LANG     "$UI_LANG"
  state_set LAB_USER    "$USER"
  state_set VMS_ROOT    "$VMS_ROOT"

  RELOGIN=0
  step_packages
  step_services
  step_group
  resolve_names
  step_networks
  cleanup_counterparts
  relink_vms "$relink_force"
  if [[ -n "$relink_force" ]] && net_exists default && [[ -z "$(running_vms)" ]]; then
    sudo virsh net-destroy  default >/dev/null 2>&1 || true
    sudo virsh net-undefine default >/dev/null 2>&1 || true
  fi
  step_ufw
  step_vmguard
  step_helper
  step_pools
  step_deprivilege

  # AppArmor: the flow forks on whether the LSM is active in the kernel
  if ! apparmor_active; then
    step_apparmor_kernel
    audit_vms
    banner_reboot
    return 0
  fi
  ok "AppArmor activo en el kernel" "AppArmor active in the kernel"

  ensure_profile
  audit_vms
  if ((PROFILE_JUST_COMPLAINED)); then
    banner_try
    return 0
  fi

  if profile_in_complain; then
    local entries
    info "Revisando el registro de AppArmor" "Reviewing the AppArmor log"
    if ! vm_started_since; then
      warn "no has arrancado ninguna VM desde que el perfil está en modo registro" \
           "no VM has been started since the profile went into complain mode"
      banner_try
      return 0
    fi
    entries="$(log_entries)"
    if [[ -n "$entries" ]]; then
      warn "hay avisos; NO paso a bloqueo todavía:" "there are entries; NOT switching to enforce yet:"
      echo "$entries" | tail -20 | sed 's/^/      /'
      echo
      say "  Cada línea es algo que el perfil bloquearía. Si son rutas legítimas" \
          "  Each line is something the profile would block. If they are paths"
      say "  tuyas, añádelas en $QEMU_PROFILE_LOCAL y vuelve a lanzarme." \
          "  of yours, add them to $QEMU_PROFILE_LOCAL and run me again."
      say "  Para pasar a bloqueo igualmente:  $SELF enforce" \
          "  To switch to enforce regardless:  $SELF enforce"
      return 0
    fi
    ok "sin avisos: paso el perfil a bloqueo" "nothing logged: switching the profile to enforce"
    switch_to_enforce
  fi
  banner_done
}

banner_reboot() {
  if is_es; then cat <<EOF

========================================================================
  PRIMERA PARTE LISTA

  Ya tienes: redes, vmguard, UFW, pools y QEMU sin root.

  Falta AppArmor, y eso necesita reiniciar: el LSM del kernel no se
  puede encender en caliente.

      sudo reboot
      $SELF

  Es la misma orden: detecta lo que ya está hecho y sigue.
========================================================================
EOF
  else cat <<EOF

========================================================================
  FIRST STAGE DONE

  In place: networks, vmguard, UFW, pools and QEMU without root.

  AppArmor is still missing, and that needs a reboot: the kernel LSM
  cannot be switched on at runtime.

      sudo reboot
      $SELF

  Same command. It detects what is already done and carries on.
========================================================================
EOF
  fi
  if ((RELOGIN)); then warn "el reinicio también aplica tu entrada en el grupo libvirt" "the reboot also applies your libvirt group membership"; fi
  echo
}

banner_try() {
  if is_es; then cat <<EOF

========================================================================
  CASI LISTO

  El perfil de AppArmor está en modo REGISTRO: apunta lo que bloquearía,
  pero todavía no bloquea nada. Es a propósito: pasar a bloqueo sin
  haber visto funcionar una VM de verdad rompe cosas en el peor momento.

  AHORA:
    1. Arranca una VM y úsala un rato (arranque, red, disco, USB)
    2. Vuelve a lanzar:   $SELF

  Si el registro sale limpio, el script pasa a bloqueo él solo.
========================================================================

EOF
  else cat <<EOF

========================================================================
  ALMOST THERE

  The AppArmor profile is in COMPLAIN mode: it logs what it would block,
  but blocks nothing yet. That is deliberate. Enforcing without having
  watched a real VM run breaks things at the worst moment.

  NOW:
    1. Start a VM and use it for a while (boot, network, disk, USB)
    2. Run again:   $SELF

  If the log comes back clean, the script switches to enforce by itself.
========================================================================

EOF
  fi
}

banner_done() {
  info "Estado final" "Final state"
  echo
  echo "--- $(pick Redes Networks) ---"
  sudo virsh net-list --all
  echo "--- $(pick "Internet por VM" "Internet per VM") ---"
  sudo "$HELPER" list 2>/dev/null || true
  local pool_es="" pool_en=""
  if [[ "$(pool_path "$POOL_DEFAULT")" == "$DISK_DIR" ]]; then
    pool_es="   (virt-manager crea aquí las VMs nuevas)"
    pool_en="   (virt-manager creates new VMs here)"
  fi
  if is_es; then cat <<EOF

========================================================================
  LABORATORIO COMPLETO Y BLOQUEANDO

  ISOs:    $ISO_DIR
  Discos:  $DISK_DIR$pool_es

  LA RED SE ELIGE EN VIRT-MANAGER, EN LA TARJETA DE RED DE CADA VM

    $NET_FREE     sale a internet directamente. Para el día a día.
    $NET_NAT       igual, pero la salida se da por máquina (vmnet).
    $NET_ISO   air gap: sin IP, sin DHCP, sin el host. IP estática,
                  p. ej. 10.66.66.0/24

  Las tres cortan tu LAN, el tailnet, zerotier, IPv6, correo y SMB.
  $NET_FREE y $NET_NAT resuelven con Quad9, nunca con el DNS de tu equipo.
  Con un exit node de Tailscale activo, salen a internet a través de él.

  SOLO PARA VMs DE $NET_NAT
    vmnet list            quién tiene salida ahora
    vmnet on  <vm>        dársela (en caliente, sin reiniciar la VM)
    vmnet off <vm>        quitársela

  SI ALGO DEJA DE ARRANCAR
    $SELF complain     quita el bloqueo de AppArmor al momento
    $SELF verify       comprueba que todo sigue activo

  Para algo peligroso: red '$NET_ISO' y snapshot antes.
========================================================================

EOF
  else cat <<EOF

========================================================================
  LAB COMPLETE AND ENFORCING

  ISOs:   $ISO_DIR
  Disks:  $DISK_DIR$pool_en

  PICK THE NETWORK IN VIRT-MANAGER, ON EACH VM's NIC

    $NET_FREE      reaches the internet directly. Everyday work.
    $NET_NAT       same, but access is granted per machine (vmnet).
    $NET_ISO  air gap: no IP, no DHCP, no host. Static IP, e.g.
                  10.66.66.0/24

  All three block your LAN, tailnet, zerotier, IPv6, mail and SMB.
  $NET_FREE and $NET_NAT resolve through Quad9, never your machine's DNS.
  With a Tailscale exit node active, they reach the internet through it.

  ONLY FOR $NET_NAT VMs
    vmnet list            who has access right now
    vmnet on  <vm>        grant it (at runtime, no VM restart)
    vmnet off <vm>        revoke it

  IF SOMETHING STOPS BOOTING
    $SELF complain     drops the AppArmor block instantly
    $SELF verify       checks everything is still active

  For anything dangerous: network '$NET_ISO' and a snapshot first.
========================================================================

EOF
  fi
  if ((RELOGIN)); then warn "CIERRA SESIÓN Y VUELVE A ENTRAR (grupo libvirt)" "LOG OUT AND BACK IN (libvirt group)"; fi
  echo
}

# --- remove -------------------------------------------------------------------
cmd_remove() {
  need_user
  load_paths
  detect_existing
  if [[ "$EXISTING_KIND" == "none" ]]; then
    say "No hay nada de QEMU/libvirt que quitar." "There is no QEMU/libvirt setup to remove."
    return 0
  fi
  local mode="full"
  if ((SOFT)); then mode="soft"; fi
  echo
  if [[ "$mode" == "soft" ]]; then
    say "  QUITAR (--soft): revierte la configuración del laboratorio;" \
        "  REMOVE (--soft): reverts the lab configuration;"
    say "  qemu y libvirt siguen instalados." "  qemu and libvirt stay installed."
  else
    say "  QUITAR: deja el equipo sin QEMU/libvirt ni nada del laboratorio." \
        "  REMOVE: leaves the machine with no QEMU/libvirt and nothing of the lab."
    say "  Se desinstalan (los que estén): ${PKGS_PURGE[*]}" \
        "  Uninstalled (whichever are present): ${PKGS_PURGE[*]}"
    say "  Nunca se tocan: ${PKGS_PROTECTED[*]}" "  Never touched: ${PKGS_PROTECTED[*]}"
  fi
  echo
  say "  SE CONSERVAN: definiciones de las VMs, discos, ISOs, NVRAM, TPM y snapshots." \
      "  KEPT: VM definitions, disks, ISOs, NVRAM, TPM state and snapshots."
  echo
  if [[ "${#FOUND[@]}" -gt 0 ]]; then
    say "  Encontrado:" "  Found:"
    print_found
    echo
  fi
  if ! ((ASSUME_YES)); then
    confirm_word || { say "Cancelado." "Cancelled."; return 0; }
  fi
  do_remove "$mode"
  banner_removed
}

# --- status -------------------------------------------------------------------
cmd_status() {
  need_user
  choose_language quiet
  if ! state_load; then
    say "El laboratorio no está instalado (no existe $STATE_FILE)." \
        "The lab is not installed (no $STATE_FILE)."
    return 0
  fi
  echo "=== qemu-secure-lab ${SCRIPT_VERSION} ($(pick estado state) v${LAB_VERSION:-?}) ==="
  printf '%-20s %s\n' "$(pick idioma language):"            "${UI_LANG}"
  printf '%-20s %s\n' "$(pick usuario user):"               "${LAB_USER:-?}"
  printf '%-20s %s\n' "$(pick redes networks):"             "${NET_FREE:-?} ${NET_NAT} ${NET_ISO:-?}"
  printf '%-20s %s\n' "bridges:"                            "${BR_FREE:-?} ${BR_NAT:-?} ${BR_ISO:-?}"
  printf '%-20s %s\n' "gateway $NET_NAT:"                   "${BRIDGE_IP:-?}"
  printf '%-20s %s\n' "$(pick "carpeta VMs" "VM folder"):"  "${VMS_ROOT}"
  printf '%-20s %s\n' "$(pick "usuario QEMU" "QEMU user"):" "${QEMU_USER:-root}"
  printf '%-20s %s\n' "$(pick "copias VMs" "VM backups"):"  "$VM_BACKUP_ROOT"
  echo
  echo "--- $(pick "perfil AppArmor de QEMU" "QEMU AppArmor profile") ---"
  if sudo test -f "$QEMU_PROFILE_PATH"; then
    if profile_in_complain; then say "  instalado, modo REGISTRO (no bloquea)" "  installed, COMPLAIN mode (not blocking)"
    else say "  instalado, BLOQUEANDO" "  installed, ENFORCING"; fi
    if has_3d; then say "  3D: ACTIVO (QEMU llega al nodo de render de la GPU)" "  3D: ON (QEMU reaches the GPU render node)"
    else say "  3D: desactivado (por defecto)" "  3D: off (default)"; fi
  else
    say "  no instalado" "  not installed"
  fi
  echo "--- AppArmor kernel ---"
  if apparmor_active; then say "  ACTIVO" "  ACTIVE"; else say "  inactivo (falta reiniciar)" "  inactive (reboot pending)"; fi
  echo "--- vmguard ---"
  if sudo nft list table inet vmguard >/dev/null 2>&1; then say "  cargado" "  loaded"; else say "  NO cargado" "  NOT loaded"; fi
  echo
  echo "--- $(pick "internet por VM" "internet per VM") ---"
  if [[ -x "$HELPER" ]]; then sudo "$HELPER" list; else say "  falta vmnet" "  vmnet missing"; fi
}

# --- verify -------------------------------------------------------------------
cmd_verify() {
  need_user
  choose_language quiet
  state_load >/dev/null 2>&1 || true
  [[ -n "$NET_ISO" ]] || names_for_lang "$UI_LANG"
  local fails=0 n pid label user gw
  fail() { bad "$@"; fails=$((fails + 1)); }
  info "Comprobando lo que está REALMENTE activo" "Checking what is ACTUALLY active"

  if virsh_ok; then ok "libvirtd responde" "libvirtd answers"
  else fail "libvirtd no responde:  sudo systemctl start libvirtd" "libvirtd does not answer:  sudo systemctl start libvirtd"; fi

  if sudo nft list table inet vmguard >/dev/null 2>&1; then ok "vmguard cargado en el kernel" "vmguard loaded in the kernel"
  else fail "vmguard NO está cargado" "vmguard is NOT loaded"; fi
  if systemctl is-enabled --quiet vmguard.service 2>/dev/null; then ok "vmguard arranca con el equipo" "vmguard starts at boot"
  else fail "vmguard no arrancará al reiniciar" "vmguard will not start at boot"; fi
  if sudo nft list set inet vmguard vm_inet >/dev/null 2>&1; then ok "control de internet por VM operativo" "per-VM internet control working"
  else fail "no existe el conjunto vm_inet" "the vm_inet set does not exist"; fi

  if ufw_active; then ok "UFW activo" "UFW active"; else fail "UFW NO está activo" "UFW is NOT active"; fi
  if sudo env LC_ALL=C ufw status verbose 2>/dev/null | grep 'deny (routed)' >/dev/null; then
    ok "UFW descarta el reenvío por defecto" "UFW drops forwarded traffic by default"
  else
    fail "UFW no descarta el reenvío por defecto" "UFW does not drop forwarded traffic by default"
  fi

  if apparmor_active; then ok "AppArmor activo en el kernel" "AppArmor active in the kernel"
  else fail "AppArmor NO está activo (falta reiniciar)" "AppArmor is NOT active (reboot pending)"; fi
  if systemctl is-enabled --quiet apparmor.service 2>/dev/null; then ok "apparmor.service arranca con el equipo" "apparmor.service starts at boot"
  else fail "apparmor.service no está activado" "apparmor.service is not enabled"; fi
  if sudo test -r /sys/kernel/security/apparmor/profiles \
     && sudo grep -q '^qemu-lab-qemu ' /sys/kernel/security/apparmor/profiles; then
    if profile_in_complain; then warn "perfil de QEMU en modo registro (aún no bloquea)" "QEMU profile in complain mode (not blocking yet)"
    else ok "perfil de QEMU cargado y bloqueando" "QEMU profile loaded and enforcing"; fi
  else
    fail "el perfil de QEMU no está cargado" "the QEMU profile is not loaded"
  fi
  if sudo test -f "$QEMU_PROFILE_PATH" && has_3d; then
    warn "3D activo: QEMU llega al nodo de render de la GPU" "3D on: QEMU reaches the GPU render node"
  fi

  user="$(sudo grep -E '^user[[:space:]]*=' /etc/libvirt/qemu.conf 2>/dev/null | head -1 \
          | sed -E 's/^user[[:space:]]*=[[:space:]]*"?([^"[:space:]]*)"?.*/\1/' || true)"
  if [[ -n "$user" && "$user" != "root" ]]; then ok "qemu.conf: QEMU corre como $user" "qemu.conf: QEMU runs as $user"
  else fail "qemu.conf: QEMU correría como root" "qemu.conf: QEMU would run as root"; fi

  # The QEMU processes actually running, not just the configuration
  while read -r pid; do
    [[ -n "$pid" ]] || continue
    user="$(ps -o user:32= -p "$pid" 2>/dev/null | tr -d ' ' || true)"
    label="$(sudo cat "/proc/$pid/attr/apparmor/current" 2>/dev/null \
             || sudo cat "/proc/$pid/attr/current" 2>/dev/null || true)"
    label="$(tr -d '\0' <<<"$label")"
    if [[ "$user" == "root" ]]; then fail "QEMU (PID $pid) corre como root" "QEMU (PID $pid) runs as root"
    else ok "QEMU (PID $pid) corre como $user" "QEMU (PID $pid) runs as $user"; fi
    if [[ "$label" == qemu-lab-qemu* ]]; then ok "QEMU (PID $pid) confinado: $label" "QEMU (PID $pid) confined: $label"
    else fail "QEMU (PID $pid) SIN confinar ($label)" "QEMU (PID $pid) NOT confined ($label)"; fi
  done < <(pgrep -f '^(/usr/bin/)?qemu-system-x86_64( |$)' 2>/dev/null || true)

  for n in "$NET_FREE" "$NET_NAT" "$NET_ISO"; do
    if net_active "$n"; then ok "red '$n' activa" "network '$n' active"
    else fail "red '$n' no está activa" "network '$n' is not active"; fi
  done
  for n in "$NET_FREE" "$NET_NAT"; do
    net_active "$n" || continue
    if sudo virsh net-dumpxml "$n" 2>/dev/null | grep "<forwarder addr=" >/dev/null; then
      ok "'$n' resuelve con su propio DNS" "'$n' resolves through its own DNS"
    else
      warn "'$n' usa el DNS de tu equipo: una VM podría ver los nombres de tu tailnet. Relánzame." \
           "'$n' uses your machine's DNS: a VM could see your tailnet's names. Run me again."
    fi
  done
  if sudo virsh net-dumpxml "$NET_ISO" 2>/dev/null | grep -E '<ip |<forward' >/dev/null; then
    fail "'$NET_ISO' tiene IP o salida: no es un air gap" "'$NET_ISO' has an IP or a forward mode: not an air gap"
  fi
  if [[ "$(pool_path "$POOL_DEFAULT")" == "$DISK_DIR" ]]; then
    ok "pool '$POOL_DEFAULT' -> $DISK_DIR: las VMs nuevas se crean ahí" \
       "pool '$POOL_DEFAULT' -> $DISK_DIR: new VMs are created there"
  else
    warn "el pool '$POOL_DEFAULT' no apunta a $DISK_DIR: virt-manager crearía las VMs nuevas en otra carpeta. Relánzame." \
         "pool '$POOL_DEFAULT' does not point at $DISK_DIR: virt-manager would create new VMs elsewhere. Run me again."
  fi

  audit_vms
  echo
  if ((fails)); then warn "$fails comprobación(es) fallida(s)" "$fails check(s) failed"
  else ok "todo lo crítico está activo" "everything critical is active"; fi

  gw="$(ip -4 route show default 2>/dev/null | awk '/default/ {print $3; exit}' || true)"
  if is_es; then cat <<EOF

  DESDE DENTRO de una VM de $NET_NAT sin permiso de internet:
    ip -4 addr                -> debe tener ${NAT_SUBNET:-192.168.150}.x (DHCP bien)
    getent hosts archlinux.org -> NO debe resolver sin permiso
                                 (el DNS sigue la misma lista que la salida)
    ping 1.1.1.1              -> FALLA
    ping ${gw:-<tu router>}         -> FALLA (tu router)
    ping 100.64.0.1           -> FALLA (tailnet)
    ping ${BRIDGE_IP:-192.168.150.1}         -> TAMBIÉN FALLA, y es correcto: al host solo le
                                 llega DHCP y DNS. Que el gateway no responda
                                 al ping NO significa que no haya red.

  Tras 'vmnet on <vm>' solo debe empezar a responder 1.1.1.1.
  Si responde cualquiera de las otras, algo va mal.

EOF
  else cat <<EOF

  FROM INSIDE a $NET_NAT VM without an internet grant:
    ip -4 addr                -> should hold ${NAT_SUBNET:-192.168.150}.x (DHCP ok)
    getent hosts archlinux.org -> should NOT resolve without a grant
                                 (DNS follows the same allowlist as traffic)
    ping 1.1.1.1              -> FAILS
    ping ${gw:-<your router>}         -> FAILS (your router)
    ping 100.64.0.1           -> FAILS (tailnet)
    ping ${BRIDGE_IP:-192.168.150.1}         -> ALSO FAILS, and that is correct: only DHCP
                                 and DNS reach the host. A gateway that does
                                 not answer ping does NOT mean no network.

  After 'vmnet on <vm>', only 1.1.1.1 should start answering.
  If any of the others answers, something is wrong.

EOF
  fi
}

# --- help ---------------------------------------------------------------------
cmd_help() {
  if is_es; then cat <<EOF
qemu-secure-lab $SCRIPT_VERSION - laboratorio QEMU/KVM endurecido para Arch Linux

  $SELF [orden] [--lang es|en] [-y]

  (sin orden)         instala y avanza; se puede repetir sin miedo
  repair              toma la instalación que haya, la corrige y la blinda
  reinstall           la elimina por completo e instala limpio
  remove              la elimina por completo (también qemu y libvirt)
  remove --soft       revierte la configuración y deja qemu instalado
  status              configuración registrada
  verify              comprueba lo que está activo de verdad
  enforce             AppArmor a modo bloqueo ya
  complain            AppArmor a modo registro (si algo deja de arrancar)
  3d | no3d           pone o quita la aceleración 3D del perfil

  --lang es|en        idioma, sin preguntar
  -y, --yes           no pide confirmación

Internet por VM (red $NET_NAT), una vez instalado:
  vmnet list | vmnet on <vm> | vmnet off <vm> | vmnet off-all

Nunca borra VMs, discos ni ISOs. Antes de quitar nada copia definiciones,
snapshots, NVRAM y TPM en $VM_BACKUP_ROOT.
Los discos que queden en $LIBVIRT_IMAGES se mueven a la carpeta de discos
(pool 'default'), con la VM apagada y su definición actualizada.
Variables: VMS_ROOT (por defecto ~/VMs), NO_COLOR
EOF
  else cat <<EOF
qemu-secure-lab $SCRIPT_VERSION - hardened QEMU/KVM lab for Arch Linux

  $SELF [command] [--lang es|en] [-y]

  (no command)        install and advance; safe to repeat
  repair              take over whatever setup is there, fix it and harden it
  reinstall           remove it completely and install clean
  remove              remove it completely (qemu and libvirt too)
  remove --soft       revert the configuration, keep qemu installed
  status              recorded configuration
  verify              check what is really active
  enforce             put AppArmor into enforce mode now
  complain            back to complain mode (if something stops booting)
  3d | no3d           add or remove the 3D acceleration rules

  --lang es|en        language, without asking
  -y, --yes           no confirmation prompts

Per-VM internet access ($NET_NAT network), once installed:
  vmnet list | vmnet on <vm> | vmnet off <vm> | vmnet off-all

Never deletes VMs, disks or ISOs. Before removing anything it copies VM
definitions, snapshots, NVRAM and TPM state to $VM_BACKUP_ROOT.
Disks left in $LIBVIRT_IMAGES move into the disk folder (pool 'default'),
with the VM shut down and its definition updated.
Variables: VMS_ROOT (default ~/VMs), NO_COLOR
EOF
  fi
}

# --- entry point --------------------------------------------------------------
main() {
  local cmd=""
  while (($#)); do
    case "$1" in
      --lang)    [[ $# -ge 2 ]] || die "--lang es|en"; LANG_ARG="$2"; shift 2 ;;
      --lang=*)  LANG_ARG="${1#*=}"; shift ;;
      -y|--yes)  ASSUME_YES=1; shift ;;
      --soft)    SOFT=1; shift ;;
      -h|--help) cmd="help"; shift ;;
      -*)        die "Opción desconocida: $1" "Unknown option: $1" ;;
      *)         if [[ -z "$cmd" ]]; then cmd="$1"; shift
                 else die "Sobra: $1" "Unexpected argument: $1"; fi ;;
    esac
  done
  case "$LANG_ARG" in ""|es|en) ;; *) die "--lang: es | en" ;; esac

  case "$cmd" in
    ""|install)          choose_language ask; cmd_install ;;
    repair)              choose_language ask; FORCED_ACTION="repair";    cmd_install ;;
    reinstall)           choose_language ask; FORCED_ACTION="reinstall"; cmd_install ;;
    remove|uninstall|purge) choose_language ask; cmd_remove ;;
    status)              cmd_status ;;
    verify)              cmd_verify ;;
    enforce)             need_user; choose_language quiet; load_paths; switch_to_enforce ;;
    complain)            need_user; choose_language quiet; load_paths; switch_to_complain ;;
    3d)                  need_user; choose_language quiet; load_paths; enable_3d ;;
    no3d)                need_user; choose_language quiet; load_paths; disable_3d ;;
    help)                choose_language quiet; names_for_lang "$UI_LANG"; cmd_help ;;
    *)                   choose_language quiet
                         die "Orden desconocida: $cmd   (prueba: $SELF --help)" \
                             "Unknown command: $cmd   (try: $SELF --help)" ;;
  esac
}

main "$@"

