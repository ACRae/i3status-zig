# AGENTS.md

Instructions for anyone (human or AI) working in this repository.

## Purpose

**i3status-zig** is a minimal i3bar JSON protocol status generator for **swaybar**, written in
Zig. The core generator has no third-party Zig dependencies; native popup widgets link the
system Pango/Cairo libraries for text rendering to match swaybar typography and libxkbcommon
for keyboard-layout-aware text input. It replaces the
i3status-rust setup on this NixOS + sway machine and is built to fix the gaps i3status-rust
never solved natively:

* **Fixed-width blocks** (`min_width` + `align`) so values changing (mute, CPU 100%) never shift
  the bar.
* **Native click geometry** (`x`, `relative_x`, `width`, `height`, …) for anchored popups such
  as the calendar.
* **Built-in keyboard-layout block** deriving the short code (PT/US) from sway's
  `xkb_layout` and active layout index, with no manual mapping table.
* **No proxy/wrapper script**: swaybar's `status_command` is i3status-zig directly.
* **Single-instance click actions**: external `cmd` actions hold an advisory `flock` for the
  command's lifetime so repeated clicks do not open duplicate instances.

The North Star:

* **Simple and small**: one status generator binary, the handful of blocks on the current bar
  (cpu, memory, net, sound, keyboard layout, time), no plugin system, no GUI toolkit (only
  system Pango/Cairo for text in the minimal native popups).
* **Native where i3status-rust fell short**: fixed widths, click geometry, keyboard layout.
* **Fast and light**: Zig core, no third-party Zig dependencies, no `jq`/`swaymsg` subprocesses
  on the hot path where a direct `/proc`/sysfs/sway-IPC read works; Pango/Cairo and
  xkbcommon are linked only for native widget text and keyboard input.
* **Works out of the box on NixOS + sway**: same look as the current Catppuccin Mocha bar.
* **Responsive native widgets**: interactive controls/rows highlight on hover (calendar
  prev/next/title, volume rail/knob, Wi-Fi network rows); non-interactive items and bar blocks
  do not highlight on hover.

Non-goals for v1: an exact centre-of-bar clock (impossible from a status command — swaybar
right-aligns the whole status line), general-purpose bar/tray features, tooltips/menus,
non-Linux targets, X11/i3 support. Native Wayland popup widgets (calendar, volume, disk,
battery, Wi-Fi, removable storage, Bluetooth) are implemented directly over layer-shell/wl_shm
with hard-edged Cairo shapes and Pango/Cairo text; no GTK toolkit.

## Read first

* `doc/handover.md` — what the previous i3status-rust setup did, the five gap requests, current
  scripts and what replaces them, settled decisions and implementation notes.
* `doc/plan.md` — goals, environment survey, decisions, architecture, data flow.
* `doc/milestones.md` — roadmap M0–M12, deliverables and acceptance checks. **Current state:
  M0–M12 implemented; v0.1.7 released; Bluetooth widget unreleased in the working tree.**
* `doc/protocols.md` — verified swaybar 1.12 i3bar protocol facts (header, streaming arrays,
  blocks, `min_width`/`align`, click events), sway IPC notes, native popup widget notes.
* `doc/zig-0.17.md` — verified Zig 0.17 patterns, traps, build conventions, references
  (shared with the zingthingtray project; verified on the same machine).
* `doc/bluetooth-plan.md` — Bluetooth widget design, implementation notes, UI mockups,
  service/agent architecture and acceptance checklist (implemented, unreleased; hardware
  pairing/notification live check pending).

## Repository layout

```
src/main.zig        entry point: CLI, config load, signals, event loop, stdin click pump
src/config.zig      ZON config parsing: defaults, theme/icons, widgets layouts, validation
src/protocol.zig    i3bar header/array framing, block JSON, click-event parsing
src/blocks.zig      cpu, memory, net, sound, keyboard layout, time, battery, disk, removable, bluetooth, weather
src/bluetooth.zig   Bluetooth backend/service: BlueZ snapshot, persistent agent, scan child, actions, notifications
src/sway.zig        direct sway IPC client (SWAYSOCK): inputs, subscribe input, outputs/tree, commands
src/actions.zig     click dispatch: I3S_* env commands, layout switch, widget requests
src/popup/          popup host + shared UI/rendering/input infrastructure
  manager.zig       generic layer-shell popup host (lifecycle, buffers, input, widget dispatch)
  ui.zig            shared Rect/Rgb/Palette/Cairo Canvas
  text.zig          Pango/Cairo text rendering matching swaybar font options
  xkb.zig           xkbcommon wrapper for keyboard input using compositor keymap
  wayland.zig       minimal raw Wayland client (wl_shm, layer-shell, seat/pointer/keyboard)
src/widgets/        native widget modules
  calendar.zig      calendar widget (date math, month grid, hit testing)
  volume.zig        vertical volume widget (wpctl, slim rail, hit testing)
  disk.zig          disk usage widget (all local disks, deduped)
  battery.zig       battery list widget (sysfs + UPower BlueZ batteries)
  removable.zig     removable storage widget (lsblk detection, tree list with full mount paths, one device Mount/Unmount + power-off)
  wifi.zig          Wi-Fi list widget (nmcli auto-refresh, filter, password input)
  bluetooth.zig     Bluetooth popup widget (paired list/details, scan, pairing prompts, forget confirmation)
src/centered/       unique top-center layer-shell bar item (`.centered = true`)
build.zig(+.zon)    build; `zig build test` runs unit tests
flake.nix           package (zigStdenv + zig.hook, ReleaseSafe) and dev shell
CHANGELOG.md        release notes (currently v0.1.7)
tools/zig_probe.zig hermetic Zig 0.17 API probe (`zig test tools/zig_probe.zig`)
doc/                plan, milestones, protocols, handover, Zig 0.17 patterns
```

Keep the file layout in the plan; if a decision changes it, update `doc/plan.md` first.

## Commands

Requires Zig 0.17.1 plus system Pango/Cairo development libraries (PangoCairo, Pango, Cairo,
GObject, GLib) and libxkbcommon. The flake devShell includes `zig`, `pkg-config`, `pango`,
`cairo`, `glib`, `libxkbcommon`;
plain `zig build` on this NixOS machine falls back to discovering the 64-bit Nix store dev
files when `pkg-config` is not on PATH.

```sh
zig build                          # Debug build -> zig-out/bin/i3status-zig (development loop)
zig build run                      # build and run
zig build test --summary all       # unit tests (prints cached/ran; use --summary all to see)
zig test tools/zig_probe.zig       # verify Zig 0.17 std APIs used by the project
zig fmt --check src build.zig tools # must pass before committing
```

Use `zig build` (Debug) for everything during development: the self-hosted x86_64 backend
rebuilds in ~0.3 s. Do **not** run `nix build .` or release-mode builds as part of the normal
loop — `nix build .` is a release checkpoint only (end of M5 / before tagging, or when Nix
packaging itself changes). Nix flakes build from the git tree, so `git add` new files before
running it.

## Zig 0.17 rules (important)

Zig 0.16/0.17 moved I/O into the `std.Io` interface and reshaped many APIs. Most Zig code
online predates that. **Do not write Zig from memory for I/O, allocation, containers,
formatting, threads, or `build.zig`.** Authority order when sources disagree:

1. the installed std source (`zig env` → `.std_dir`),
2. a probe compiled with `zig test`,
3. `doc/zig-0.17.md`,
4. release notes and the guides linked there,
5. memory.

Every std API used in new code is checked in the std source or with a probe first.
Full details and snippets: `doc/zig-0.17.md`. Highlights:

* Entry point: `pub fn main(init: std.process.Init) !void`; pass `init.io` around, use
  `init.gpa` (leak-checked in Debug/ReleaseSafe) for a long-running daemon, `init.arena` for
  one-shot allocations, `init.environ_map.get("NAME")` for the environment. There is no
  `std.posix.getenv`, `argsAlloc`, or `std.time.milliTimestamp`.
* Stdout: `std.Io.File.stdout().writerStreaming(io, &buf)`; take `&fw.interface`, never copy a
  writer/reader value, flush before waiting.
* Sockets (sway IPC): `std.Io.net.UnixAddress.init(path).connect(io)` → `Stream`; use
  `stream.reader(io, &buf)` / `stream.writer(io, &buf)`, `stream.socket.handle` for
  `std.posix.poll`. `stream.read(io, &bufs)` takes `[][]u8`.
* Sync/time: `std.Io.Mutex` (`lockUncancelable(io)`, `unlock(io)`), `io.sleep`, `Io.Clock`,
  `std.Io.Duration`. There is no `std.Thread.Mutex` or `std.Thread.sleep`.
* Processes: `std.process.spawn(io, .{ .argv = … })`, `child.wait(io)`; `Term.success()`.
  Resolve executables before spawning (a failed `spawn` returns `FileNotFound` but leaves a
  zombie child).
* JSON: `std.json.parseFromSlice(T, gpa, text, .{ .ignore_unknown_fields = true })` or
  `std.json.Value`; `Value.object.get(k)` returns `?Value`; `std.json.Stringify` /
  `std.Io.Writer.Allocating` for output. ZON: `std.zon.parse.fromSlice(T, .{ .gpa, .arena,
  .source, .diagnostics })` (reworked in 0.17; see `doc/zig-0.17.md` §17).
* Containers: `var list: std.ArrayList(T) = .empty;` and pass `gpa` per call; `list.last()` is
  `?T`; `gpa.print`, `std.mem.print`, `gpa.dupeSentinel` replace `allocPrint`, `bufPrint`,
  `dupeZ`.
* Language: `@splat` replaces `**` array repetition; `@backingInt`/`@fromBackingInt` replace
  `@intFromEnum`/`@enumFromInt`; no `errdefer |err|`; `void{}` → `{}`; `std.lang` replaces
  `std.builtin`; optimize tags are lowercase (`.debug`, `.safe`, `.fast`, `.small`);
  `@typeInfo(T).@"struct"` is struct-of-arrays (`field_names`, `field_types`, `field_attrs`).
* Build: `run_cmd.addPassthruArgs()` instead of `b.args`; `build()` runs in a cached configurer
  and only re-runs on `build.zig` or `-D` option changes.
* `zig build test` can replay cached results; a "success" without a test count ran nothing.
  Use `--summary all` or a fresh `--cache-dir` when it matters.
* An unbalanced parenthesis is reported as `error: expected ';' after statement` at the end of
  the line — re-read the expression.
* Use `zig fmt` on touched files; it rewrites `@intFromEnum`/`@enumFromInt`.

## Protocol and environment caveats

* Target is **swaybar 1.12** (sway 1.12). It speaks the i3bar JSON protocol: header line
  `{"version":1,"click_events":true}\n` flushed first; then an infinite array of status arrays
  (`[` starts the body, statuses separated by commas, never closed); click events arrive on
  stdin (`[\n` first, then `{...}\n` lines, subsequent ones prefixed with `,`). Details and
  source references in `doc/protocols.md`.
* **Blocks need `name` to receive clicks** (`i3bar_block_send_click` ignores blocks without
  `name`). Click events include `name`, `instance`, `button`, `event`, `x`, `y`, `relative_x`,
  `relative_y`, `width`, `height`, `scale` — **no `modifiers`** on swaybar. `x`/`y` are
  output-local bar coordinates; `relative_x` is relative to the block's content left edge.
* swaybar supports `full_text`, `short_text`, `color`, `background`, `min_width` (int px or
  string), `align` (`left`/`center`/`right`), `urgent`, `name`, `instance`, `separator`,
  `separator_block_width`, `border`, `border_top/bottom/left/right`, `markup`. It ignores
  unknown fields. Block width = `max(text_width, min_width)`; the click hotspot covers that
  width (borders/separator excluded); `align` positions text inside it.
* **swaybar right-aligns the whole status line** (status blocks are rendered right-to-left from
  the right edge of the output, to the left of the tray). There is no per-block position; a
  truly centred clock is impossible from a status command — do not promise it.
* The i3bar protocol has **no popup mechanism or center anchor**. i3status-zig renders its own
  native layer-shell popups (calendar, volume, disk, battery, Wi-Fi) over a raw Wayland client
  with wl_shm: hard-edged Cairo rectangles and runtime Pango/Cairo text with the bar's font
  options, no GTK/gsimplecal dependency. A block marked `.centered = true` (at most one,
  validated) is removed from the right-aligned status array and rendered by a persistent
  top-anchored bottom-layer surface like swaybar (no left/right anchor => compositor centres
  it; hidden by sway in fullscreen). Popup
  placement uses the click geometry + focused output from sway IPC. Wi-Fi keyboard input uses
  xkbcommon with the compositor's keymap and modifier state.
* Keyboard layout: `swaymsg -t get_inputs` exposes `xkb_layout_names` (display names, e.g.
  `"Portuguese"`, `"English (US)"`) and `xkb_active_layout_index`/`xkb_active_layout_name`;
  the short codes (`pt`, `us`) come from the sway config `xkb_layout "pt,us"` directive. The
  block fetches the config via sway IPC `GET_CONFIG` (type 9, file fallback) and parses
  `xkb_layout` in both block and single-line `input ... xkb_layout "..."` forms. There is no
  hardcoded display-name mapping; a two-letter active name is used as-is when no config codes
  exist. Subscribe to sway `input` events for updates. Prefer direct sway IPC over spawning
  `swaymsg`/`jq`.
* Current bar: bar height 25, `status_padding 0`, `status_edge_padding 8`,
  `separator_symbol ""`, `font pango:JetBrainsMono Nerd Font 10.5`, Catppuccin Mocha colors,
  tray to the right of the status line. The live sway config runs `i3status-zig` directly as
  `status_command` with natural-width blocks: cpu (click `foot -e btop`), memory, disk (click
  `.widget = .disk`), battery (click `.widget = .battery`), net `wlp7s0` (click
  `.widget = .wifi`), sound (left `.widget = .volume`, right `pavucontrol`), keyboard layout
  (`.layout_next`), time (format `%a %d/%m %R`, 5 s, `.centered = true`, click
  `.widget = .calendar`). Legacy helper scripts/configs (`i3status-rs-proxy`, `sway-kb-label`,
  `calendar`, `wifi-menu`, i3status-rust/gsimplecal configs) remain on disk unreferenced.
  `lsblk` + `udisksctl` (udisks2) for optional removable-storage detection;
  `busctl` BlueZ JSON + `bluetoothctl` (persistent KeyboardDisplay agent, scan child, actions)
  + `notify-send` for the optional Bluetooth block/widget replacing `blueman-applet`.

## Working conventions

* Scope: keep v1 small. Do not add dependencies, blocks or abstractions beyond the current
  milestone without updating `doc/plan.md` and `doc/milestones.md`. No third-party Zig
  dependencies; C interop is limited to system Pango/Cairo (text) and xkbcommon (keyboard input).
* Platform: Linux only (NixOS + sway is the reference). No cross-platform stubs; sway IPC only.
* Tests: unit-test pure logic (JSON streaming/framing, click-event parsing, block formatting,
  config parsing, sway IPC message encoding, key-layout code selection). Tests must be
  hermetic: use `std.testing.io` and `std.testing.allocator`; do not talk to the real sway
  socket, D-Bus, or network in unit tests. `tools/zig_probe.zig` is for std API probes.
* Security/robustness: never crash on malformed stdin click events or bad block data; log and
  drop. Escape JSON strings properly (full_text may contain user strings such as SSIDs).
  Never hang the output loop on a blocking child/read.
* Docs: `doc/` is the source of truth. When a decision or behavior changes, update the relevant
  doc in the same change. Write docs in the present tense (describe how things work now; no
  "now/previously" history). Keep README accurate for the current code.
* Version: keep `build.zig.zon`, `flake.nix` (the `version` attr; nixpkgs has no ZON parser),
  and `src/main.zig` `version` in sync; update `CHANGELOG.md` for releases.
* Commits: small, themed, imperative subject; each commit builds and passes tests; run
  `zig fmt --check` on touched files before committing; no commented-out code; no reformatting
  of untouched code.
* Definition of done for a change: `zig build`, `zig build test --summary all`, and
  `zig fmt --check` pass; `zig test tools/zig_probe.zig` passes when std APIs were touched;
  docs updated. `nix build .` is not part of day-to-day done — it is checked at release
  checkpoints (end of M5 / before tagging) and when `flake.nix` changes.

## Current status and next step

**v0.1.7** is released (M0–M11 complete, live-tested): i3bar protocol loop, core blocks,
keyboard layout over direct sway IPC, fixed-width/natural-width blocks, click geometry with
`I3S_*` env, centered bar item, native layer-shell widgets (calendar, volume, disk, battery,
Wi-Fi with auto-refresh/filter/password/xkbcommon), configurable widget styling/layouts,
config-driven HTTP weather, hover feedback, Nix flake package, and release tag. The live sway
config runs `i3status-zig` directly; legacy helper scripts remain on disk but are unreferenced.

v0.1.1 restricted hover highlighting to interactive widget items and set native Wayland
cursor shapes explicitly. v0.1.2 removes the hardcoded keyboard-layout language-name table:
codes come from sway config `xkb_layout` directives fetched via `GET_CONFIG` (file fallback),
with no display-name guesses. v0.1.3 makes external click commands single-instance per command
string using an advisory `flock` lock held for the command's lifetime. v0.1.4 adds the
removable-storage block and tree popup widget (`lsblk` + `udisksctl`). v0.1.5 redesigns the
popup with full mount paths and auto-closes it after ejecting the last device. v0.1.6 includes
mounted `iso9660`/`udf` filesystems in the disk popup and uses two-line full-width-bar rows.
v0.1.7 hides the centered item in fullscreen (bottom layer like swaybar) and shows the hand
cursor over it only when it has a left-click action.

**Unreleased (working tree):** native Bluetooth block/widget (`.bluetooth`, M12)
implemented. `src/bluetooth.zig` is the daemon-lifetime service (BlueZ snapshot parsing via
`busctl`, persistent `bluetoothctl --agent KeyboardDisplay` default agent for widget- and
device-initiated pairing with auto-open prompt popup, persistent scan child, action queue,
transient `notify-send` connect/disconnect notifications matching Blueman including battery
percentage); `src/widgets/bluetooth.zig` is the UI-only popup (paired list/details, scan,
pairing prompts, forget confirmation, discoverable toggle). Intended to replace
`blueman-applet`; Blueman may stay as a temporary migration fallback until standalone physical
pairing/device live tests pass. Verified live so far: bar block, popup paired/detail/scan
views, discoverable toggle, scan start/stop, service/agent lifecycle; physical-device pair,
connect/disconnect notification and Bluetooth battery tests remain before removing Blueman.
Release/version sync (still 0.1.7 in `build.zig.zon`, `flake.nix`, `src/main.zig`), NixOS
module/config update and disabling `blueman-applet` happen at the release checkpoint. Keep v1
small: add new widgets/dependencies only after a real daily-use gap, and update `doc/plan.md`
+ `doc/milestones.md` first. Release checkpoints run `zig build`, `zig build test --summary
all`, `zig fmt --check`, the probe test, and `nix build .` (release/tag only).
