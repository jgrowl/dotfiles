#!/usr/bin/env bash
# Waybar custom/gpu module: usage for every GPU the host drives.
#
# AMD (amdgpu) is read from sysfs; NVIDIA from nvidia-smi. Cards bound to
# vfio-pci for passthrough have no DRM node and are skipped. The boot GPU is
# listed first; its usage sets the bar icon.
#
# Output: {"text": "7% 62%", "tooltip": "...", "class": "gpu", "percentage": 7}

set -u

TOP_N=4

json_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  printf '%s' "$s"
}

# Name from lspci, e.g. "Navi 48 [Radeon RX 9070 XT]".
gpu_name() {
  local addr="$1" name
  name="$(lspci -mm -s "$addr" 2>/dev/null | awk -F'"' '{ print $6 }')"
  printf '%s' "${name:-$addr}"
}

read_file() {
  cat "$1" 2>/dev/null
}

# Hwmon temperature by label (edge, junction, mem), in degC.
amd_temp() {
  local hwmon="$1" label="$2" f
  for f in "$hwmon"/temp*_label; do
    [[ -r "$f" && "$(read_file "$f")" == "$label" ]] || continue
    echo $(( $(read_file "${f%_label}_input") / 1000 ))
    return
  done
}

# Sets: busy, report (tooltip block)
amd_gpu() {
  local dev="$1" addr="$2" hwmon vram_used vram_total power_uw sclk edge junction
  busy="$(read_file "$dev/gpu_busy_percent")"
  busy="${busy:-0}"
  vram_used=$(( $(read_file "$dev/mem_info_vram_used" || echo 0) / 1048576 ))
  vram_total=$(( $(read_file "$dev/mem_info_vram_total" || echo 0) / 1048576 ))
  hwmon="$(ls -d "$dev"/hwmon/hwmon* 2>/dev/null | head -n1)"
  edge="$(amd_temp "$hwmon" edge)"
  junction="$(amd_temp "$hwmon" junction)"
  power_uw="$(read_file "$hwmon/power1_average" || read_file "$hwmon/power1_input")"
  sclk="$(awk '/\*/ { print $2 }' "$dev/pp_dpm_sclk" 2>/dev/null)"

  report="$(gpu_name "$addr")
Usage: ${busy}%
VRAM: ${vram_used} / ${vram_total} MiB"
  [[ -n "$edge" ]] && report+=$'\n'"Temp: ${edge} degC (junction ${junction:-?} degC)"
  [[ -n "$sclk" ]] && report+=$'\n'"Clock: ${sclk%[Mm][Hh][Zz]} MHz"
  [[ -n "$power_uw" ]] && report+=$'\n'"Power: $(( power_uw / 1000000 )) W"
}

# Sets: busy, report. $1 is the sysfs PCI address, e.g. 0000:0f:00.0.
nvidia_gpu() {
  local addr="$1" line idx util mem_used mem_total temp clock power name procs
  # nvidia-smi prints bus IDs with an 8-digit domain (00000000:0F:00.0); match
  # on the last 12 characters, case-insensitively, against the sysfs address.
  line="$(nvidia-smi \
    --query-gpu=pci.bus_id,index,utilization.gpu,memory.used,memory.total,temperature.gpu,clocks.current.graphics,power.draw,name \
    --format=csv,noheader,nounits 2>/dev/null |
    awk -F', *' -v a="$addr" 'tolower(substr($1, length($1) - 11)) == tolower(a) { print; exit }')"
  if [[ -z "$line" ]]; then
    busy=0
    report="$(gpu_name "$addr")"$'\n'"No data from nvidia-smi"
    return
  fi
  IFS=',' read -r _ idx util mem_used mem_total temp clock power name <<<"$line"
  idx="${idx// /}"
  util="${util// /}"; mem_used="${mem_used// /}"; mem_total="${mem_total// /}"
  temp="${temp// /}"; clock="${clock// /}"; power="${power// /}"
  name="${name# }"
  busy="${util:-0}"

  report="${name}
Usage: ${util}%
VRAM: ${mem_used} / ${mem_total} MiB
Temp: ${temp} degC
Clock: ${clock} MHz
Power: ${power} W"

  # Top processes by GPU memory, with SM/memory utilization from pmon.
  procs="$(
    nvidia-smi --id="$idx" --query-compute-apps=pid,process_name,used_gpu_memory \
      --format=csv,noheader,nounits 2>/dev/null |
      awk -F', *' 'NF >= 3 && $3 ~ /^[0-9]+$/ { print $3 "|" $1 "|" $2 }' |
      sort -t'|' -k1,1nr | head -n "$TOP_N"
  )"
  if [[ -n "$procs" ]]; then
    local pmon used pid pname sm pmem
    pmon="$(nvidia-smi pmon -i "$idx" -c 1 -s um 2>/dev/null |
      awk '$1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ { print $2 "|" $4 "|" $5 }')"
    report+=$'\n'"Top processes:"
    while IFS='|' read -r used pid pname; do
      IFS='|' read -r _ sm pmem < <(awk -F'|' -v p="$pid" '$1 == p { print; exit }' <<<"$pmon")
      report+=$'\n'"  ${pid} $(basename "$pname"): ${used} MiB | SM ${sm:-?}% | MEM ${pmem:-?}%"
    done <<<"$procs"
  fi
}

texts=()
reports=()
primary_busy=""

# Boot GPU first, then the rest in card order.
cards=()
for card in /sys/class/drm/card[0-9]*; do
  [[ "$card" =~ /card[0-9]+$ ]] || continue
  if [[ "$(read_file "$card/device/boot_vga")" == 1 ]]; then
    cards=("$card" "${cards[@]}")
  else
    cards+=("$card")
  fi
done

for card in "${cards[@]}"; do
  dev="$(readlink -f "$card/device")"
  addr="$(basename "$dev")"
  driver="$(basename "$(readlink "$dev/driver" 2>/dev/null)")"
  case "$driver" in
    amdgpu) amd_gpu "$dev" "$addr" ;;
    nvidia) nvidia_gpu "$addr" ;;
    *) continue ;;
  esac
  texts+=("${busy}%")
  reports+=("$report")
  [[ -z "$primary_busy" ]] && primary_busy="$busy"
done

if ((${#texts[@]} == 0)); then
  printf '{"text":"N/A","tooltip":"No supported GPU found","class":"gpu","percentage":0}\n'
  exit 0
fi

tooltip=""
for r in "${reports[@]}"; do
  tooltip+="${tooltip:+$'\n\n'}${r}"
done

printf '{"text":"%s","tooltip":"%s","class":"gpu","percentage":%d}\n' \
  "$(json_escape "${texts[*]}")" "$(json_escape "$tooltip")" "${primary_busy:-0}"
