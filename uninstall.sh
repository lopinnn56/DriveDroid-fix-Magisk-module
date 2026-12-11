#!/system/bin/sh
#
# DriveDroid fix — Magisk uninstall hook
# Published under GPLv3.
#
# Runs before Magisk removes the module directory. Make sure the USB gadget is
# left in a sane state, then drop the runtime state.
#

STATE_DIR=/data/adb/fixdd
LOG_FILE="$STATE_DIR/fixdd.log"

ui_print() { echo "$1"; }

# Stop the service loop if it is still alive, so it cannot re-add the link while
# we are removing it.
for _pid in $(pgrep -f 'fixdd/service.sh' 2>/dev/null); do
  kill "$_pid" 2>/dev/null
done
sleep 1

# Unlink mass_storage from every configuration that still points at it.
_removed=0
for _gadget in /config/usb_gadget/*; do
  [ -d "$_gadget/configs" ] || continue
  for _cfg in "$_gadget"/configs/*; do
    [ -d "$_cfg" ] || continue
    for _l in "$_cfg"/*; do
      [ -L "$_l" ] || continue
      _t=$(readlink "$_l" 2>/dev/null) || continue
      case $_t in
        *mass_storage*)
          rm -f "$_l" 2>/dev/null && _removed=$((_removed + 1))
          ;;
      esac
    done
  done
done

if [ "$_removed" -gt 0 ]; then
  ui_print "- Removed $_removed mass_storage link(s) from the USB gadget"
  # Let the framework rebuild its normal USB configuration.
  setprop sys.usb.configfs 0 2>/dev/null
  sleep 1
  setprop sys.usb.configfs 1 2>/dev/null
  setprop sys.usb.config mtp 2>/dev/null
fi

# Keep the log for one last look, but remove the rest of the runtime state.
if [ -f "$LOG_FILE" ]; then
  cp -f "$LOG_FILE" /data/local/tmp/fixdd-last.log 2>/dev/null &&
    ui_print "- Last log copied to /data/local/tmp/fixdd-last.log"
fi
rm -rf "$STATE_DIR" 2>/dev/null

ui_print "- DriveDroid fix removed. Reboot to fully restore stock USB behaviour."
