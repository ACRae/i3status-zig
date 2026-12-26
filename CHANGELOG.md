# Changelog

## v0.1.8 — 2026-12-26

Adds an opt-in `.bluetooth` block and native popup widget intended to replace
`blueman-applet`. See [doc/bluetooth-plan.md](doc/bluetooth-plan.md) for design notes and
the acceptance checklist.

- bar glyph states (off/on/connected) plus connected count, hidden without an adapter;
- paired-device list sorted connected-first with fixed Nerd Font glyphs mapped from BlueZ
  `Icon` hints, battery percentages, Connect/Disconnect buttons and a details view with
  Trust/Untrust and Forget/Remove confirmation;
- discovery/scan view with RSSI and 20 s auto-stop/Stop, discoverable toggle, plus native
  pairing prompt views (confirmation, masked PIN/passkey input via xkbcommon, display-code,
  cancel/timeout), including device-initiated pairing via a persistent `bluetoothctl`
  KeyboardDisplay agent;
- desktop connect/disconnect notifications via `notify-send` (configurable, matching Blueman
  format: device name / `Connected NN%` or `Disconnected`), with a daemon-lifetime
  `src/bluetooth.zig` service owning snapshot polling, agent, scan and notification state;
- symmetric popup layout: equal header top/bottom padding, content top padding for details
  and prompt views, and a vertically centered status line;
- state read with `busctl` BlueZ JSON and actions via `bluetoothctl` (runtime BlueZ tools
  only; no BlueZ/D-Bus build dependency); intended to replace `blueman-applet`
  (temporary migration fallback only).

## v0.1.7 — 2026-12-21

- Move the centered bar item to the same bottom layer-shell layer as swaybar, so sway hides
  it together with the bar when a window is fullscreen (workspace or global fullscreen).
- Show the pointer-hand cursor over the centered bar item only when it has a left-click action
  (default arrow otherwise).

## v0.1.6 — 2026-12-19

- Include mounted `iso9660`/`udf` filesystems in the disk popup (e.g. a mounted SD card/USB
  ISO partition).
- Redesign disk popup rows as two lines: mountpoint + numbers on top and a full-width usage
  bar below, so long paths never squash the bar.

## v0.1.5 — 2026-12-19

- Redesign the removable-storage popup: add a `Removable storage` title bar and show each
  partition as a three-line tree row (name, size/filesystem, full mount path or `Unmounted`)
  under its physical device header with the single device-level Mount/Unmount button.
- Close the removable-storage popup automatically after unmounting when no removable devices
  remain.

## v0.1.4 — 2026-12-19

- Add removable-storage block/widget (`.kind = .removable` / `.widget = .removable`):
  detects USB/SD/MMC devices via `lsblk`, hides the bar block when none are attached, shows
  icon + physical-device count, and opens a native tree popup with one Mount/Unmount button per
  physical device. Mount mounts all unmounted mountable partitions; Unmount unmounts all
  mounted partitions of the device and powers off the parent disk via `udisksctl` only when all
  unmounts succeed; failures are reported and prevent power-off.

## v0.1.3 — 2026-12-19

- Make external click commands single-instance per command string using an advisory `flock`
  lock held for the command's lifetime; repeated clicks while the command is still running
  (for example the CPU `foot -e btop` action) are ignored without spawning duplicates.

## v0.1.2 — 2026-12-19

- Remove the hardcoded language-name fallback table for keyboard layout codes. Layout codes
  now come only from sway's `xkb_layout` directives: config text is fetched via sway IPC
  `GET_CONFIG` (with config-file fallback) and parsed in both block and single-line
  `input ... xkb_layout "..."` forms, with comments stripped and empty code lists skipped.

## v0.1.1 — 2026-12-19

- Set cursor shape explicitly through `wp_cursor_shape_manager_v1` on native surfaces
  (default arrow over non-interactive areas, pointer hand over interactive popup items and the
  centered bar item), preventing stale cursor images such as a text I-beam from leaking into
  popups when the pointer enters from another window.
- Restrict hover highlighting to interactive widget items: calendar prev/next buttons and
  title, volume rail/knob, and Wi-Fi network rows. Calendar day cells, disk/battery rows and
  other non-interactive areas no longer change color on hover.

## v0.1.0 — 2026-12-19

Initial release of i3status-zig: a minimal i3bar JSON protocol status generator for swaybar.

### Blocks

- `cpu`, `memory`, `net`, `sound`, `keyboard` layout, and `time` built-in defaults.
- Optional `disk`, `battery` (sysfs + BlueZ/UPower auto-discovery), and configurable `weather`
  (HTTP via `curl`, credentials/headers/locations, JSON `value_path`).
- Unique centered bar item via `.centered = true` on at most one block, rendered by a native
  top-anchored layer-shell surface.

### Native Wayland widgets

- Hard-edged layer-shell popups rendered with Pango/Cairo text matching the swaybar font.
- **Calendar**: month grid, today highlight, month navigation, title reset to today, Monday or
  Sunday week start, `--calendar` fallback.
- **Volume**: vertical slim rail with drag control over `wpctl`.
- **Disk**: all local real filesystems with usage bars, deduplicated.
- **Battery**: all discovered devices with level/status.
- **Wi-Fi**: auto-refreshing `nmcli` network list anchored under the net block, type-to-filter,
  keyboard-layout-aware text input via xkbcommon, inline masked password prompt, saved/open/new
  network connections, stays open showing the connection result.
- Hover highlighting on all native popup widgets.

### Configuration and interaction

- ZON configuration at `$XDG_CONFIG_HOME/i3status-zig/config.zon` with defaults matching the
  Catppuccin Mocha swaybar setup.
- Fixed-width split blocks (`min_width` + `align`) or natural-width blocks.
- Click actions: built-in widgets, keyboard layout switching, or external commands with
  `I3S_*` click geometry environment variables.
- Native click geometry and popup placement; popup palette/metrics derive from sway
  `GET_BAR_CONFIG` with per-field config overrides.

### Packaging and tooling

- Nix flake package and dev shell (`zig build -Doptimize=ReleaseSafe` package build).
- System dependencies: Pango/Cairo, GObject/GLib, libxkbcommon.
- Hermetic unit tests (`zig build test --summary all`) and a Zig 0.17 API probe.
