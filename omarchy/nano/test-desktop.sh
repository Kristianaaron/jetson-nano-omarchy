#!/bin/bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/lib-desktop.sh"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
user="$(id -un)"

mkdir -p "$T/fresh"; printf '%s\n' '-- Extra autostart processes.' > "$T/fresh/autostart.lua"
install_idle_blanking "$T/fresh" "$user" "$SCRIPT_DIR/files"
install_idle_blanking "$T/fresh" "$user" "$SCRIPT_DIR/files"
[[ "$(grep -c 'launch_on_start("hypridle")' "$T/fresh/autostart.lua")" == 1 ]] || { echo "FAIL fresh: autostart line count"; exit 1; }
cmp -s "$T/fresh/hypridle.conf" "$SCRIPT_DIR/files/user/hypr/hypridle.conf" || { echo "FAIL fresh: conf not installed"; exit 1; }
echo "PASS fresh home: conf installed, autostart line added once"

mkdir -p "$T/custom"; printf 'listener { timeout = 60 }\n' > "$T/custom/hypridle.conf"; : > "$T/custom/autostart.lua"
install_idle_blanking "$T/custom" "$user" "$SCRIPT_DIR/files"
grep -q 'timeout = 60' "$T/custom/hypridle.conf" || { echo "FAIL custom: user conf overwritten"; exit 1; }
echo "PASS existing hypridle.conf left alone"

install_idle_blanking "$T/missing" "$user" "$SCRIPT_DIR/files"
[[ ! -e "$T/missing" ]] || { echo "FAIL missing: created a config dir"; exit 1; }
echo "PASS no Hyprland config yet: nothing done"
