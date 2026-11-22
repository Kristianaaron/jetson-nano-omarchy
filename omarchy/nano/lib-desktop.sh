#!/bin/bash

# install_idle_blanking HYPR_DIR USER FILES_DIR: add hypridle's screen blanking to a user's Hyprland
# config once. An existing hypridle.conf is the user's and is left alone; the autostart line is added
# only if absent, so running provisioning again changes nothing.
install_idle_blanking() {
  local hypr="$1" user="$2" files="$3"
  [[ -d "$hypr" ]] || return 0
  if [[ ! -f "$hypr/hypridle.conf" ]]; then
    install -o "$user" -g "$user" -m 0644 "$files/user/hypr/hypridle.conf" "$hypr/hypridle.conf"
  fi
  if [[ -f "$hypr/autostart.lua" ]] && ! grep -q 'launch_on_start("hypridle")' "$hypr/autostart.lua"; then
    printf '%s\n' '-- Jetson Nano: blank the display when idle (hypridle.conf).' 'o.launch_on_start("hypridle")' >> "$hypr/autostart.lua"
  fi
}
