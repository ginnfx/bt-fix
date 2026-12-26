#!/usr/bin/env bash
#
# bt-fix.sh: diagnose and fix a Bluetooth adapter that keeps disappearing on Linux.
# Built for Fedora (dnf, grubby, SELinux). diagnose and monitor work on any systemd distro.
#
#   sudo bash bt-fix.sh            read-only check, writes a report to your home folder
#   sudo bash bt-fix.sh fix        apply fixes, asks before each one
#   sudo bash bt-fix.sh monitor    watch live and show the moment the adapter drops
#   sudo bash bt-fix.sh undo       remove everything fix added
#
# Options for fix:
#   -y, --yes        do not ask before each fix
#   --aggressive     also disable USB autosuspend for every USB device (kernel argument)

set -uo pipefail

readonly VERSION="1.0.1"
readonly MODPROBE_CONF="/etc/modprobe.d/bt-fix-btusb.conf"
readonly UDEV_RULE="/etc/udev/rules.d/90-bt-fix-no-autosuspend.rules"
readonly TLP_CONF="/etc/tlp.d/90-bt-fix.conf"
readonly WATCHDOG_BIN="/usr/local/sbin/bt-fix-watchdog"
readonly WATCHDOG_NAME="bt-fix-watchdog"
readonly UNIT_DIR="/etc/systemd/system"
readonly STATE_DIR="/var/lib/bt-fix"
readonly KARGS_STATE="${STATE_DIR}/kernel-args"
readonly KARG_BTUSB="btusb.enable_autosuspend=0"
readonly KARG_USBCORE="usbcore.autosuspend=-1"
readonly WATCHDOG_EVERY="60s"
readonly WATCHDOG_MAX_TRIES=5
readonly CMD_TIMEOUT=8
readonly LOG_TAIL_THIS_BOOT=200
readonly LOG_TAIL_PREV_BOOT=100
readonly LOG_PATTERN='bluetooth|btusb|btintel|btmtk|btrtl|btbcm|hci[0-9]|usb [0-9]+-[0-9.]+:|firmware'
readonly CHIP_ERROR_PATTERN='hci[0-9]+:.*(timeout|timed out|failed|error|-110)|Reading Intel version.*failed'
readonly MAC_PATTERN='([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}'

MODE="diagnose"
ASSUME_YES=0
AGGRESSIVE=0
STEP=0
FINDINGS=()
KLOG=""       # Bluetooth-related kernel log lines from this boot
BT_DEV=""     # sysfs path of the Bluetooth USB device, empty if it is not on the bus
BT_ID=""      # vendor:product
BT_PORT=""    # USB port name such as 1-10
BT_VENDOR=""  # Intel, MediaTek, Realtek, ...

if [[ -t 1 ]]; then
  C_RED=$'\e[31m'; C_YEL=$'\e[33m'; C_GRN=$'\e[32m'; C_BLU=$'\e[36m'; C_BLD=$'\e[1m'; C_OFF=$'\e[0m'
else
  C_RED=""; C_YEL=""; C_GRN=""; C_BLU=""; C_BLD=""; C_OFF=""
fi

info()    { printf '%s==>%s %s\n' "$C_BLU" "$C_OFF" "$*"; }
ok()      { printf '  %sok%s %s\n' "$C_GRN" "$C_OFF" "$*"; }
warn()    { printf '  %s!!%s %s\n' "$C_YEL" "$C_OFF" "$*"; }
die()     { printf '%serror:%s %s\n' "$C_RED" "$C_OFF" "$*" >&2; exit 1; }
have()    { command -v "$1" >/dev/null 2>&1; }
finding() { FINDINGS+=("$*"); }
step()    { STEP=$((STEP + 1)); printf '\n%s[%d] %s%s\n' "$C_BLD" "$STEP" "$1" "$C_OFF"; }

usage() {
  sed -n '3,14p' "$0" 2>/dev/null | sed 's/^# \{0,1\}//'
}

parse_args() {
  while (($#)); do
    case "$1" in
      diagnose|fix|monitor|undo) MODE="$1" ;;
      -y|--yes) ASSUME_YES=1 ;;
      --aggressive) AGGRESSIVE=1 ;;
      -h|--help) usage; exit 0 ;;
      -V|--version) echo "bt-fix $VERSION"; exit 0 ;;
      *) usage >&2; die "unknown argument: $1" ;;
    esac
    shift
  done
}

require_root() {
  ((EUID == 0)) && return 0
  if [[ -f "$0" ]] && have sudo; then
    info "This needs root, asking sudo"
    exec sudo -- bash "$0" "$@"
  fi
  die "run it as root: sudo bash bt-fix.sh $*"
}

confirm() {
  ((ASSUME_YES)) && return 0
  local reply
  read -r -p "    $1 [Y/n] " reply </dev/tty || return 1
  [[ -z "$reply" || "$reply" =~ ^[Yy] ]]
}

fix_selinux_label() {
  have restorecon && restorecon -F "$@" 2>/dev/null
  return 0
}

# ---------------------------------------------------------------- detection

# The Bluetooth controller is the USB interface with class e0 / subclass 01 / protocol 01.
find_bt_device() {
  local iface
  for iface in /sys/bus/usb/devices/*:*; do
    [[ -r "$iface/bInterfaceClass" ]] || continue
    [[ "$(cat "$iface/bInterfaceClass")" == "e0" ]] || continue
    [[ "$(cat "$iface/bInterfaceSubClass" 2>/dev/null)" == "01" ]] || continue
    [[ "$(cat "$iface/bInterfaceProtocol" 2>/dev/null)" == "01" ]] || continue
    readlink -f "${iface%:*}"
    return 0
  done
  return 1
}

vendor_of_usb_id() {
  case "$1" in
    8087) echo "Intel" ;;
    0e8d) echo "MediaTek" ;;
    0bda) echo "Realtek" ;;
    0cf3) echo "Qualcomm Atheros" ;;
    0a5c) echo "Broadcom" ;;
    13d3|0489|04ca) echo "OEM module (usually MediaTek or Realtek)" ;;
    *) echo "Unknown" ;;
  esac
}

# Bluetooth almost always sits on the same card as Wi-Fi, so the Wi-Fi vendor is a good fallback.
wifi_vendor() {
  local dev
  for dev in /sys/bus/pci/devices/*; do
    [[ "$(cat "$dev/class" 2>/dev/null)" == 0x0280* ]] || continue
    case "$(cat "$dev/vendor" 2>/dev/null)" in
      0x8086) echo "Intel"; return 0 ;;
      0x14c3) echo "MediaTek"; return 0 ;;
      0x10ec) echo "Realtek"; return 0 ;;
      0x168c|0x17cb) echo "Qualcomm Atheros"; return 0 ;;
      0x14e4) echo "Broadcom"; return 0 ;;
    esac
  done
  echo "Unknown"
}

vendor_from_log() {
  case "$KLOG" in
    *btmtk*|*MediaTek*|*mediatek/*) echo "MediaTek" ;;
    *btrtl*|*rtl_bt*|*"RTL: "*) echo "Realtek" ;;
    *btintel*|*"Intel"*|*intel/ibt*) echo "Intel" ;;
    *qca/*|*QCA*) echo "Qualcomm Atheros" ;;
    *BCM*) echo "Broadcom" ;;
    *) echo "Unknown" ;;
  esac
}

# If the adapter is gone right now, the kernel log still says which port it used.
port_from_log() {
  grep -oE 'usb [0-9]+-[0-9.]+: New USB device found, idVendor=(8087|0e8d|13d3|0489|0cf3)' <<<"$KLOG" \
    | tail -n1 | awk '{sub(":", "", $2); print $2}'
}

kernel_log() {
  local boot="${1:-0}"
  if have journalctl; then
    journalctl -k -b "$boot" --no-pager 2>/dev/null
  elif [[ "$boot" == "0" ]]; then
    dmesg 2>/dev/null
  fi
}

detect_hardware() {
  KLOG="$(kernel_log 0 | grep -iE "$LOG_PATTERN" || true)"
  BT_DEV="$(find_bt_device)" || BT_DEV=""
  if [[ -n "$BT_DEV" ]]; then
    BT_ID="$(cat "$BT_DEV/idVendor"):$(cat "$BT_DEV/idProduct")"
    BT_PORT="$(basename "$BT_DEV")"
    BT_VENDOR="$(vendor_of_usb_id "${BT_ID%%:*}")"
  else
    BT_PORT="$(port_from_log)"
    BT_VENDOR="$(wifi_vendor)"
  fi
  if [[ "$BT_VENDOR" == "Unknown" || "$BT_VENDOR" == OEM* ]]; then
    local from_log; from_log="$(vendor_from_log)"
    [[ "$from_log" != "Unknown" ]] && BT_VENDOR="$from_log"
  fi
}

missing_firmware() {
  grep -oE 'Direct firmware load for [^ ]+ failed' <<<"$KLOG" | awk '{print $5}' | sort -u
}

# ---------------------------------------------------------------- analysis

analyze_rfkill() {
  have rfkill || return 0
  local state; state="$(rfkill list bluetooth 2>/dev/null)"
  grep -q 'Hard blocked: yes' <<<"$state" && finding "Bluetooth is HARD blocked (Fn airplane key or BIOS). Software can't undo that: press the key or check BIOS."
  grep -q 'Soft blocked: yes' <<<"$state" && finding "Bluetooth is soft blocked by rfkill. fix will unblock it."
  return 0
}

analyze_service() {
  have systemctl || return 0
  [[ "$(systemctl is-enabled bluetooth 2>/dev/null)" == "enabled" ]] || finding "bluetooth.service is not enabled at boot."
  [[ "$(systemctl is-active bluetooth 2>/dev/null)" == "active" ]] || finding "bluetooth.service is not running."
}

analyze_power() {
  if [[ -n "$BT_DEV" && "$(cat "$BT_DEV/power/control" 2>/dev/null)" == "auto" ]]; then
    finding "USB autosuspend is ON for the Bluetooth device. That's the classic cause of it vanishing."
  fi
  [[ "$(cat /sys/module/btusb/parameters/enable_autosuspend 2>/dev/null)" == "Y" ]] && finding "The btusb driver has autosuspend enabled. It turns this on itself, so usbcore.autosuspend=-1 doesn't stop it."
  if have tuned-adm && tuned-adm active 2>/dev/null | grep -qiE 'powersave|battery'; then
    finding "tuned is on a power-saving profile, which can push USB devices to sleep."
  fi
  if have systemctl && systemctl is-active --quiet tlp 2>/dev/null; then
    finding "TLP is running. It autosuspends USB devices unless Bluetooth is excluded (fix handles it)."
  fi
  if have systemctl && systemctl is-enabled --quiet powertop 2>/dev/null; then
    finding "powertop auto-tune runs at boot and sets USB devices to autosuspend."
  fi
  return 0
}

analyze_log() {
  local missing errors disconnects
  missing="$(missing_firmware | tr '\n' ' ')"
  [[ -n "$missing" ]] && finding "Missing firmware files: ${missing}"
  errors="$(grep -ciE "$CHIP_ERROR_PATTERN" <<<"$KLOG")"
  ((errors > 0)) && finding "The chip reported ${errors} errors/timeouts this boot. It's getting stuck; a full power drain usually clears it (see the manual steps)."
  if [[ -n "$BT_PORT" ]]; then
    disconnects="$(grep -cE "usb ${BT_PORT}: USB disconnect" <<<"$KLOG")"
    ((disconnects > 0)) && finding "The Bluetooth device fell off the USB bus this boot (${disconnects}x, port ${BT_PORT})."
  fi
  return 0
}

analyze() {
  [[ -z "$BT_DEV" ]] && finding "No Bluetooth device on the USB bus right now. It dropped off, is off in BIOS, or the airplane key cut it."
  analyze_rfkill
  analyze_service
  analyze_power
  analyze_log
  if [[ -d /boot/efi/EFI/Microsoft ]]; then
    finding "Windows is installed too. Turn off Fast Startup in Windows: it leaves the chip half-asleep for Linux."
  fi
}

# ---------------------------------------------------------------- report

section() { printf '\n===== %s =====\n' "$1"; }

run() {
  printf '$ %s\n' "$*"
  if ! have "$1"; then printf '(%s not installed)\n' "$1"; return 0; fi
  timeout "$CMD_TIMEOUT" "$@" </dev/null 2>&1
  local rc=$?
  ((rc == 0)) || printf '(exit %d)\n' "$rc"
  return 0
}

report_findings() {
  local i
  if ((${#FINDINGS[@]} == 0)); then echo "none"; return 0; fi
  for i in "${!FINDINGS[@]}"; do printf '%d. %s\n' "$((i + 1))" "${FINDINGS[$i]}"; done
}

report_device() {
  printf 'usb device:   %s\n' "${BT_DEV:-NOT FOUND}"
  printf 'usb id:       %s\nusb port:     %s\nvendor:       %s\n' "${BT_ID:--}" "${BT_PORT:--}" "$BT_VENDOR"
  if [[ -n "$BT_DEV" ]]; then
    printf 'power/control:  %s\n' "$(cat "$BT_DEV/power/control" 2>/dev/null)"
    printf 'runtime_status: %s\n' "$(cat "$BT_DEV/power/runtime_status" 2>/dev/null)"
    printf 'product:        %s\n' "$(cat "$BT_DEV/product" 2>/dev/null)"
  fi
  printf 'btusb enable_autosuspend: %s\n' "$(cat /sys/module/btusb/parameters/enable_autosuspend 2>/dev/null || echo 'btusb not loaded')"
  printf 'usbcore autosuspend:      %s\n' "$(cat /sys/module/usbcore/parameters/autosuspend 2>/dev/null)"
  printf 'controllers: %s\n' "$(ls /sys/class/bluetooth 2>/dev/null | tr '\n' ' ')"
}

report_system() {
  grep -E '^(PRETTY_NAME|VERSION_ID)=' /etc/os-release 2>/dev/null
  run uname -r
  local f
  for f in sys_vendor product_name product_version bios_vendor bios_version bios_date; do
    printf '%-16s %s\n' "$f" "$(cat "/sys/class/dmi/id/$f" 2>/dev/null)"
  done
  run cat /proc/cmdline
}

write_report() {
  section "bt-fix $VERSION, $(date -Is)"
  section "Findings";          report_findings
  section "System";            report_system
  section "Bluetooth device";  report_device
  section "USB";               run lsusb; run lsusb -t
  section "PCI network";       run lspci -nnk -d ::0280
  section "rfkill";            run rfkill list
  section "BlueZ"
  run systemctl is-enabled bluetooth; run systemctl is-active bluetooth
  run bluetoothctl list; run bluetoothctl show
  section "Power management"
  run tuned-adm active; run powerprofilesctl get
  run systemctl is-active tlp; run systemctl is-enabled powertop
  section "Firmware packages"; rpm -qa 2>/dev/null | grep -i firmware | sort
  section "Kernels";           run rpm -q kernel-core
  section "EFI boot entries";  run efibootmgr
  section "bt-fix files";      ls -l "$MODPROBE_CONF" "$UDEV_RULE" "$TLP_CONF" "$WATCHDOG_BIN" "$KARGS_STATE" 2>&1
  section "Kernel log, this boot (last $LOG_TAIL_THIS_BOOT lines)"
  printf '%s\n' "$KLOG" | tail -n "$LOG_TAIL_THIS_BOOT"
  section "Kernel log, previous boot (last $LOG_TAIL_PREV_BOOT lines)"
  kernel_log -1 | grep -iE "$LOG_PATTERN" | tail -n "$LOG_TAIL_PREV_BOOT"
}

report_path() {
  local home
  home="$(getent passwd "${SUDO_USER:-root}" 2>/dev/null | cut -d: -f6)"
  [[ -d "$home" ]] || home="/root"
  printf '%s/bt-report-%s.txt' "$home" "$(date +%Y%m%d-%H%M%S)"
}

print_summary() {
  printf '\n%sChip:%s %s %s\n' "$C_BLD" "$C_OFF" "$BT_VENDOR" "${BT_ID:+($BT_ID)}"
  if ((${#FINDINGS[@]} == 0)); then
    ok "Nothing looks wrong right now. Run 'sudo bash bt-fix.sh monitor' and wait for it to drop."
    return 0
  fi
  printf '%sFound:%s\n' "$C_BLD" "$C_OFF"
  report_findings | sed 's/^/  /'
}

do_diagnose() {
  info "Checking Bluetooth (read-only)"
  detect_hardware
  analyze
  local report; report="$(report_path)"
  if write_report 2>&1 | sed -E "s/${MAC_PATTERN}/XX:XX:XX:XX:XX:XX/g" >"$report"; then
    [[ -n "${SUDO_USER:-}" ]] && chown "${SUDO_USER}:" "$report" 2>/dev/null
  else
    warn "could not write the report to $report"
  fi
  print_summary
  printf '\n'
  info "Full report: $report"
  info "MAC addresses are masked, so it's safe to send."
}

# ---------------------------------------------------------------- fixes

fix_rfkill() {
  have rfkill || { ok "rfkill not installed, skipping"; return 0; }
  if ! rfkill list bluetooth 2>/dev/null | grep -q 'Soft blocked: yes'; then ok "not soft blocked"; return 0; fi
  confirm "Unblock Bluetooth in rfkill?" || return 0
  rfkill unblock bluetooth && ok "unblocked" || warn "rfkill unblock failed"
}

fix_service() {
  if systemctl is-enabled --quiet bluetooth 2>/dev/null && systemctl is-active --quiet bluetooth 2>/dev/null; then
    ok "already enabled and running"; return 0
  fi
  confirm "Enable and start bluetooth.service?" || return 0
  systemctl enable --now bluetooth && ok "bluetooth.service enabled" || warn "could not start bluetooth.service"
}

vendor_firmware_packages() {
  case "$BT_VENDOR" in
    Intel) echo "iwlbluetooth-firmware iwlwifi-mvm-firmware" ;;
    MediaTek) echo "mt7xxx-firmware" ;;
    Realtek) echo "realtek-firmware" ;;
    "Qualcomm Atheros") echo "atheros-firmware qcom-firmware" ;;
    Broadcom) echo "brcmfmac-firmware" ;;
    *) echo "iwlbluetooth-firmware mt7xxx-firmware realtek-firmware atheros-firmware" ;;
  esac
}

vendor_firmware_glob() {
  case "$BT_VENDOR" in
    Intel) echo "intel/ibt-*" ;;
    MediaTek) echo "mediatek/BT_RAM_CODE*" ;;
    Realtek) echo "rtl_bt/*" ;;
    "Qualcomm Atheros") echo "qca/*" ;;
    *) echo "" ;;
  esac
}

# Ask dnf which package ships a firmware path. Works for files the kernel said are missing.
packages_providing() {
  local path
  for path in "$@"; do
    dnf repoquery -q --qf '%{name}\n' "/usr/lib/firmware/${path}*" 2>/dev/null
  done | grep -v '^$' | sort -u
}

fix_firmware() {
  have dnf || { warn "no dnf here. Install your distro's linux-firmware package by hand."; return 0; }
  local lookups=() pkgs=() installed=() p
  info "Looking up firmware packages (this can take a minute the first time)"
  read -r -a pkgs <<<"linux-firmware $(vendor_firmware_packages)"
  # Paths contain globs, so collect them as array items instead of word-splitting them.
  while read -r p; do [[ -n "$p" ]] && lookups+=("$p"); done < <(vendor_firmware_glob; missing_firmware)
  while read -r p; do [[ -n "$p" ]] && pkgs+=("$p"); done < <(packages_providing "${lookups[@]}")
  read -r -a pkgs <<<"$(printf '%s\n' "${pkgs[@]}" | sort -u | tr '\n' ' ')"
  printf '    packages: %s\n' "${pkgs[*]}"
  confirm "Install and update them?" || return 0
  dnf install -y --skip-unavailable "${pkgs[@]}" || warn "dnf install reported a problem"
  for p in "${pkgs[@]}"; do rpm -q "$p" >/dev/null 2>&1 && installed+=("$p"); done
  ((${#installed[@]})) && { dnf upgrade -y "${installed[@]}" || warn "dnf upgrade reported a problem"; }
  ok "firmware up to date"
}

fix_btusb_option() {
  if grep -qs 'enable_autosuspend=0' "$MODPROBE_CONF"; then ok "already set"; return 0; fi
  confirm "Write $MODPROBE_CONF so btusb never autosuspends?" || return 0
  printf '# Installed by bt-fix. Remove with: sudo bash bt-fix.sh undo\noptions btusb enable_autosuspend=0\n' >"$MODPROBE_CONF"
  fix_selinux_label "$MODPROBE_CONF"
  ok "written"
}

fix_udev_rule() {
  if [[ -f "$UDEV_RULE" ]]; then ok "already installed"; return 0; fi
  confirm "Add a udev rule that keeps every btusb adapter awake?" || return 0
  cat >"$UDEV_RULE" <<'EOF'
# Installed by bt-fix. Remove with: sudo bash bt-fix.sh undo
# Keep Bluetooth USB adapters powered (no runtime autosuspend), whatever tuned/TLP/powertop do.
ACTION=="add|bind", SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_interface", DRIVER=="btusb", RUN+="/bin/sh -c 'echo on > /sys%p/../power/control'"
EOF
  fix_selinux_label "$UDEV_RULE"
  udevadm control --reload 2>/dev/null
  [[ -n "$BT_DEV" ]] && echo on >"$BT_DEV/power/control" 2>/dev/null
  ok "installed"
}

fix_tlp() {
  have tlp || { ok "TLP not installed, nothing to do"; return 0; }
  if [[ -f "$TLP_CONF" ]]; then ok "already excluded"; return 0; fi
  confirm "Tell TLP to leave Bluetooth alone (USB_EXCLUDE_BTUSB=1)?" || return 0
  mkdir -p "$(dirname "$TLP_CONF")"
  printf '# Installed by bt-fix. Remove with: sudo bash bt-fix.sh undo\nUSB_EXCLUDE_BTUSB=1\n' >"$TLP_CONF"
  fix_selinux_label "$TLP_CONF"
  tlp start >/dev/null 2>&1
  ok "TLP now skips Bluetooth"
}

fix_kernel_arg() {
  local arg="$1"
  have grubby || { warn "no grubby. Add '$arg' to the kernel command line by hand."; return 0; }
  if grubby --info=ALL 2>/dev/null | grep -q -- "$arg"; then ok "$arg already set"; return 0; fi
  confirm "Add kernel argument $arg to all kernels?" || return 0
  grubby --update-kernel=ALL --args="$arg" || { warn "grubby failed"; return 0; }
  mkdir -p "$STATE_DIR"
  grep -qsxF -- "$arg" "$KARGS_STATE" || echo "$arg" >>"$KARGS_STATE"
  ok "$arg added (takes effect after reboot)"
}

write_watchdog_bin() {
  {
    printf '#!/bin/bash\n# Installed by bt-fix %s. Remove with: sudo bash bt-fix.sh undo\n' "$VERSION"
    printf 'MAX_TRIES=%d\n' "$WATCHDOG_MAX_TRIES"
    cat <<'EOF'
COUNT_FILE=/run/bt-fix-watchdog.count

# Keep every btusb adapter awake, in case powertop or TLP flipped it back to auto.
for iface in /sys/bus/usb/drivers/btusb/*:*; do
  [ -w "$iface/../power/control" ] && echo on > "$iface/../power/control" 2>/dev/null
done

if ls /sys/class/bluetooth/hci* >/dev/null 2>&1; then
  rm -f "$COUNT_FILE"
  exit 0
fi

# Give up until next boot after MAX_TRIES, so a dead or BIOS-disabled adapter doesn't loop forever.
tries=$(cat "$COUNT_FILE" 2>/dev/null || echo 0)
[ "$tries" -ge "$MAX_TRIES" ] && exit 0
echo $((tries + 1)) > "$COUNT_FILE"
logger -t bt-fix-watchdog "no Bluetooth controller (try $((tries + 1))/$MAX_TRIES), resetting it"

# If the chip is still on the bus but has no controller, re-enumerate it (a USB-level reset).
for iface in /sys/bus/usb/devices/*:*; do
  [ "$(cat "$iface/bInterfaceClass" 2>/dev/null)" = "e0" ] || continue
  dev="${iface%:*}"
  echo 0 > "$dev/authorized" 2>/dev/null
  sleep 1
  echo 1 > "$dev/authorized" 2>/dev/null
  break
done

modprobe -r btusb 2>/dev/null
sleep 2
modprobe btusb
sleep 3
systemctl restart bluetooth
EOF
  } >"$WATCHDOG_BIN"
  chmod 755 "$WATCHDOG_BIN"
}

write_watchdog_units() {
  cat >"$UNIT_DIR/$WATCHDOG_NAME.service" <<EOF
[Unit]
Description=bt-fix: bring Bluetooth back if the adapter disappears

[Service]
Type=oneshot
ExecStart=$WATCHDOG_BIN
LogLevelMax=notice
EOF
  cat >"$UNIT_DIR/$WATCHDOG_NAME.timer" <<EOF
[Unit]
Description=bt-fix: check Bluetooth every $WATCHDOG_EVERY

[Timer]
OnBootSec=60s
OnUnitActiveSec=$WATCHDOG_EVERY
AccuracySec=5s

[Install]
WantedBy=timers.target
EOF
}

fix_watchdog() {
  if systemctl is-enabled --quiet "$WATCHDOG_NAME.timer" 2>/dev/null; then ok "already running"; return 0; fi
  confirm "Install a watchdog that resets Bluetooth automatically when it vanishes (checks every $WATCHDOG_EVERY)?" || return 0
  write_watchdog_bin
  write_watchdog_units
  fix_selinux_label "$WATCHDOG_BIN" "$UNIT_DIR/$WATCHDOG_NAME.service" "$UNIT_DIR/$WATCHDOG_NAME.timer"
  systemctl daemon-reload
  systemctl enable --now "$WATCHDOG_NAME.timer" && ok "watchdog running" || warn "could not start the watchdog timer"
}

apply_now() {
  confirm "Reload the Bluetooth driver now so the changes apply without a reboot?" || return 0
  modprobe -r btusb 2>/dev/null || warn "btusb is busy, a reboot will apply the changes"
  modprobe btusb || warn "modprobe btusb failed"
  sleep 3
  systemctl restart bluetooth 2>/dev/null
  have rfkill && rfkill unblock bluetooth 2>/dev/null
  have bluetoothctl && timeout "$CMD_TIMEOUT" bluetoothctl power on >/dev/null 2>&1
  if ls /sys/class/bluetooth/hci* >/dev/null 2>&1; then ok "controller is up"; else warn "no controller yet, do the power drain below"; fi
}

print_manual_steps() {
  cat <<EOF

${C_BLD}Things the script can't do for you:${C_OFF}
  1. Full power drain. This clears a stuck chip, and a normal reboot does NOT:
     shut down, unplug the charger, hold the power button 30-60 s, boot.
  2. If Windows is on this laptop too: turn off Fast Startup
     (Control Panel > Power Options > Choose what the power buttons do).
  3. BIOS: make sure Bluetooth/wireless is enabled, and update the BIOS from MSI's support page.
  4. Check the Fn airplane-mode key isn't toggled.
  5. Still dropping after a reboot? Pick an older kernel in the boot menu. If it works there,
     it's a kernel regression: report it at bugzilla.redhat.com with the report file.

Reboot now, then run 'sudo bash bt-fix.sh' again to confirm.
To revert everything: sudo bash bt-fix.sh undo
EOF
}

do_fix() {
  printf '\n%sApplying fixes%s (each asks first)\n' "$C_BLD" "$C_OFF"
  step "Unblock Bluetooth";                 fix_rfkill
  step "Bluetooth service";                 fix_service
  step "Firmware";                          fix_firmware
  step "Stop btusb autosuspend";            fix_btusb_option
  step "Keep the adapter awake (udev)";     fix_udev_rule
  step "TLP";                               fix_tlp
  step "Kernel argument";                   fix_kernel_arg "$KARG_BTUSB"
  if ((AGGRESSIVE)); then
    step "Disable USB autosuspend for all devices"; fix_kernel_arg "$KARG_USBCORE"
  fi
  step "Auto-recovery watchdog";            fix_watchdog
  step "Apply now";                         apply_now
  print_manual_steps
}

# ---------------------------------------------------------------- monitor / undo

do_monitor() {
  have journalctl || die "monitor needs journalctl"
  info "Watching. Leave this open until Bluetooth drops, then send a screenshot. Ctrl+C to stop."
  journalctl -kf -n 0 --no-pager 2>/dev/null | grep --line-buffered -iE "$LOG_PATTERN" &
  trap 'kill $(jobs -p) 2>/dev/null; printf "\n"; exit 0' INT TERM
  local was="" now
  while :; do
    if ls /sys/class/bluetooth/hci* >/dev/null 2>&1; then now="up"; else now="GONE"; fi
    if [[ "$now" != "$was" ]]; then
      if [[ "$now" == "up" ]]; then ok "$(date +%T) Bluetooth controller present"
      else printf '%s!! %s Bluetooth controller GONE%s\n' "$C_RED" "$(date +%T)" "$C_OFF"; fi
      was="$now"
    fi
    sleep 1
  done
}

remove_kernel_args() {
  [[ -f "$KARGS_STATE" ]] || return 0
  have grubby || { warn "grubby missing, remove these kernel args by hand: $(tr '\n' ' ' <"$KARGS_STATE")"; return 0; }
  local arg
  while read -r arg; do
    [[ -n "$arg" ]] || continue
    grubby --update-kernel=ALL --remove-args="$arg" && ok "removed kernel argument $arg"
  done <"$KARGS_STATE"
}

do_undo() {
  info "This removes everything bt-fix added (firmware packages stay installed)."
  confirm "Go ahead?" || exit 0
  systemctl disable --now "$WATCHDOG_NAME.timer" >/dev/null 2>&1
  rm -f "$UNIT_DIR/$WATCHDOG_NAME.service" "$UNIT_DIR/$WATCHDOG_NAME.timer" "$WATCHDOG_BIN" /run/bt-fix-watchdog.count
  systemctl daemon-reload
  rm -f "$MODPROBE_CONF" "$UDEV_RULE" "$TLP_CONF"
  udevadm control --reload 2>/dev/null
  have tlp && tlp start >/dev/null 2>&1
  remove_kernel_args
  rm -rf "$STATE_DIR"
  ok "done. Reboot to get back to the original behaviour."
}

main() {
  parse_args "$@"
  require_root "$@"
  case "$MODE" in
    diagnose) do_diagnose ;;
    fix)      do_diagnose; do_fix ;;
    monitor)  do_monitor ;;
    undo)     do_undo ;;
  esac
}

main "$@"
