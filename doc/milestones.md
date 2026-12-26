# Milestones

Each milestone ends with a visible check on the development machine (NixOS + sway + swaybar).
Status is updated as milestones complete.

Working rules: every std API is verified against the installed std source or a probe before it
is used; `doc/zig-0.17.md` records the verified patterns, `tools/zig_probe.zig` is runnable with
`zig test tools/zig_probe.zig`; `zig fmt --check` passes on touched files before a commit.
Development uses the fast Debug path (`zig build`, `zig build test`); `nix build .` and
release-mode builds are release checkpoints only (end of M5 / before tagging), not part of the
day-to-day loop.

| Milestone | Deliverable | Acceptance check | Status |
|---|---|---|---|
| M0 | Repo scaffold and handover docs | `zig build`, `zig build test`, probe pass; docs/plan/handover present | **done** |
| M1 | i3bar protocol loop | swaybar shows blocks from i3status-zig; updates stream correctly; clicks arrive on stdin | **done** |
| M2 | Keyboard-layout block (sway IPC) | PT/US code follows `xkb_layout`/active layout without `sway-kb-label`; click switches layout | **done** |
| M3 | Core blocks and theme parity | cpu, memory, net, sound, time with Catppuccin/Nerd Font look matching current bar | **done** |
| M4 | Fixed widths, click geometry, calendar | No layout shift on mute/CPU 100%; `calendar` anchored from native click geometry; proxy removed | **done** (live bar verified; old helper scripts remain on disk, unreferenced) |
| M5 | Polish, packaging, release | CLI/config/errors, live bar check, `nix build` clean, README/docs, tag | **done** (v0.1.0 + v0.1.1 + v0.1.2 + v0.1.3 + v0.1.4 + v0.1.5 + v0.1.6 + v0.1.7 tagged) |
| M6 | Native popup widgets | Native layer-shell calendar replaces gsimplecal; sound left-click opens vertical slider volume widget, right-click pavucontrol; runtime Pango/Cairo text matching bar; hard edges | **done** (live tested) |
| M7 | Centered bar item | `.centered = true` allowed on at most one block; rendered at exact horizontal output centre via top-anchored layer-shell surface; clicks/popups work | **done** (live tested) |
| M8 | Configurable presentation | `.widgets` colors/background, calendar layout + week start, volume sink + geometry; bar colors/metrics read from sway bar config; thresholds centralized | **done** (live tested) |
| M9 | Battery, disk popup, configurable weather | Battery auto-scan all `type=Battery` devices + worst summary + all-batteries popup with capacity_level fallback; disk block + all-disks usage popup; weather HTTP configured via API/credentials/headers/locations/value_path | **done** (live tested) |
| M12 | Bluetooth widget | Native `.bluetooth` block + popup: glyph states/count, paired list, details, scan, discoverable toggle, native pairing prompts (widget- and device-initiated persistent agent), Blueman-format connect/disconnect notifications; see `doc/bluetooth-plan.md` | **implemented** (unreleased; bar/UI/scan/discoverable live-tested, physical-device pairing/notification check pending) |
| M11 | Removable storage widget | `.removable` block (hidden when no USB/SD/MMC media), icon + physical-device count; native popup tree grouped by device with one Mount/Unmount button per physical device; mounts all partitions, unmounts all partitions then powers off parent, reports errors; live-tested with SD card (2 partitions) | **done** (live tested) |
| M10 | Wi-Fi widget | Native auto-refreshing Wi-Fi list anchored under net block; type-to-filter, inline masked password, async nmcli, xkbcommon keyboard input | **done** (live tested) |

## M0 — Repo scaffold and handover docs (done)

* `git init`, Zig 0.17 scaffold (`build.zig`, `build.zig.zon`, `src/main.zig` stub).
* `flake.nix` package/dev shell (same pattern as zingthingtray), `LICENSE` MIT, `.gitignore`,
  `README.md`.
* `AGENTS.md`, `doc/plan.md`, `doc/milestones.md`, `doc/protocols.md`, `doc/handover.md`,
  `doc/README.md`, plus copied/verified `doc/zig-0.17.md` and `tools/zig_probe.zig`.
* Handover captures the i3status-rust gap table, current swaybar config/blocks, helper scripts,
  swaybar protocol facts and open questions to settle before coding.

## M1 — i3bar protocol loop

Deliverables:

* `src/protocol.zig`: i3bar header emission, infinite status array framing (`[` first,
  `,\n` before subsequent statuses, no closing `]`), block struct with the fields in
  `doc/protocols.md` (`full_text`, `name`, `instance`, `color`, `background`, `min_width`,
  `align`, `separator`, `separator_block_width`, `urgent`, `markup`), JSON string escaping.
* stdin click-event reader: tolerate `[\n`, optional leading `,`, parse object
  (`name`, `instance`, `button`, `event`, `x`, `y`, `relative_x`, `relative_y`, `width`,
  `height`, `scale`); ignore malformed lines.
* Single-threaded poll loop (stdin fd + timer); first status with a minimal `time` block
  (format `%a %d/%m %R`, 5 s refresh, name `time`) and a placeholder block to test click
  parsing.
* `--version`/`--help`; SIGTERM/SIGINT clean exit; EOF exits.
* Tests: header/framing, escaping, click-event parsing, time formatting.

Acceptance: replace `status_command` temporarily with `i3status-zig` in a test bar or
`swaymsg reload`; time block renders and ticks every 5 s; clicking a named block prints/acts on
the click event; swaybar never shows `[invalid i3bar json]` / `[failed to parse i3bar json]`.

## M2 — Keyboard-layout block (sway IPC)

Deliverables:

* `src/sway.zig`: raw sway IPC over `$SWAYSOCK` (`GET_INPUTS`, `SUBSCRIBE ["input"]`,
  `RUN_COMMAND`; `GET_OUTPUTS`/`GET_TREE` for M4); message framing (magic `i3-ipc`, lengths,
  types), JSON decoding; reconnect if sway restarts.
* Keyboard-layout block: read `xkb_layout` codes from sway config (`GET_CONFIG` via sway
  IPC with config-file fallback; block and single-line forms); track active index via
  `GET_INPUTS` and `input` events; emit uppercase code (PT/US); click → `RUN_COMMAND
  "input type:keyboard xkb_switch_layout next"`. No display-name mapping table.
* Tests: IPC framing encode/decode, layout code selection from config + index, fallback
  mapping; hermetic (fake payloads, no real socket).

Acceptance: PT/US shows active layout; switching via `$mod+Space` updates the block without a
custom persistent script; clicking the block switches layout; `sway-kb-label` can be removed.

## M3 — Core blocks and theme parity

Deliverables:

* `src/config.zig`: ZON configuration file (format decided in D4) for blocks, theme colors,
  icons, intervals, click commands, fixed widths.
* Blocks with parity for the current bar: cpu (20/60/90 thresholds, `foot -e btop` click),
  memory, net (`wlp7s0`, icon + SSID; later `.widget = .wifi` in M10), sound (volume/mute,
  left `.widget = .volume` / right `pavucontrol`), time (`%a %d/%m %R`), keyboard layout;
  plus battery (sysfs, disabled by default until configured), disk (`df`, disabled by default
  until configured) and weather (placeholder until configured; HTTP extended in M9).
* Theme: Catppuccin Mocha colors, Nerd Font `awesome4` glyphs, transparent idle background,
  state backgrounds info/good/warning/critical with dark foreground, separator disabled.
* Data sources chosen and documented (proc/sysfs vs child tools; timeouts/caching).
* Tests: block text/format/state mapping from synthetic inputs; config parsing.

Acceptance: bar looks like the current i3status-rust bar (same order, glyphs, colors,
formats, clicks) and battery/disk/weather render correctly; no jq/swaymsg subprocess in
keyboard layout; existing click scripts (btop, pavucontrol, wifi-menu) work.

## M4 — Fixed widths, click geometry, calendar

Deliverables:

* Per-block `min_width`/`align` in config; calibrated defaults so CPU (e.g. `12%` → `100%`),
  sound (muted vs unmuted icons), memory and layout don't shift the bar; decide the muted-icon
  width handling (consistent glyph padding or adjacent fixed sub-blocks).
* Generic click-action env contract: `I3S_BLOCK_NAME`, `I3S_INSTANCE`, `I3S_BUTTON`,
  `I3S_EVENT`, `I3S_X`, `I3S_Y`, `I3S_RELATIVE_X`, `I3S_RELATIVE_Y`, `I3S_WIDTH`,
  `I3S_HEIGHT`, `I3S_SCALE`, `I3S_CENTER_X` (or similar; documented); spawn external commands
  detached/reaped without blocking the output loop.
* Built-in calendar action: native layer-shell calendar popup (no gsimplecal), positioned from
  click geometry + focused output rect; clamp to output; `--calendar` right-aligned fallback
  for keybind invocation; document single/multi-output behaviour. Remove `i3status-rs-proxy`
  and the `calendar-geom` file from the live setup.
* Tests: geometry math/clamping, action env construction, click dispatch by name/button.

Acceptance: no block moves when mute toggles or CPU hits 100%; clicking the time block opens
gsimplecal centred under it and clicking elsewhere closes it; clicking the keyboard block
switches layout; no proxy script in `~/.config/sway/config`.

## M6 — Native popup widgets (done)

Deliverables implemented and live-tested:

* `src/popup/wayland.zig`: minimal raw Wayland client (wl_display/registry/compositor/shm/seat,
  layer-shell, SCM_RIGHTS memfd buffers).
* `src/popup/manager.zig`: generic layer-shell popup host (surface lifecycle, shm buffers,
  pointer/keyboard events, widget dispatch); `src/popup/ui.zig` shared Cairo canvas/palette.
* `src/widgets/calendar.zig`: native calendar widget (date math, month grid, today highlight,
  prev/next, title reset, Monday start, Esc/click-outside/toggle close).
* `src/widgets/volume.zig`: native vertical volume widget (slim 4px rail, rectangular knob,
  click/drag sets default sink via `wpctl`, unmutes, updates bar).
* `src/popup/text.zig`: runtime Pango/Cairo text rendering with swaybar's font description
  (read from the running sway bar via sway IPC `GET_BAR_CONFIG`, optional config `font`
  override, fallback `JetBrainsMono Nerd Font 10.5`) and options (SUBPIXEL RGB antialias,
  fractional glyph positions, single-paragraph layout); system Pango/Cairo linked via
  build.zig.
* Hard-edged rectangles only (square corners, slim vertical rail). Default clicks: sound
  left-click opens volume widget, sound right-click runs `pavucontrol`; time left-click opens
  calendar.
* `--calendar` opens the native calendar right-aligned and blocks until closed.

## M7 — Centered bar item (done)

* Config: `BlockConfig.centered: bool = false`, validated so at most one block has it.
* `src/centered/centered.zig`: persistent bottom-layer surface anchored top only (no left/right
  anchor → compositor centres horizontally; same bottom layer as swaybar so it hides in
  fullscreen) at bar height; renders the block's protocol slots
  with Cairo/Pango using bar background/text/state colors; pointer clicks synthesize normal
  click geometry centred on the output so calendar popups open under the centered item.
* `src/main.zig`: centered states are skipped in the right-aligned status array and updated via
  the centered manager on refresh; its Wayland fd is polled alongside stdin/sway/popup fds.

## M8 — Configurable presentation (done)

* `config.widgets`: `background` (null = sway `GET_BAR_CONFIG` background), `surface`,
  `surface_alt`, `border`, `calendar` layout (`width`, `height`, margins, header/weekday/grid,
  cells, `week_start`), `volume` layout (`sink`, sizes, rail, knob positions).
* `src/sway.zig`: `BarInfo` parses font, background/statusline colors, bar height and edge
  padding from `GET_BAR_CONFIG`; popup/centered managers use config overrides + sway values.
* `src/widgets/volume.zig` uses the configured sink (`widgets.volume.sink` → sound block
  `sink` → `@DEFAULT_AUDIO_SINK@`) and configured geometry.
* `src/widgets/calendar.zig` uses configured geometry and Sunday/Monday week start.
* `src/blocks.zig` uses shared effective threshold helpers from `config.zig` (CPU/disk/battery).

## M9 — Battery, disk popup, configurable weather (done)

* Battery: auto-scans all `/sys/class/power_supply` devices with `type=Battery` and adds
  BlueZ/Bluetooth batteries from `upower -d`; optional `.battery` pins one sysfs device. Bar shows lowest/worst device using numeric `capacity` or
  `capacity_level` fallback (Critical/Low/Normal/High/Full). Left click opens a list of device
  model/name, value and status. Live config lists both the M720 mouse (`Low`, Discharging) and Keychron B6 Pro
  (`100%`, Unknown via BlueZ).
* Disk: block remains opt-in (`mount = "/"`); live config enables `/`, and left click opens the
  all-disks popup listing `/`, `/boot`, `/mnt/Seagate_HDD1T` (duplicate `/nix/store` bind mount
  skipped) with name, usage bar and used/total percent.
* Weather: opt-in block with `api_url` template (`{lat}`, `{lon}`, `{location}`, `{api_key}`),
  `api_key`, `headers`, `locations`, JSON `value_path` and `format`; `curl` fetch with bounded
  timeout; placeholder when unconfigured.

## M10 — Wi-Fi widget (done)

* `src/widgets/wifi.zig`: native layer-shell widget anchored under the net block; nmcli list
  deduped/sorted, auto rescan (10s) + cached poll (1s), type-to-filter, arrows, Enter/click,
  inline masked password mode, saved/open/new connections, stays open showing Connected.
* `src/popup/xkb.zig` + `src/popup/wayland.zig`: xkbcommon keymap parsing and modifier
  tracking from compositor events for layout-correct text input; `build.zig`/`flake.nix` link
  `libxkbcommon`.
* Live config net left click uses `.action = .{ .widget = .wifi }`; `wifi-menu` remains an
  external script if configured via `.cmd`.

## M11 — Removable storage widget (done)

* `src/blocks.zig`: `Kind.removable` lsblk parser/filter (physical devices, partitions,
  mountpoints, empty readers ignored), hidden block support; bar shows icon + physical count.
* `src/widgets/removable.zig`: native tree popup (`├─`/`└─` partitions per physical device),
  title bar, three-line partition rows (name, size/fs, full mount path or `Unmounted`), single
  device-level `Mount`/`Unmount` button, async udisksctl mount-all/unmount-all + power-off
  worker, error status, auto-close when the last device is removed, wheel scrolling;
  hover/cursor only on the device button.
* Live-tested with a 2-partition SD card (`sdd1` iso9660, `sdd2` vfat): one bar entry,
  tree popup, mount-all mounts both, unmount-all unmounts both and powers off `/dev/sdd`.

## M12 — Bluetooth widget (implemented, unreleased)

The opt-in `.bluetooth` block and native popup are implemented: hidden without an adapter,
dynamic off/on/connected glyph + connected count, paired list sorted connected-first with
device glyphs/battery/state/connect-disconnect and details view (trust/untrust,
forget/remove confirmation), scan view (RSSI, Pair, Stop/20 s auto-stop), discoverable
toggle, native pairing prompts (confirm/PIN/passkey/display/accept/authorize) with masked
digits via xkbcommon, and Blueman-format `notify-send` connect/disconnect notifications
(device name summary; `Connected NN%`/`Connected`/`Disconnected` body). `src/bluetooth.zig`
owns the daemon-lifetime service: BlueZ snapshot polling, persistent
`bluetoothctl --agent KeyboardDisplay` default agent (widget- and device-initiated pairing
prompts auto-open the popup), persistent scan child, action queue and notification state;
`src/widgets/bluetooth.zig` is UI-only. No BlueZ/D-Bus build dependency. Intended to replace
`blueman-applet` (temporary migration fallback only). Live-tested so far: bar block, paired
list, details view, scan start/stop, discoverable toggle, service/agent lifecycle and
cleanup. Physical-device pairing/connect-disconnect/notification tests and standalone Blueman
replacement remain before release; full design, mockups, pitfalls and acceptance checklist
are in `doc/bluetooth-plan.md`.

## M5 — Polish, packaging, release (done)

* CLI: `--help`/`--version`/`--config`/`--calendar`; invalid arguments, unreadable config and
  ZON parse errors print concise diagnostics to stderr and exit non-zero; ZON syntax errors
  include file/line/column and notes; duplicate `.centered` reports a clear error; SIGTERM,
  SIGINT and stdin EOF exit cleanly.
* Live check as `status_command i3status-zig` under swaybar with the repository Debug binary;
  release build verified via `nix build .`.
* Documentation pass: README, AGENTS.md, doc/plan.md, doc/milestones.md, doc/README.md,
  doc/handover.md and `CHANGELOG.md` match the v0.1.0 behavior and layout.
* Version `0.1.0` synced across `build.zig.zon`, `flake.nix` and `src/main.zig`;
  `CHANGELOG.md` added; tag `v0.1.0` published.
* Optional: NixOS/home-manager module, CI workflow (not chosen; only if requested).

Acceptance: `nix build .` clean; Nix-built binary runs and parses the live config; docs match
the code; tag `v0.1.0` published.

Patch release `v0.1.1` limits hover highlighting to interactive widget items and sets cursor
shapes explicitly through `wp_cursor_shape_manager_v1` so stale cursor images do not leak into
native surfaces. Patch release `v0.1.2` removes the hardcoded keyboard-layout display-name
table; layout codes come from `xkb_layout` directives fetched via `GET_CONFIG` (file
fallback). Patch release `v0.1.3` makes external click commands single-instance per command
string via an advisory `flock` lock held for the command's lifetime. Release `v0.1.4` adds the
removable-storage block and tree popup widget (M11). Patch release `v0.1.5` redesigns the
removable popup with full mount paths and auto-closes it after ejecting the last device.
Patch release `v0.1.6` includes mounted ISO/UDF filesystems in the disk popup and switches disk
rows to two lines with a full-width usage bar. Patch release `v0.1.7` hides the centered item
in fullscreen and limits its hand cursor to blocks with a left-click action.

## Deferred work / TODO

* Multi-output popup/calendar anchoring (v1 uses the focused output; click events lack an
  output id).
* Provider-specific weather presets (generic configured HTTP via `curl` is implemented).
* Exact centred clock (swaybar limitation; only possible with a swaybar patch or spacer hack).
* New widgets beyond the v0.1.0 set (evaluate after daily use; keep v1 small).
