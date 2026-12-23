#!/bin/zsh

# A fail-closed wrapper for physical-iPhone performance recordings.
# It never overwrites a trace and never calls a recording valid until xctrace
# can export its table of contents. Do not manually interrupt this process.

set -euo pipefail

# No defaults: `make phone-trace` passes the paired phone and the installed app's identifier.
readonly device_id="${DEN_PHONE_UDID:-}"
readonly process_name="${DEN_PHONE_PROCESS_NAME:-Den}"
readonly bundle_id="${DEN_PHONE_BUNDLE_ID:-}"
readonly mode="${1:-}"

usage() {
  print -u2 "usage: $0 validate [output-directory] [time-profiler|activity-monitor|power-profiler] | record <seconds> <output-directory> [time-profiler|activity-monitor|power-profiler] | record-launch <seconds> <output-directory> [time-profiler|activity-monitor|power-profiler]"
  exit 64
}

resolve_xctrace_device() {
  local listing section=other line without_id name identifier
  local -a entry_names entry_identifiers entry_sections matches
  if ! listing="$(xcrun xctrace list devices)"; then
    print -u2 "could not list xctrace devices"
    return 69
  fi

  while IFS= read -r line; do
    if [[ "$line" == "== Devices ==" ]]; then
      section=online
      continue
    elif [[ "$line" == "== Devices Offline ==" ]]; then
      section=offline
      continue
    elif [[ "$line" != "${line#== }" ]]; then
      section=other
      continue
    elif [[ -z "$line" ]]; then
      continue
    fi
    # xctrace advertises selectors as NAME (OS VERSION) (ID). Remove fields
    # from the right so parentheses that belong to NAME are retained. Only a
    # online physical-device section can satisfy the configured selector,
    # while all sections participate in the final selector-name uniqueness
    # check. Offline devices are parsed only so they can fail clearly.
    [[ "$line" == *" ("*")" ]] || continue
    identifier="${line##* \(}"
    identifier="${identifier%\)}"
    without_id="${line% \(*}"
    if [[ "$without_id" =~ '^(.*) \([0-9]+([.][0-9]+)*\)$' ]]; then
      name="$match[1]"
    else
      continue
    fi
    entry_names+=("$name")
    entry_identifiers+=("$identifier")
    entry_sections+=("$section")
  done <<< "$listing"

  local selector selector_kind
  if [[ -n "${DEN_PHONE_XCTRACE_DEVICE:-}" ]]; then
    selector="$DEN_PHONE_XCTRACE_DEVICE"
    selector_kind="xctrace device name"
  else
    if [[ -z "$device_id" ]]; then
      print -u2 "set DEN_PHONE_UDID to the phone's identifier (make tv-devices lists it) or DEN_PHONE_XCTRACE_DEVICE"
      return 64
    fi
    selector="$device_id"
    selector_kind="phone UDID"
  fi

  local index
  for (( index = 1; index <= ${#entry_names}; index++ )); do
    if [[ -n "${DEN_PHONE_XCTRACE_DEVICE:-}" ]]; then
      [[ "$entry_names[$index]" == "$selector" ]] && matches+=("$index")
    elif [[ "$entry_sections[$index]" != other && "$entry_identifiers[$index]" == "$selector" ]]; then
      matches+=("$index")
    fi
  done

  if (( ${#matches} == 0 )); then
    print -u2 "configured $selector_kind is not advertised by xctrace: $selector"
    return 69
  fi
  if (( ${#matches} != 1 )); then
    print -u2 "configured $selector_kind has an ambiguous xctrace mapping: $selector"
    return 69
  fi

  index="$matches[1]"
  if [[ "$entry_sections[$index]" == offline ]]; then
    print -u2 "configured $selector_kind is offline in xctrace; unlock and wake the device, then wait for it to appear under Devices: $selector"
    return 69
  fi
  if [[ "$entry_sections[$index]" != online ]]; then
    print -u2 "configured $selector_kind is not an online physical xctrace device: $selector"
    return 69
  fi

  name="$entry_names[$index]"
  local count=0 candidate
  for candidate in "${entry_names[@]}"; do
    [[ "$candidate" == "$name" ]] && (( count += 1 ))
  done
  if (( count != 1 )); then
    print -u2 "xctrace device name is ambiguous; ensure physical device names are unique: $name"
    return 69
  fi
  print -r -- "$name"
}

case "$mode" in
  validate)
    (( $# <= 3 )) || usage
    readonly duration=5
    readonly output_dir="${2:-$(mktemp -d /tmp/den-trace-validation.XXXXXX)}"
    readonly preset="${3:-time-profiler}"
    ;;
  record|record-launch)
    (( $# == 3 || $# == 4 )) || usage
    readonly duration="$2"
    readonly output_dir="$3"
    readonly preset="${4:-time-profiler}"
    [[ "$duration" == <5-600> ]] || {
      print -u2 "duration must be an integer from 5 through 600 seconds"
      exit 64
    }
    ;;
  *) usage ;;
esac

if [[ "$mode" == "record-launch" && -z "$bundle_id" ]]; then
  print -u2 "set DEN_PHONE_BUNDLE_ID to the installed app's bundle identifier"
  exit 64
fi

case "$preset" in
  time-profiler)
    readonly template="Time Profiler"
    record_configuration=(
      --template "$template"
      --instrument "Hitches"
      --instrument "Core Animation FPS"
      --instrument "os_signpost"
    )
    ;;
  activity-monitor)
    readonly template="Activity Monitor"
    record_configuration=(--template "$template")
    ;;
  power-profiler)
    readonly template="Power Profiler"
    record_configuration=(--template "$template")
    ;;
  *)
    print -u2 "unsupported trace preset: $preset"
    usage
    ;;
esac
readonly -a record_configuration

xctrace_device="$(resolve_xctrace_device)" || exit $?
readonly xctrace_device

readonly trace_path="$output_dir/phone-performance-${preset}.trace"
readonly toc_path="$output_dir/phone-performance-${preset}-toc.xml"
readonly marker_path="$output_dir/.${preset}.incomplete"

[[ ! -e "$output_dir" || -d "$output_dir" ]] || {
  print -u2 "output path is not a directory: $output_dir"
  exit 73
}
[[ ! -e "$trace_path" && ! -e "$toc_path" ]] || {
  print -u2 "refusing to overwrite an existing recording: $output_dir"
  exit 73
}

mkdir -p "$output_dir"
print -r -- "recording has not passed TOC export" > "$marker_path"

print -u2 "Recording for ${duration}s; let the time limit stop and finalize xctrace. Do not interrupt it."
if [[ "$mode" == "record-launch" ]]; then
  target=(--launch -- "$bundle_id")
else
  target=(--attach "$process_name")
fi
xcrun xctrace record \
  "${record_configuration[@]}" \
  --device "$xctrace_device" \
  --time-limit "${duration}s" \
  --output "$trace_path" \
  --no-prompt \
  "${target[@]}"

xcrun xctrace export --input "$trace_path" --toc --output "$toc_path"
[[ -s "$toc_path" ]] || {
  print -u2 "trace export produced no table of contents"
  exit 65
}

rm "$marker_path"
print -r -- "TRACE_VALID=$trace_path"
print -r -- "TRACE_TOC=$toc_path"
