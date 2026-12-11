#!/system/bin/sh
#
# DriveDroid fix — Magisk installer hooks (sourced by util_functions.sh)
# Published under GPLv3.
#

# shellcheck disable=SC2034  # consumed by Magisk util_functions.sh
SKIPUNZIP=0

# --------------------------------------------------------------- sanity checks

if [ "$API" -lt 29 ]; then
  ui_print "! This module requires Android 10 (API 29) or newer."
  ui_print "! Detected API $API."
  abort "! Unsupported Android version"
fi

# configfs USB gadget support is the whole point of the module.
if [ ! -d /config/usb_gadget ]; then
  ui_print "! /config/usb_gadget is missing on this kernel."
  ui_print "! The module needs configfs USB gadget support."
  abort "! Unsupported kernel (no configfs USB gadget)"
fi

ui_print "- Android API $API"
ui_print "- configfs USB gadget detected"

# DriveDroid should be installed, but do not hard-fail: the user may install the
# app after the module, as documented in the README.
if pm list packages 2>/dev/null | grep -q 'com.softwarebakery.drivedroid'; then
  ui_print "- DriveDroid package found"
else
  ui_print "! DriveDroid is not installed yet."
  ui_print "! Install the app after rebooting; the module works either way."
fi

# ------------------------------------------------------------ device diagnostics

_udc=
for _u in /sys/class/udc/*; do [ -e "$_u" ] && _udc=${_u##*/} && break; done
ui_print "- UDC controller: ${_udc:-unknown}"

_gadget=
for _d in /config/usb_gadget/*; do
  [ -d "$_d/configs" ] && _gadget=$_d && break
done
ui_print "- Gadget: ${_gadget:-not found}"

# Some devices expose the mass_storage function under a different name
# (mass_storage.usb0 on some Samsung kernels). Report it, the service handles both.
_ms=
for _d in "${_gadget:-/config/usb_gadget/g1}"/functions/mass_storage.*; do
  [ -d "$_d" ] && _ms=$_d && break
done
ui_print "- mass_storage function: ${_ms:-will be created at runtime}"

# ------------------------------------------------------------------ installation

ui_print "- Installing service scripts"

set_perm_recursive "$MODPATH" 0 0 0755 0644

# Executables must stay executable after Magisk copies the module tree.
for _f in service.sh customize.sh uninstall.sh action.sh; do
  [ -f "$MODPATH/$_f" ] && set_perm "$MODPATH/$_f" 0 0 0755
done

# Ship a commented config template outside the module dir, so module updates
# never clobber the user's settings.
if [ -f "$MODPATH/config.sample" ]; then
  if [ ! -f /data/adb/fixdd/config.sh ]; then
    mkdir -p /data/adb/fixdd 2>/dev/null
    cp -f "$MODPATH/config.sample" /data/adb/fixdd/config.sh 2>/dev/null
    set_perm /data/adb/fixdd/config.sh 0 0 0644
    ui_print "- Config template written to /data/adb/fixdd/config.sh"
  else
    ui_print "- Keeping existing /data/adb/fixdd/config.sh"
  fi
fi

# Remove the template from the installed module: it is only an installer asset.
rm -f "$MODPATH/config.sample" 2>/dev/null

ui_print "- Done. Reboot to activate the module."
