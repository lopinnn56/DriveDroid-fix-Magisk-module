#!/system/bin/sh
#
# DriveDroid fix — Magisk late_start service script
#
# Original idea:  mmtrt          (https://gist.github.com/mmtrt)
# Improved by:    Danil Vyazikov (https://github.com/overzero-git)
#                 barsikus007    (https://gist.github.com/barsikus007)
# Rewritten:      lopinnn56
#
# Published under GPLv3.
#
# WHY THIS EXISTS
#   DriveDroid needs the USB gadget function "mass_storage" linked into the active
#   USB configuration. Recent Android releases only build MTP/ADB there, so the
#   app silently fails to expose an image. This service watches the DriveDroid
#   process, links mass_storage while the app is alive, unlinks it afterwards and
#   puts the previous USB configuration back.
#
# WHAT CHANGED IN THIS REWRITE
#   * The gadget directory, configuration directory and link prefix are discovered
#     at runtime instead of being hardcoded to /config/usb_gadget/g1/configs/b.1/f1.
#   * The previous USB setup is snapshotted once per session and replayed instead
#     of being deleted and replaced by a hardcoded "f1 -> ffs.mtp".
#   * The other functions (MTP, ADB, ...) are never removed while attaching: the
#     gadget is simply rebound so the new function becomes visible.
#   * If the framework has meanwhile built a valid configuration of its own, it is
#     left alone instead of being overwritten with a stale snapshot.
#   * Failures are logged to /data/adb/fixdd/fixdd.log instead of being silent.
#   * The steady-state loop does not spawn helper processes on every tick.
#
# PATH OVERRIDES (used by the test suite, leave unset on a device):
#   GADGET_ROOT  default /config/usb_gadget
#   UDC_CLASS    default /sys/class/udc
#   STATE_DIR    default /data/adb/fixdd
#   MAX_TICKS    default 0 = run forever
#

if [ -z "${MODDIR:-}" ]; then
  MODDIR=${0%/*}
  [ -d "$MODDIR" ] || MODDIR=/data/adb/modules/fixdd
fi

GADGET_ROOT=${GADGET_ROOT:-/config/usb_gadget}
UDC_CLASS=${UDC_CLASS:-/sys/class/udc}
STATE_DIR=${STATE_DIR:-/data/adb/fixdd}

LOG_FILE="$STATE_DIR/fixdd.log"
SNAP_FILE="$STATE_DIR/snapshot.conf"
LINKS_FILE="$STATE_DIR/links"
OUR_LINK_FILE="$STATE_DIR/our_link"

# ------------------------------------------------------------------ user config
# Override any of these in /data/adb/fixdd/config.sh (survives module updates).
POLL_INTERVAL=${POLL_INTERVAL:-1}      # seconds between app-state checks
BOOT_SETTLE=${BOOT_SETTLE:-5}          # seconds to wait after boot_completed
IDLE_SCAN_EVERY=${IDLE_SCAN_EVERY:-15} # ticks between rescans while the app is closed
APP_PATTERN=${APP_PATTERN:-softwarebakery.drivedroid}  # matched against the cmdline
LOG_LEVEL=${LOG_LEVEL:-1}              # 0 = errors, 1 = state changes, 2 = verbose
AUTO_RESTORE=${AUTO_RESTORE:-1}        # restore the previous USB setup on app exit
REBIND_ON_ATTACH=${REBIND_ON_ATTACH:-1} # rebind the UDC so the new function shows up
USE_INIT_CONFIG=${USE_INIT_CONFIG:-1}   # prefer an init-provided mass_storage config
BIND_UDC=${BIND_UDC:-1}                # bind the gadget to a UDC if it came up unbound
FALLBACK_CONFIG=${FALLBACK_CONFIG-cdrom} # last-resort sys.usb.config ("" = off)
UPDATE_DESCRIPTION=${UPDATE_DESCRIPTION:-1} # mirror state into the Magisk module list
MAX_LOG_BYTES=${MAX_LOG_BYTES:-262144} # rotate the log once it grows past this size
MAX_TICKS=${MAX_TICKS:-0}              # 0 = run forever (tests use a small number)

# shellcheck source=/dev/null
[ -f "$STATE_DIR/config.sh" ] && . "$STATE_DIR/config.sh"

# ------------------------------------------------------------------------ utils

log() {
  _log_lvl=$1
  shift
  [ "$_log_lvl" -le "$LOG_LEVEL" ] 2>/dev/null || return 0
  printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >>"$LOG_FILE" 2>/dev/null
}

rotate_log() {
  [ -f "$LOG_FILE" ] || return 0
  _size=$(wc -c <"$LOG_FILE" 2>/dev/null)
  case $_size in '' | *[!0-9]*) _size=0 ;; esac
  [ "$_size" -gt "$MAX_LOG_BYTES" ] || return 0
  mv -f "$LOG_FILE" "$LOG_FILE.1" 2>/dev/null
}

# Mirror the state into the description shown by the Magisk app.
set_description() {
  [ "$UPDATE_DESCRIPTION" = "1" ] || return 0
  _prop="$MODDIR/module.prop"
  [ -f "$_prop" ] || return 0
  _ver=$(sed -n 's/^version=//p' "$_prop" 2>/dev/null | head -n1)
  _line="description=DriveDroid USB mounting works again! [${_ver:-?} · $1]"
  sed -i "s|^description=.*|$_line|" "$_prop" 2>/dev/null
}

# ------------------------------------------------------------------- configfs

GADGET=
CFGDIR=
ATTACHED=0
OUR_LINK=
SNAPSHOT_TAKEN=0
ATTACH_TRIES=0

discover_gadget() {
  for _d in "$GADGET_ROOT"/*; do
    [ -d "$_d/configs" ] || continue
    GADGET=$_d
    return 0
  done
  GADGET=
  return 1
}

discover_cfg() {
  [ -n "$GADGET" ] || return 1
  for _d in "$GADGET/configs/b.1" "$GADGET/configs/c.1" "$GADGET"/configs/*; do
    [ -d "$_d" ] || continue
    CFGDIR=$_d
    return 0
  done
  CFGDIR=
  return 1
}

# Directory of the mass_storage function (mass_storage.0, mass_storage.usb0, ...).
# Several devices expose more than one (e.g. mass_storage.0 and .1); prefer .0,
# then the lowest numeric suffix, so the choice is stable across boots.
find_ms_func() {
  [ -n "$GADGET" ] || return 1
  _best=
  for _d in "$GADGET"/functions/mass_storage.*; do
    [ -d "$_d" ] || continue
    if [ -z "$_best" ]; then
      _best=$_d
      continue
    fi
    case ${_d##*/} in
      mass_storage.0) _best=$_d ;;
      mass_storage.usb0) [ "$_best" = "$GADGET/functions/mass_storage.0" ] || _best=$_d ;;
    esac
  done
  [ -n "$_best" ] || return 1
  printf '%s\n' "$_best"
}

# True when a path is a symlink (possibly dangling) or exists.
link_exists() {
  [ -L "$1" ] || [ -e "$1" ]
}

# Name of the config-dir link pointing at mass_storage, if one exists.
find_ms_link() {
  [ -n "$CFGDIR" ] && [ -d "$CFGDIR" ] || return 1
  for _l in "$CFGDIR"/*; do
    [ -L "$_l" ] || continue
    _t=$(readlink "$_l" 2>/dev/null) || continue
    case $_t in
      *mass_storage*) printf '%s\n' "${_l##*/}"; return 0 ;;
    esac
  done
  return 1
}

# True when the configuration holds at least one non-mass_storage function,
# i.e. the framework built something usable and we must not fight it.
config_has_links() {
  [ -n "$CFGDIR" ] && [ -d "$CFGDIR" ] || return 1
  for _l in "$CFGDIR"/*; do
    [ -L "$_l" ] || continue
    _t=$(readlink "$_l" 2>/dev/null) || continue
    case $_t in
      *mass_storage*) continue ;;
      *) return 0 ;;
    esac
  done
  return 1
}

# Link prefix used by this device: "f" normally, "function" on some ROMs.
link_prefix() {
  _pre=
  if [ -n "$CFGDIR" ] && [ -d "$CFGDIR" ]; then
    for _l in "$CFGDIR"/*; do
      [ -L "$_l" ] || continue
      _n=${_l##*/}
      case $_n in
        *[0-9]*)
          _pre=${_n%%[0-9]*}
          break
          ;;
      esac
    done
  fi
  [ -n "$_pre" ] || _pre=f
  printf '%s\n' "$_pre"
}

next_link_name() {
  _pre=$(link_prefix)
  _max=0
  for _l in "$CFGDIR"/*; do
    [ -L "$_l" ] || continue
    _n=${_l##*/}
    _idx=${_n#"$_pre"}
    case $_idx in '' | *[!0-9]*) continue ;; esac
    [ "$_idx" -gt "$_max" ] && _max=$_idx
  done
  printf '%s%s\n' "$_pre" "$((_max + 1))"
}

udc_name() {
  [ -n "$GADGET" ] || return 1
  cat "$GADGET/UDC" 2>/dev/null
}

udc_controller() {
  _ctl=$(snap_value CONTROLLER)
  [ -n "$_ctl" ] || _ctl=$(getprop sys.usb.controller 2>/dev/null)
  if [ -z "$_ctl" ]; then
    for _u in "$UDC_CLASS"/*; do
      [ -e "$_u" ] || continue
      _ctl=${_u##*/}
      break
    done
  fi
  printf '%s\n' "$_ctl"
}

bind_udc() {
  [ "$BIND_UDC" = "1" ] || return 0
  [ -n "$(udc_name)" ] && return 0
  _ctl=$(udc_controller)
  if [ -z "$_ctl" ]; then
    log 1 "no UDC controller found, gadget stays unbound"
    return 1
  fi
  if echo "$_ctl" >"$GADGET/UDC" 2>/dev/null; then
    log 1 "bound gadget to UDC $_ctl"
    return 0
  fi
  log 1 "failed to bind UDC $_ctl"
  return 1
}

# Re-enumerate the gadget so a newly linked function becomes visible to the host.
# Existing links are left untouched.
rebind_gadget() {
  [ "$REBIND_ON_ATTACH" = "1" ] || return 0
  _ctl=$(udc_name)
  [ -n "$_ctl" ] || _ctl=$(udc_controller)
  if [ -z "$_ctl" ]; then
    log 1 "rebind skipped: unknown UDC controller"
    return 1
  fi
  if ! echo "" >"$GADGET/UDC" 2>/dev/null; then
    log 1 "rebind failed: cannot unbind UDC"
    return 1
  fi
  sleep 1
  if echo "$_ctl" >"$GADGET/UDC" 2>/dev/null; then
    log 2 "gadget rebound to $_ctl"
    return 0
  fi
  log 1 "rebind failed: cannot bind UDC $_ctl"
  return 1
}

# ---------------------------------------------------------------- snapshotting
# Captured once per attach session, replayed when the app goes away.

snapshot() {
  mkdir -p "$STATE_DIR" 2>/dev/null
  {
    printf 'GADGET=%s\n' "$GADGET"
    printf 'CFGDIR=%s\n' "$CFGDIR"
    printf 'UDC=%s\n' "$(udc_name)"
    printf 'USB_CONFIG=%s\n' "$(getprop sys.usb.config 2>/dev/null)"
    printf 'USB_STATE=%s\n' "$(getprop sys.usb.state 2>/dev/null)"
    printf 'CONTROLLER=%s\n' "$(getprop sys.usb.controller 2>/dev/null)"
  } >"$SNAP_FILE" 2>/dev/null

  : >"$LINKS_FILE"
  for _l in "$CFGDIR"/*; do
    [ -L "$_l" ] || continue
    _t=$(readlink "$_l" 2>/dev/null) || continue
    case $_t in *mass_storage*) continue ;; esac
    printf '%s\t%s\n' "${_l##*/}" "$_t" >>"$LINKS_FILE"
  done
  SNAPSHOT_TAKEN=1
  log 2 "snapshot taken: $(wc -l <"$LINKS_FILE" 2>/dev/null | tr -d ' ') link(s)"
}

snap_value() {
  [ -f "$SNAP_FILE" ] || return 1
  sed -n "s/^$1=//p" "$SNAP_FILE" 2>/dev/null | head -n1
}

restore_links() {
  [ -f "$LINKS_FILE" ] || return 1
  _restored=0
  while IFS='	' read -r _name _target; do
    [ -n "$_name" ] || continue
    [ -n "$_target" ] || continue
    link_exists "$CFGDIR/$_name" && continue
    if ln -s "$_target" "$CFGDIR/$_name" 2>/dev/null; then
      log 1 "restored link $_name -> $_target"
      _restored=$((_restored + 1))
    else
      log 1 "could not restore link $_name -> $_target"
    fi
  done <"$LINKS_FILE"
  [ "$_restored" -gt 0 ]
}

# Force the framework to build a gadget when the configuration is completely empty.
force_gadget_up() {
  [ -n "$FALLBACK_CONFIG" ] || return 1
  log 1 "requesting sys.usb.config=$FALLBACK_CONFIG to build the gadget"
  setprop sys.usb.configfs 1 2>/dev/null
  setprop sys.usb.config "$FALLBACK_CONFIG" 2>/dev/null
  _i=0
  while [ "$_i" -lt 20 ]; do
    sleep 1
    _i=$((_i + 1))
    discover_gadget && discover_cfg && return 0
  done
  return 1
}

# ------------------------------------------------- init-provided USB configs
#
# Most Qualcomm-based devices ship an init rule for a configuration that already
# contains mass_storage ("mass_storage" or "mass_storage,adb"). Asking init for
# that configuration is far more reliable than linking the function by hand:
# init owns the gadget, and it drops any link it did not create itself as soon as
# it rebuilds the configuration (observed on vivo/Qualcomm Android 16, where a
# hand-made link survives < 1 s).
#
# Manual linking is therefore only the fallback for devices without such a rule.

# List the sys.usb.config values that init knows about and that include
# mass_storage, most useful first. Reads the vendor init scripts read-only.
list_init_ms_configs() {
  _found=
  # VENDOR_RC_GLOB lets the test suite point this at a fake vendor tree.
  for _rc in ${VENDOR_RC_GLOB:-/vendor/etc/init/hw/*.rc /vendor/etc/init/*.rc /system/etc/init/*.rc}; do
    [ -f "$_rc" ] || continue
    while IFS= read -r _v; do
      case $_v in
        *mass_storage*) ;;
        *) continue ;;
      esac
      case " $_found " in
        *" $_v "*) continue ;;
      esac
      _found="$_found $_v"
    done <<EOF
$(sed -n 's/.*on property:sys\.usb\.config=\([a-z_,]*\).*/\1/p' "$_rc" 2>/dev/null)
EOF
  done

  # Prefer the combined config: it keeps ADB (and therefore our own shell) alive.
  for _v in $_found; do
    case $_v in mass_storage,adb) printf '%s\n' "$_v"; return 0 ;; esac
  done
  for _v in $_found; do
    case $_v in mass_storage) printf '%s\n' "$_v"; return 0 ;; esac
  done
  for _v in $_found; do
    printf '%s\n' "$_v"
    return 0
  done
  return 1
}

# Switch to an init-provided configuration that includes mass_storage.
# Returns 0 when the function ends up linked.
apply_init_config() {
  _cfg=$1
  [ -n "$_cfg" ] || return 1
  log 1 "asking init for sys.usb.config=$_cfg"
  setprop sys.usb.configfs 1 2>/dev/null
  setprop sys.usb.config "$_cfg" 2>/dev/null

  _i=0
  while [ "$_i" -lt 10 ]; do
    sleep 1
    _i=$((_i + 1))
    discover_gadget && discover_cfg
    _ms=$(find_ms_link) || _ms=
    if [ -n "$_ms" ]; then
      log 1 "init linked mass_storage as $_ms"
      return 0
    fi
  done
  log 1 "init did not link mass_storage for $_cfg"
  return 1
}

# The sys.usb.config to return to when DriveDroid goes away: whatever was active
# before, minus mass_storage.
restore_config() {
  _orig=$(snap_value USB_CONFIG)
  [ -n "$_orig" ] || return 1
  case $_orig in
    *mass_storage*) return 1 ;;
  esac
  log 1 "restoring sys.usb.config=$_orig"
  setprop sys.usb.config "$_orig" 2>/dev/null
  return 0
}

# --------------------------------------------------------------- attach/detach

attach() {
  discover_gadget || {
    log 1 "attach skipped: no usb_gadget configfs present"
    return 1
  }
  if ! discover_cfg; then
    # No configuration directory yet: ask the framework to build one.
    force_gadget_up
    if ! discover_cfg; then
      log 1 "attach skipped: no USB configuration available"
      return 1
    fi
  fi

  # Something (usually DriveDroid itself) already linked it: adopt that link.
  _existing=$(find_ms_link) || _existing=
  if [ -n "$_existing" ]; then
    OUR_LINK=$_existing
    ATTACHED=1
    printf '%s\n' "$_existing" >"$OUR_LINK_FILE" 2>/dev/null
    log 1 "mass_storage already linked as $_existing"
    set_description "Active"
    return 0
  fi

  # Snapshot the untouched configuration before adding anything to it. Only once
  # per session, so a re-attach cannot overwrite the pristine state.
  [ "$SNAPSHOT_TAKEN" = "1" ] || snapshot

  # Preferred path: let init build a configuration that already contains
  # mass_storage. init owns the gadget and reclaims links it did not create, so a
  # hand-made symlink is not durable on such devices.
  if [ "$USE_INIT_CONFIG" = "1" ]; then
    _initcfg=$(list_init_ms_configs) || _initcfg=
    if [ -n "$_initcfg" ] && apply_init_config "$_initcfg"; then
      _ms=$(find_ms_link) || _ms=
      OUR_LINK=$_ms
      ATTACHED=1
      ATTACH_TRIES=0
      printf '%s\n' "$_ms" >"$OUR_LINK_FILE" 2>/dev/null
      log 1 "attached via init config ($_initcfg) as $_ms"
      set_description "Active"
      return 0
    fi
    log 1 "init path unavailable, falling back to a manual link"
  fi

  # Fallback: link the function ourselves (devices without a matching init rule).
  _func=$(find_ms_func) || _func=
  if [ -z "$_func" ]; then
    _func="$GADGET/functions/mass_storage.0"
    mkdir -p "$_func/lun.0" 2>/dev/null
    if [ -d "$_func" ]; then
      log 1 "created function $_func"
    else
      log 1 "attach failed: cannot create $_func"
      return 1
    fi
  fi

  # A link can only be created while the gadget is unbound.
  _ctl=$(udc_name)
  [ -n "$_ctl" ] || _ctl=$(udc_controller)
  [ -n "$_ctl" ] && echo "" >"$GADGET/UDC" 2>/dev/null

  _name=$(next_link_name)
  if ! ln -s "$_func" "$CFGDIR/$_name" 2>/dev/null; then
    log 1 "attach failed: ln -s $_func $CFGDIR/$_name"
    [ -n "$_ctl" ] && echo "$_ctl" >"$GADGET/UDC" 2>/dev/null
    return 1
  fi

  OUR_LINK=$_name
  ATTACHED=1
  ATTACH_TRIES=0
  printf '%s\n' "$_name" >"$OUR_LINK_FILE" 2>/dev/null
  log 1 "attached $_name -> $_func (manual link)"
  set_description "Active"
  [ -n "$_ctl" ] && echo "$_ctl" >"$GADGET/UDC" 2>/dev/null
  bind_udc
  return 0
}

detach() {
  _removed=0

  if [ -n "$OUR_LINK" ] && link_exists "$CFGDIR/$OUR_LINK"; then
    rm -f "$CFGDIR/$OUR_LINK" 2>/dev/null && _removed=1
  fi
  _other=$(find_ms_link) || _other=
  if [ -n "$_other" ]; then
    rm -f "$CFGDIR/$_other" 2>/dev/null && _removed=1
  fi

  OUR_LINK=
  ATTACHED=0
  ATTACH_TRIES=0
  rm -f "$OUR_LINK_FILE" 2>/dev/null

  if [ "$AUTO_RESTORE" != "1" ]; then
    [ "$_removed" = "1" ] && rebind_gadget
    SNAPSHOT_TAKEN=0
    log 1 "detached (AUTO_RESTORE=0)"
    set_description "Idle"
    return 0
  fi

  # Preferred: ask init to rebuild the configuration that was active before.
  # This is what makes MTP/ADB come back on devices where init owns the gadget.
  if restore_config; then
    _i=0
    while [ "$_i" -lt 5 ]; do
      sleep 1
      _i=$((_i + 1))
      discover_gadget && discover_cfg
      _ms=$(find_ms_link) || _ms=
      [ -z "$_ms" ] && break
    done
    _ms=$(find_ms_link) || _ms=
    if [ -z "$_ms" ]; then
      SNAPSHOT_TAKEN=0
      log 1 "detached, USB configuration restored"
      set_description "Idle"
      return 0
    fi
    log 1 "mass_storage still linked after restore, cleaning up manually"
  fi

  # The framework built a configuration of its own meanwhile: respect it.
  if config_has_links; then
    [ "$_removed" = "1" ] && rebind_gadget
    SNAPSHOT_TAKEN=0
    log 1 "detached, framework configuration left untouched"
    set_description "Idle"
    return 0
  fi

  # The configuration is empty: replay what was there before we started.
  if restore_links; then
    rebind_gadget
    SNAPSHOT_TAKEN=0
    log 1 "detached, previous USB configuration restored"
    set_description "Idle"
    return 0
  fi

  # Nothing to replay: ask init to rebuild the configuration we saw earlier.
  _cfg=$(snap_value USB_CONFIG)
  if [ -n "$_cfg" ] && [ "$_cfg" != "$(getprop sys.usb.config 2>/dev/null)" ]; then
    log 1 "re-applying sys.usb.config=$_cfg"
    setprop sys.usb.configfs 1 2>/dev/null
    setprop sys.usb.config "$_cfg" 2>/dev/null
  elif [ "$_removed" = "1" ]; then
    rebind_gadget
  fi

  SNAPSHOT_TAKEN=0
  log 1 "detached (removed $_removed link(s))"
  set_description "Idle"
  return 0
}

# ------------------------------------------------------------------- app check

app_running() {
  if command -v pgrep >/dev/null 2>&1; then
    pgrep -f "$APP_PATTERN" >/dev/null 2>&1 && return 0
    return 1
  fi
  pidof com.softwarebakery.drivedroid >/dev/null 2>&1 && return 0
  return 1
}

# ------------------------------------------------------------------------ main

mkdir -p "$STATE_DIR" 2>/dev/null
rotate_log

# Wait for boot, but never hang forever if the property never shows up.
_waited=0
while [ "$(getprop sys.boot_completed 2>/dev/null | tr -d '\r')" != "1" ]; do
  sleep 1
  _waited=$((_waited + 1))
  if [ "$_waited" -ge 300 ]; then
    log 1 "boot_completed still unset after 300s, continuing"
    break
  fi
done
# Let the gadget and the framework settle before touching anything.
[ "$BOOT_SETTLE" -gt 0 ] 2>/dev/null && sleep "$BOOT_SETTLE"

if discover_gadget && discover_cfg; then
  log 1 "started: gadget=$GADGET cfg=$CFGDIR"
else
  log 1 "started without a configfs gadget, will keep retrying"
fi

# Recover the link name we used before the reboot so we can clean it up.
[ -f "$OUR_LINK_FILE" ] && OUR_LINK=$(cat "$OUR_LINK_FILE" 2>/dev/null)

tick=0
while :; do
  tick=$((tick + 1))

  if [ -z "$CFGDIR" ] || [ ! -d "$CFGDIR" ]; then
    discover_gadget && discover_cfg
  fi

  if app_running; then
    if [ "$ATTACHED" = "1" ] && [ -n "$OUR_LINK" ] && link_exists "$CFGDIR/$OUR_LINK"; then
      : # steady state: no forks, no writes
    else
      _ms=$(find_ms_link) || _ms=
      if [ -n "$_ms" ]; then
        OUR_LINK=$_ms
        ATTACHED=1
        printf '%s\n' "$_ms" >"$OUR_LINK_FILE" 2>/dev/null
      else
        ATTACH_TRIES=$((ATTACH_TRIES + 1))
        if [ "$ATTACH_TRIES" -le 3 ] || [ $((ATTACH_TRIES % 60)) -eq 0 ]; then
          attach
        fi
      fi
    fi
  else
    if [ "$ATTACHED" = "1" ]; then
      detach
    elif [ -n "$OUR_LINK" ] && [ -n "$CFGDIR" ] && link_exists "$CFGDIR/$OUR_LINK"; then
      # Our link survived a reboot while the app is not running: clean it up.
      detach
    elif [ -n "$CFGDIR" ] && [ $((tick % IDLE_SCAN_EVERY)) -eq 0 ]; then
      # Cheap periodic scan: did anything else leave mass_storage linked?
      _ms=$(find_ms_link) || _ms=
      if [ -n "$_ms" ]; then
        OUR_LINK=$_ms
        detach
      fi
    fi
  fi

  [ "$MAX_TICKS" -gt 0 ] 2>/dev/null && [ "$tick" -ge "$MAX_TICKS" ] && break
  sleep "$POLL_INTERVAL"
done
