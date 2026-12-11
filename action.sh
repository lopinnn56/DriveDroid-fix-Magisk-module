#!/system/bin/sh
#
# DriveDroid fix — Magisk action button (Magisk 27+ "Action" in the module card)
# Published under GPLv3.
#
# Prints a short status report and, when DriveDroid is not running, clears a
# stale mass_storage link.
#

STATE_DIR=/data/adb/fixdd
LOG_FILE="$STATE_DIR/fixdd.log"
OUR_LINK_FILE="$STATE_DIR/our_link"

echo "=== DriveDroid fix ==="

if pgrep -f 'fixdd/service.sh' >/dev/null 2>&1; then
  echo "service : running (pid $(pgrep -f 'fixdd/service.sh' | head -n1))"
else
  echo "service : NOT running - reboot the device"
fi

_udc=
for _u in /sys/class/udc/*; do [ -e "$_u" ] && _udc=${_u##*/} && break; done
echo "udc     : ${_udc:-unknown}"

_gadget=
for _d in /config/usb_gadget/*; do
  [ -d "$_d/configs" ] && _gadget=$_d && break
done
echo "gadget  : ${_gadget:-not found}"

_cfg=
[ -n "$_gadget" ] && for _d in "$_gadget"/configs/*; do
  [ -d "$_d" ] && _cfg=$_d && break
done
echo "config  : ${_cfg:-not found}"

if [ -n "$_cfg" ]; then
  echo "links   :"
  for _l in "$_cfg"/*; do
    [ -L "$_l" ] || continue
    echo "  ${_l##*/} -> $(readlink "$_l" 2>/dev/null)"
  done
fi

if pgrep -f 'softwarebakery.drivedroid' >/dev/null 2>&1; then
  echo "app     : DriveDroid is running"
else
  echo "app     : DriveDroid is not running"
fi

echo "usb     : config=$(getprop sys.usb.config) state=$(getprop sys.usb.state)"

# Clear a link left behind by a previous boot.
if ! pgrep -f 'softwarebakery.drivedroid' >/dev/null 2>&1 &&
  [ -f "$OUR_LINK_FILE" ] && [ -n "$_cfg" ]; then
  _our=$(cat "$OUR_LINK_FILE" 2>/dev/null)
  if [ -n "$_our" ] && [ -e "$_cfg/$_our" ]; then
    rm -f "$_cfg/$_our" 2>/dev/null &&
      echo "cleanup : removed stale link $_our"
  fi
fi

echo ""
echo "--- last log lines ---"
if [ -f "$LOG_FILE" ]; then
  tail -n 15 "$LOG_FILE"
else
  echo "(no log yet)"
fi
