# Changelog

All notable changes to this module are documented here.
The format loosely follows [Keep a Changelog](https://keepachangelog.com/).

## [1.1.2] — 2026-12-12

### Fixed

- **Mounting did not work at all on devices where init owns the USB gadget.**
  On vivo/Qualcomm Android 16 (`a600000.dwc3`) a hand-made `mass_storage`
  symlink is accepted by `ln` but silently dropped by init within a second of
  the gadget being rebound, so the host never saw the image. The service now
  asks init for a configuration that already contains mass_storage
  (`mass_storage,adb` preferred, then `mass_storage`), which init rebuilds
  reliably and which keeps ADB alive. Manual linking remains as a fallback for
  devices without such an init rule.
- Restoring on app exit now re-applies the previous `sys.usb.config` value
  instead of only relinking functions, so MTP/ADB come back on those devices.
- The init-provided configuration is discovered by reading the vendor init
  scripts, with the combined config preferred over `mass_storage` alone.

### Added

- `USE_INIT_CONFIG` option (default `1`) to disable the init path and force the
  manual-link fallback.
- `VENDOR_RC_GLOB` override so the test suite can run against a fake vendor tree.
- Two regression tests for the init path, and a more faithful `setprop` stub
  (real init does nothing when the property value does not change).
- 31 assertions total.

## [1.1.1] — 2026-12-12

### Fixed

- When the device exposes several mass_storage functions (e.g. both
  `mass_storage.0` and `mass_storage.1`), the choice is now deterministic:
  `.0` wins, then `.usb0`. Previously the result depended on directory order.
- Relative symlink targets (the form actually used by Android, e.g.
  `../../../../usb_gadget/g1/functions/ffs.adb`) are preserved verbatim when the
  previous configuration is restored.

### Added

- Two regression tests covering the cases above (26 assertions total).

## [1.1.0] — 2026-12-12

Complete rewrite of the service logic. The module behaves the same way from the
user's point of view, but stops breaking the USB configuration on devices where
the original script's assumptions did not hold.

### Added

- Runtime discovery of the USB gadget directory, the configuration directory and
  the link prefix (`f1`, `function0`, ...) instead of hardcoded paths.
- Snapshot/restore of the USB configuration: the state that existed before
  DriveDroid took over is replayed when the app exits.
- Support for `mass_storage.usb0` (some Samsung kernels) in addition to
  `mass_storage.0`.
- `/data/adb/fixdd/fixdd.log` with three verbosity levels and size-based rotation.
- `/data/adb/fixdd/config.sh` user configuration, preserved across module updates.
- `action.sh`: status report and recent log lines from the Magisk "Action" button.
- `uninstall.sh`: removes leftover links and restores the USB configuration.
- Offline test suite (`tests/run-tests.sh`, 24 assertions) that runs the real
  service script against a fake configfs tree.
- GitHub Actions pipeline: shellcheck, tests, module zip build, release publishing
  and automatic `update.json` maintenance.
- `build.sh` for local packaging.

### Fixed

- The service no longer deletes every `f*` link while attaching, which left the
  device without MTP/ADB until the next reboot.
- The restore path no longer hardcodes `f1 -> ffs.mtp`; it replays the actual
  previous configuration and skips the restore when the framework already rebuilt
  a valid one.
- Attaching no longer picks a fixed function number, so it cannot overwrite an
  existing function link.
- `boot_completed` is waited for with a 300-second bound instead of forever.
- The steady-state loop no longer forks four helper processes every 0.5 seconds.
- Installation aborts with a clear message when the kernel has no configfs USB
  gadget support, instead of installing a module that can never work.
- Log rotation prevents the log from growing without bound.

### Changed

- Module renamed to `DriveDroid Fix`, version bumped to `v1.1.0` (`versionCode 110`).
- Default poll interval is 1 second (was 0.5 s); configurable.
- The module description in the Magisk app now mirrors the service state
  (`Active` / `Idle`) instead of staying static.
- `updateJson` points at this fork so Magisk can check for updates.

## [1.0.3] — 2024-08-26

Last upstream release by overzero-git. See the
[original repository](https://github.com/overzero-git/DriveDroid-fix-Magisk-module).
