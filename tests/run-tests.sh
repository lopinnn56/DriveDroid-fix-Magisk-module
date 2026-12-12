#!/usr/bin/env bash
#
# DriveDroid fix — offline test suite.
#
# Runs service.sh against a fake configfs tree, with getprop/setprop/pgrep/sleep
# stubbed out, so the attach/detach/restore logic can be verified without a phone.
#
# Usage: tests/run-tests.sh [path/to/service.sh]
#

set -uo pipefail

SERVICE=${1:-$(cd "$(dirname "$0")/.." && pwd)/service.sh}
[ -f "$SERVICE" ] || { echo "service.sh not found: $SERVICE" >&2; exit 1; }

PASS=0
FAIL=0
FAILED_NAMES=()

pass() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); FAILED_NAMES+=("$1"); printf '  FAIL %s\n' "$1"; [ -n "${2:-}" ] && printf '       %s\n' "$2"; }

assert_eq() { # name expected actual
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "expected [$2] got [$3]"; fi
}

assert_file() { # name path
  if [ -e "$2" ] || [ -L "$2" ]; then pass "$1"; else fail "$1" "missing $2"; fi
}

assert_no_file() { # name path
  if [ -e "$2" ] || [ -L "$2" ]; then fail "$1" "unexpected $2"; else pass "$1"; fi
}

assert_log() { # name pattern
  if grep -q -- "$2" "$T/state/fixdd.log" 2>/dev/null; then pass "$1"; else fail "$1" "log lacks [$2]"; fi
}

# ------------------------------------------------------------------ fake device
#
# A fresh sandbox per test: fake configfs gadget, fake /sys/class/udc, fake
# property store, fake process table, and stub binaries on PATH.

new_sandbox() {
  T=$(mktemp -d)
  mkdir -p "$T/bin" "$T/state" "$T/udc"
  echo "dummy_udc.0" >"$T/udc/dummy_udc.0"
  : >"$T/props"
  : >"$T/procs"

  # Fake gadget: one config with an existing MTP function linked as f1.
  mkdir -p "$T/gadget/g1/configs/b.1" "$T/gadget/g1/functions/ffs.mtp"
  : >"$T/gadget/g1/UDC"
  ln -s "$T/gadget/g1/functions/ffs.mtp" "$T/gadget/g1/configs/b.1/f1"

  cat >"$T/bin/getprop" <<EOF
#!/bin/sh
case "\$1" in
  sys.boot_completed) echo 1 ;;
  sys.usb.config) sed -n 's/^sys.usb.config=//p' "$T/props" | tail -n1 ;;
  sys.usb.controller) echo dummy_udc.0 ;;
  sys.usb.state) sed -n 's/^sys.usb.state=//p' "$T/props" | tail -n1 ;;
  *) sed -n "s/^\$1=//p" "$T/props" | tail -n1 ;;
esac
EOF

  # Emulates init: switching to an init-known config rebuilds the gadget links,
  # dropping anything init did not create (this is the vivo/Qualcomm behaviour).
  # Like real init, nothing happens when the value does not actually change.
  cat >"$T/bin/setprop" <<EOF
#!/bin/sh
_old=\$(sed -n "s/^\$1=//p" "$T/props" 2>/dev/null | tail -n1)
echo "\$1=\$2" >>"$T/props"
if [ "\$1" = "sys.usb.config" ] && [ "\$_old" != "\$2" ]; then
  C="$T/gadget/g1/configs/b.1"
  G="$T/gadget/g1"
  case "\$2" in
    mass_storage,adb)
      rm -f "\$C"/f1 "\$C"/f2 2>/dev/null
      ln -s "\$G/functions/ffs.adb" "\$C/f1" 2>/dev/null
      ln -s "\$G/functions/mass_storage.0" "\$C/f2" 2>/dev/null
      ;;
    mtp,adb|adb)
      rm -f "\$C"/f1 "\$C"/f2 2>/dev/null
      ln -s "\$G/functions/ffs.mtp" "\$C/f1" 2>/dev/null
      ;;
  esac
fi
EOF

  # pgrep -f PATTERN: succeeds when the pattern is present in the fake proc table.
  cat >"$T/bin/pgrep" <<EOF
#!/bin/sh
[ "\$1" = "-f" ] || exit 2
grep -q -- "\$2" "$T/procs" 2>/dev/null
EOF

  cat >"$T/bin/pidof" <<EOF
#!/bin/sh
grep -q -- "\$1" "$T/procs" 2>/dev/null
EOF

  # sleep must not slow the tests down.
  cat >"$T/bin/sleep" <<'EOF'
#!/bin/sh
exit 0
EOF

  chmod +x "$T/bin/"*

  # Fake vendor init scripts, so list_init_ms_configs() has something to read.
  mkdir -p "$T/vendor/etc/init/hw"
  cat >"$T/vendor/etc/init/hw/init.test.usb.rc" <<'RCEOF'
on property:sys.usb.config=mass_storage && property:sys.usb.configfs=1
    write /config/usb_gadget/g1/configs/b.1/strings/0x409/configuration "msc"

on property:sys.usb.config=mass_storage,adb && property:sys.usb.configfs=1
    symlink /config/usb_gadget/g1/functions/mass_storage.0 /config/usb_gadget/g1/configs/b.1/f2

on property:sys.usb.config=mtp,adb && property:sys.usb.configfs=1
    symlink /config/usb_gadget/g1/functions/ffs.mtp /config/usb_gadget/g1/configs/b.1/f1
RCEOF

  echo "sys.usb.config=mtp,adb" >>"$T/props"
  echo "sys.usb.state=mtp,adb" >>"$T/props"
}

run_service() { # extra VAR=value pairs...
  env PATH="$T/bin:$PATH" \
    GADGET_ROOT="$T/gadget" \
    UDC_CLASS="$T/udc" \
    STATE_DIR="$T/state" \
    MAX_TICKS="${MAX_TICKS:-6}" \
    POLL_INTERVAL=0 \
    BOOT_SETTLE=0 \
    LOG_LEVEL=2 \
    MODDIR="$T" \
    "$@" sh "$SERVICE" >"$T/out" 2>&1
  RUN_STATUS=$?
  if [ "$RUN_STATUS" -ne 0 ]; then
    printf '  note service exited %s\n' "$RUN_STATUS"
    sed -n '1,10p' "$T/out" | sed 's/^/       /'
  fi
}

app_on() { echo "com.softwarebakery.drivedroid" >>"$T/procs"; }
app_off() { : >"$T/procs"; }

cfg_links() {
  # shellcheck disable=SC2012  # the fake configfs only holds plain link names
  ls -1 "$T/gadget/g1/configs/b.1" 2>/dev/null | sort | tr '\n' ' ' | sed 's/ *$//'
}

# =============================================================== test scenarios

test_attach_when_app_runs() {
  new_sandbox
  app_on
  run_service
  assert_eq "attach: link created" \
    "f1 f2" "$(cfg_links)"
  assert_eq "attach: f2 points at mass_storage" \
    "$T/gadget/g1/functions/mass_storage.0" "$(readlink "$T/gadget/g1/configs/b.1/f2")"
  assert_eq "attach: pre-existing mtp link untouched" \
    "$T/gadget/g1/functions/ffs.mtp" "$(readlink "$T/gadget/g1/configs/b.1/f1")"
  assert_file "attach: mass_storage function created" "$T/gadget/g1/functions/mass_storage.0/lun.0"
  assert_eq "attach: gadget bound to UDC" "dummy_udc.0" "$(cat "$T/gadget/g1/UDC")"
  assert_log "attach: logged" "attached f2"
}

test_detach_restores_mtp() {
  new_sandbox
  app_on
  # Turn the app off halfway: run a first pass with the app alive, then a second
  # one with the app gone, sharing the same state directory.
  run_service
  app_off
  MAX_TICKS=3 run_service
  assert_eq "detach: mass_storage link removed" "f1" "$(cfg_links)"
  assert_eq "detach: mtp link still there" \
    "$T/gadget/g1/functions/ffs.mtp" "$(readlink "$T/gadget/g1/configs/b.1/f1")"
  assert_no_file "detach: our_link state cleared" "$T/state/our_link"
  assert_log "detach: logged" "detached"
}

test_no_app_no_touch() {
  new_sandbox
  app_off
  run_service
  assert_eq "idle: configuration untouched" "f1" "$(cfg_links)"
  assert_eq "idle: no mass_storage function created" "" \
    "$(find "$T/gadget/g1/functions" -maxdepth 1 -name 'mass_storage.*' 2>/dev/null)"
}

test_adopts_existing_link() {
  new_sandbox
  # DriveDroid itself already linked mass_storage as f3.
  mkdir -p "$T/gadget/g1/functions/mass_storage.0/lun.0"
  ln -s "$T/gadget/g1/functions/mass_storage.0" "$T/gadget/g1/configs/b.1/f3"
  app_on
  run_service
  assert_eq "adopt: no duplicate link created" "f1 f3" "$(cfg_links)"
  assert_eq "adopt: our_link recorded" "f3" "$(cat "$T/state/our_link" 2>/dev/null)"
}

test_custom_prefix() {
  new_sandbox
  # Some ROMs name the links "function0", "function1", ...
  rm -f "$T/gadget/g1/configs/b.1/f1"
  ln -s "$T/gadget/g1/functions/ffs.mtp" "$T/gadget/g1/configs/b.1/function0"
  app_on
  run_service
  assert_eq "prefix: next link follows the device naming" "function0 function1" "$(cfg_links)"
}

test_samsung_mass_storage_name() {
  new_sandbox
  # Some Samsung kernels expose mass_storage.usb0 instead of mass_storage.0.
  mkdir -p "$T/gadget/g1/functions/mass_storage.usb0/lun.0"
  app_on
  run_service
  assert_eq "samsung: existing function reused" \
    "$T/gadget/g1/functions/mass_storage.usb0" "$(readlink "$T/gadget/g1/configs/b.1/f2")"
}

test_stale_link_cleaned_after_reboot() {
  new_sandbox
  # Our link survived a reboot, the app is not running.
  mkdir -p "$T/gadget/g1/functions/mass_storage.0/lun.0"
  ln -s "$T/gadget/g1/functions/mass_storage.0" "$T/gadget/g1/configs/b.1/f2"
  echo "f2" >"$T/state/our_link"
  app_off
  run_service
  assert_eq "reboot: stale link removed" "f1" "$(cfg_links)"
}

test_empty_config_rebuilt() {
  new_sandbox
  # No links at all: init never built a configuration.
  rm -f "$T/gadget/g1/configs/b.1/f1"
  app_on
  run_service
  assert_eq "empty: attach still succeeds" \
    "$T/gadget/g1/functions/mass_storage.0" "$(readlink "$T/gadget/g1/configs/b.1/f1")"
}

test_no_gadget_is_survivable() {
  new_sandbox
  app_on
  rm -rf "$T/gadget"
  run_service
  assert_eq "no gadget: service exits cleanly" "0" "$RUN_STATUS"
  assert_log "no gadget: logged" "no usb_gadget"
}

test_auto_restore_off() {
  new_sandbox
  app_on
  run_service
  app_off
  MAX_TICKS=3 run_service AUTO_RESTORE=0
  assert_eq "no-restore: link still removed" "f1" "$(cfg_links)"
  assert_log "no-restore: logged" "AUTO_RESTORE=0"
}

test_multiple_mass_storage_functions() {
  new_sandbox
  # Real devices (e.g. SM-A032F) expose several: the choice must be stable.
  mkdir -p "$T/gadget/g1/functions/mass_storage.0/lun.0" \
           "$T/gadget/g1/functions/mass_storage.1/lun.0"
  app_on
  run_service
  assert_eq "multi: mass_storage.0 preferred" \
    "$T/gadget/g1/functions/mass_storage.0" "$(readlink "$T/gadget/g1/configs/b.1/f2")"
}

test_relative_symlink_restored() {
  new_sandbox
  # Real devices use relative targets like ../../../../usb_gadget/g1/functions/...
  rm -f "$T/gadget/g1/configs/b.1/f1"
  ln -s ../../functions/ffs.mtp "$T/gadget/g1/configs/b.1/f1"
  app_on
  run_service
  app_off
  MAX_TICKS=3 run_service
  assert_eq "relative: original target preserved" \
    "../../functions/ffs.mtp" "$(readlink "$T/gadget/g1/configs/b.1/f1")"
}


test_init_config_preferred() {
  new_sandbox
  # Point the script at the fake vendor init scripts.
  app_on
  run_service VENDOR_RC_GLOB="$T/vendor/etc/init/hw/*.rc"
  assert_eq "init-path: mass_storage linked by init config" \
    "$T/gadget/g1/functions/mass_storage.0" "$(readlink "$T/gadget/g1/configs/b.1/f2" 2>/dev/null)"
  assert_eq "init-path: adb kept alongside" \
    "$T/gadget/g1/functions/ffs.adb" "$(readlink "$T/gadget/g1/configs/b.1/f1" 2>/dev/null)"
  assert_log "init-path: logged" "attached via init config"
}

test_init_config_restores_on_exit() {
  new_sandbox
  app_on
  run_service VENDOR_RC_GLOB="$T/vendor/etc/init/hw/*.rc"
  app_off
  MAX_TICKS=3 run_service VENDOR_RC_GLOB="$T/vendor/etc/init/hw/*.rc"
  assert_eq "init-restore: mass_storage unlinked" "" \
    "$(readlink "$T/gadget/g1/configs/b.1/f2" 2>/dev/null)"
  assert_eq "init-restore: previous config reapplied" "mtp,adb" \
    "$(sed -n 's/^sys.usb.config=//p' "$T/props" | tail -n1)"
}

test_log_rotation() {
  new_sandbox
  app_off
  # Pre-fill the log beyond MAX_LOG_BYTES.
  head -c 4096 /dev/zero | tr '\0' 'x' >"$T/state/fixdd.log"
  MAX_TICKS=2 run_service MAX_LOG_BYTES=1024
  assert_file "rotate: old log kept as .1" "$T/state/fixdd.log.1"
}

test_description_updated() {
  new_sandbox
  printf 'id=fixdd\nversion=v9.9\ndescription=old text\n' >"$T/module.prop"
  app_on
  run_service
  if grep -q '^description=.*v9.9.*Active' "$T/module.prop"; then
    pass "description: mirrors the active state"
  else
    fail "description: mirrors the active state" "$(cat "$T/module.prop")"
  fi
}

# ============================================================== driver

main() {
  printf 'service.sh: %s\n\n' "$SERVICE"
  for t in \
    test_attach_when_app_runs \
    test_detach_restores_mtp \
    test_no_app_no_touch \
    test_adopts_existing_link \
    test_custom_prefix \
    test_samsung_mass_storage_name \
    test_stale_link_cleaned_after_reboot \
    test_empty_config_rebuilt \
    test_multiple_mass_storage_functions \
    test_relative_symlink_restored \
    test_init_config_preferred \
    test_init_config_restores_on_exit \
    test_no_gadget_is_survivable \
    test_auto_restore_off \
    test_log_rotation \
    test_description_updated
  do
    printf '%s\n' "$t"
    "$t"
  done

  printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
  if [ "$FAIL" -gt 0 ]; then
    printf 'failed: %s\n' "${FAILED_NAMES[*]}"
    return 1
  fi
  return 0
}

main
