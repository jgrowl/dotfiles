#!/bin/sh
# Print this machine's hardware facts as JSON. Shared by chezmoi
# (.chezmoi.toml.tmpl) and ansible (roles/machine_facts) so both make the same
# per-machine decisions without hostnames in the repository.
#
# GPUs are counted regardless of driver binding, so a card bound to vfio-pci
# for VM passthrough still reports its vendor.
#
# Output shape:
#   {"gpu":{"vendors":["amd","nvidia"],"amd":true,"nvidia":true,"intel":false,
#           "primary":"amd","primary_drm":"/dev/dri/by-path/pci-...-card",
#           "drm_count":2},
#    "cpu":{"vendor":"amd"},"virt":"none"}
set -eu

vendor_name() {
  case "$1" in
    0x1002) echo amd ;;
    0x10de) echo nvidia ;;
    0x8086) echo intel ;;
    *) echo other ;;
  esac
}

vendors=""
primary=""
primary_drm=""
first_drm=""
first_drm_vendor=""
drm_count=0

for dev in /sys/bus/pci/devices/*; do
  [ -r "$dev/class" ] || continue
  case "$(cat "$dev/class")" in
    0x0300*|0x0302*|0x0380*) ;; # VGA, 3D, other display controller
    *) continue ;;
  esac
  name="$(vendor_name "$(cat "$dev/vendor")")"
  case " $vendors " in
    *" $name "*) ;;
    *) vendors="$vendors $name" ;;
  esac

  drm=""
  addr="$(basename "$dev")"
  if [ -e "/dev/dri/by-path/pci-$addr-card" ]; then
    drm="/dev/dri/by-path/pci-$addr-card"
    drm_count=$((drm_count + 1))
    if [ -z "$first_drm" ]; then
      first_drm="$drm"
      first_drm_vendor="$name"
    fi
  fi

  if [ -r "$dev/boot_vga" ] && [ "$(cat "$dev/boot_vga")" = 1 ]; then
    primary="$name"
    primary_drm="$drm"
  fi
done

# Without a boot_vga card, fall back to the first GPU with a DRM node.
if [ -z "$primary" ]; then
  primary="$first_drm_vendor"
  primary_drm="$first_drm"
fi

has() {
  case " $vendors " in *" $1 "*) echo true ;; *) echo false ;; esac
}

cpu_vendor=other
if grep -q '^vendor_id.*AuthenticAMD' /proc/cpuinfo 2>/dev/null; then
  cpu_vendor=amd
elif grep -q '^vendor_id.*GenuineIntel' /proc/cpuinfo 2>/dev/null; then
  cpu_vendor=intel
fi

virt="$(systemd-detect-virt 2>/dev/null || true)"
[ -n "$virt" ] || virt=none

vendor_json=""
for v in $vendors; do
  vendor_json="$vendor_json${vendor_json:+,}\"$v\""
done

printf '{"gpu":{"vendors":[%s],"amd":%s,"nvidia":%s,"intel":%s,"primary":"%s","primary_drm":"%s","drm_count":%d},"cpu":{"vendor":"%s"},"virt":"%s"}\n' \
  "$vendor_json" "$(has amd)" "$(has nvidia)" "$(has intel)" \
  "$primary" "$primary_drm" "$drm_count" "$cpu_vendor" "$virt"
