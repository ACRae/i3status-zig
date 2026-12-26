# Project plan

## Vision

A minimal, fast i3bar JSON protocol status generator for **swaybar**, written in Zig with no
third-party Zig dependencies: the successor to the i3status-rust setup on this NixOS + sway
machine, built to fix the gaps i3status-rust never solved natively. Native popup widgets link
system Pango/Cairo (text) and xkbcommon (keyboard input) only.

## Goals

1. Drop-in `status_command` for swaybar (replaces `i3status-rs-proxy i3status-rs …`).
2. **Native fixed-width blocks** via `min_width` + `align` so changing values never shift the
   bar.
3. **Native click geometry**: parse the geometry swaybar sends in click events, expose it to
   actions, and use it to anchor popups.
4. **Built-in keyboard-layout block** deriving short codes (PT/US) from sway's `xkb_layout` and
   active layout index, with no manual mapping table and no persistent helper script.
5. Feature parity for the current bar blocks (cpu, memory, net, sound, keyboard layout,
   time) plus battery, disk and weather blocks, Catppuccin Mocha theme, Nerd Font `awesome4`
   icons, click actions (btop, pavucontrol, keyboard layout switch, configured commands).
6. Native hard-edged Wayland popup widgets: calendar, vertical volume controller, disk usage,
   battery list, auto-refreshing Wi-Fi list, removable storage, and Bluetooth management,
   with runtime Pango/Cairo text matching swaybar's font options and xkbcommon keyboard input.
7. Unique centered bar item: `.centered = true` on at most one block, rendered at the exact
   horizontal output centre by a persistent top-anchored layer-shell surface.
8. Hover feedback on all native popup widgets (bar blocks cannot receive pointer motion via
   i3bar).
9. No third-party Zig dependencies, no `jq`/`swaymsg` subprocess on the hot path where direct
   `/proc`/sysfs/sway-IPC reads are available; fast Debug builds.
10. Works out of the box on NixOS + sway; same bar look as today.

## Non-goals (v1)

* An exact centre-of-bar clock: impossible from a status command — swaybar right-aligns the
  whole status line and the i3bar protocol has no block positioning. Dropped at user request.
* General-purpose GUI toolkit/widget framework: the native layer-shell popups are deliberately
  minimal hard-edged widgets for calendar, volume, disk, battery and Wi-Fi only (no
  GTK/libadwaita).
* A general-purpose bar/tray framework, plugin system, menus/tooltips (not in the i3bar
  protocol/swaybar), X11/i3 support, non-Linux platforms, themes/asset files.
* Blocks beyond the agreed v1 set: cpu, memory, net, sound, keyboard layout, time, battery,
  disk, removable, bluetooth, weather.

## Environment survey (2026-12-19)

| Surface | Finding | Consequence |
|---|---|---|
| Compositor | sway 1.12, swaybar 1.12 with StatusNotifier tray; single output `HDMI-A-1` 1920×1080 scale 1; bar `position top`, `height 25`, `status_padding 0`, `status_edge_padding 8`, `separator_symbol ""`, `tray_output *`, `tray_padding 6`, `font pango:JetBrainsMono Nerd Font 10.5`, Catppuccin Mocha colors. Tray is to the right of the status line. | Target i3bar JSON protocol subset of swaybar 1.12; design widths for the 25 px bar and this font; status line is right-aligned left of tray. |
| Current status command | `i3status-rs-proxy ~/.config/i3status-rust/config.toml` (i3status-rs 0.40.1, theme `ctp-mocha`, icons `awesome4`). | Replace proxy + i3status-rs with `i3status-zig` directly; no wrapper. |
| Current blocks | cpu (20/60/90 thresholds; click `foot -e btop`), memory, net (`device="wlp7s0"`, format icon+SSID; click `wifi-menu`), sound (click `pavucontrol`), custom persistent `sway-kb-label` (click `swaymsg input type:keyboard xkb_switch_layout next`), time (5 s, format `%a %d/%m %R`, click `calendar`). Theme overrides: no separator, transparent idle bg, state backgrounds on info/good/warning/critical. | v1 block list: cpu, memory, net, sound, keyboard layout, time, battery, disk, weather. Preserve formats/colors/icons/actions for existing blocks. |
| Keyboard layout | Sway config has `xkb_layout "pt,us"`; `swaymsg -t get_inputs` exposes `xkb_layout_names: ["Portuguese","English (US)"]` + `xkb_active_layout_index`; `sway-kb-label` maps index to code from the config line and subscribes to `input` events via `swaymsg -m -t subscribe '["input"]'`. | Built-in block reads `xkb_layout` codes from sway config (`GET_CONFIG` via sway IPC, with config-file fallback), gets active index via sway IPC, subscribes to `input` events; no persistent sh script. |
| Calendar / popups | Previously external `gsimplecal` positioned by a shell script; now i3status-zig renders native Wayland layer-shell popups directly with wl_shm and hard-edged rectangles. Click geometry + focused output from sway IPC provide placement. | Replace gsimplecal with a native calendar widget and add a vertical volume widget (left click on sound); right click sound still opens pavucontrol. |
| Helper scripts | `i3status-rs-proxy`, `calendar`, `sway-kb-label`, `wifi-menu`, `power-menu`, `swaylock-blur`, `vivaldi`. | Proxy is removed; `sway-kb-label` absorbed; `calendar` and `wifi-menu` logic replaced by native widgets; old scripts remain unreferenced on disk except unrelated helpers. |
| Toolchain | Zig 0.17.1 (nixpkgs matches), NixOS classic `/etc/nixos` with flakes enabled, no home-manager; `graphical-session.target` active. | Same Zig 0.17 discipline as zingthingtray; `zig build` Debug loop; `nix build` release checkpoint only. |
| Environment | `pactl`/`wpctl`? `nmcli`, `swaymsg`, `jq`, `foot`, `pavucontrol`, `gsimplecal`, `foot` on PATH (sway session PATH includes `/run/current-system/sw/bin`, user profiles, flatpak exports). | Decide per-block data sources (see open questions). |

## Requirements analysis

From the i3status-rust gap review (see `doc/handover.md` for the full table):

| # | Request | Native in i3status-zig? | How |
|---|---|---|---|
| 1 | Fixed-width blocks (no layout shift) | **Yes** | Emit `min_width` (px) + `align` per block. swaybar width = `max(text_width, min_width)`; align positions text inside; click hotspot covers the block. Design widths per block and handle icon-width variation (e.g. muted icon) explicitly. |
| 2 | Click geometry for anchored popups | **Yes** | Parse swaybar click event JSON (`x`, `y`, `relative_x`, `relative_y`, `width`, `height`, `button`, `event`, `scale`); block needs `name`. Pass to actions via env vars / built-in calendar action. |
| 3 | Native calendar / popup | **Yes (native layer-shell)** | i3bar has no popup mechanism, so i3status-zig speaks raw Wayland (wl_shm + zwlr_layer_shell_v1) to render hard-edged native widgets itself. No gsimplecal/GTK; only system Pango/Cairo and xkbcommon are linked. |
| 4 | Clock centred in bar | **No — swaybar limitation** | swaybar right-aligns the entire status group; protocol has no position. Dropped. |
| 5 | Auto short keyboard-layout codes | **Yes** | Sway IPC + `xkb_layout` codes from config; subscribe to `input` events; no mapping table for the normal case. |

## Decisions

| # | Decision | Alternatives | Rationale |
|---|---|---|---|
| D1 | Zig 0.17.1, no third-party Zig dependencies, Linux/sway only; system C libraries linked only for native widget text (Pango/Cairo) and Wi-Fi keyboard input (xkbcommon). | Rust/C; link i3status-rs/wayland libs. | Matches zingthingtray discipline, fast debug builds, one small binary, minimal system deps. |
| D2 | Speak the i3bar JSON protocol directly to swaybar (header `version:1`, `click_events:true`, infinite status array, stdin click events). | Reuse i3bar/i3status crate; wrapper proxy. | Full control of block fields (`min_width`/`align`) and click geometry; removes the proxy. |
| D3 | Single-threaded event loop: poll stdin (click events) + timer for next refresh; write status updates to stdout and flush. | Reader thread + timer thread; async. | Minimal, no locks, deterministic; std.posix.poll with fd 0 and timeout is enough. |
| D4 | Configuration format: ZON (`std.zon.parse`, comments allowed, no dependencies). | JSON; small custom format; keep TOML (no std parser). | Native Zig, typed config via `std.zon.parse`, no deps. |
| D5 | Fixed widths: per-block `min_width` in pixels + `align` (configurable); defaults calibrated to the current bar font/bar; no font measurement in-process (swaybar measures text; status generator cannot read pango metrics without C deps). Varying-width icons (e.g. muted) are handled by splitting the icon and value into adjacent fixed-width sub-blocks with `separator=false`, `separator_block_width=0` (same block `name`/action so clicks work on both). | Character-cell widths; font measurement via pango/fontconfig (C deps); single block per item with padding tricks. | swaybar's min_width is pixels; split slots keep the value column fixed regardless of icon width. |
| D6 | Click actions: generic external command configured per block/button, spawned with geometry environment variables (`I3S_*` contract); built-in widget actions (calendar, volume, disk, battery, Wi-Fi) and layout switch. External commands are single-instance per command string via an advisory `flock` lock held for the command's lifetime (lock file in `$XDG_RUNTIME_DIR`), so repeated clicks are ignored while the action is still running and the lock survives a bar restart. | Fork a new instance on every click; process-name matching. | Reuses existing scripts (btop, pavucontrol) without opening duplicate windows; no process-name heuristics. |
| D7 | Popup widgets: native Wayland layer-shell surfaces (overlay layer, XRGB8888 wl_shm buffers) rendered by i3status-zig with hard-edged Cairo rectangles and runtime Pango/Cairo text. Calendar replaces gsimplecal; sound left click opens a vertical slim-rail volume widget, right click keeps pavucontrol; later D20/D21 add disk, battery and Wi-Fi widgets. Esc/click-outside/toggle closes. Placement centers under the clicked block clamped to the focused output; single-output limitation documented for v1. | gsimplecal/GTK/gtk-layer-shell; external helper process; pre-rasterized bitmap atlas (rejected: font mismatch). | Native in-process popups matching bar typography; only system Pango/Cairo linked, no GTK dependency. |
| D8 | Keyboard layout: sway IPC client (raw protocol on `$SWAYSOCK`, `GET_CONFIG`, `GET_INPUTS`, `SUBSCRIBE ["input"]`, `RUN_COMMAND`). Codes come from `xkb_layout` directives in sway config (fetched via `GET_CONFIG` with config-file fallback; block and single-line forms, comments stripped) indexed by `xkb_active_layout_index`. If no codes are available, a two-letter display name is used as-is; there is no hardcoded language-name mapping. | `swaymsg` + `jq` subprocesses; i3status-rust-style mapping table; hardcoded display-name translation table. | No subprocess/jq; config is the source of truth; no locale-dependent magic table. |
| D9 | Theme/icons: string glyphs (Nerd Font `awesome4` codepoints) configured per block; Catppuccin Mocha palette defaults; state colors background info/good/warning/critical + foreground `#1e1e2e`. | Image assets, icon-theme lookup. | swaybar text blocks are Pango text; no assets; mirrors current look. |
| D10 | Nix: flake package + dev shell scaffolded; no NixOS/home-manager module until needed (status_command runs from sway config with session PATH, not systemd). | Home-manager module now. | Keep initial package simple; add module later if asked. |
| D11 | Dev workflow: `zig build` Debug loop (~0.3 s); `nix build .` only at release checkpoints; docs in `doc/` as source of truth; `doc/zig-0.17.md` + `tools/zig_probe.zig` copied from zingthingtray. | Same as zingthingtray. | Proven on this machine. |
| D12 | v1 block scope: cpu, memory, net (`wlp7s0`), sound, keyboard layout, time, plus battery, disk and weather. Existing blocks preserve current formats/icons/thresholds/actions; all configurable. | Current six blocks only; adding a generic custom block. | User expanded v1 scope to include battery, disk and weather. |
| D13 | Data sources: cpu/memory from `/proc/stat` and `/proc/meminfo`; sound via `wpctl`; net/SSID via `nmcli`, with timeouts and cached values; battery from `/sys/class/power_supply` (`capacity`, fallback `capacity_level`) plus BlueZ batteries parsed from `upower -d`; disk via `df -P -B1` (coreutils; std has no statvfs wrapper); disk popup enumerates `/proc/mounts`, whitelists real local filesystems (including `iso9660`/`udf` for mounted ISO images/USB partitions), dedupes devices and skips the `/nix/store` bind mount. Weather is config-driven HTTP via `curl` with URL template/API key/headers/locations and JSON `value_path`; without configured API/location it renders the placeholder. Battery/disk/weather are opt-in blocks. | `pactl`; `iw` + `/proc/net/wireless`; C PipeWire/Pulse/NetworkManager APIs; hardcoded weather provider. | Tools already on session PATH, bounded timeouts, no C APIs; user supplies API credentials/locations without code changes. |
| D14 | Refresh model: single poll loop with per-block intervals and timeout = time to next deadline, plus a sway input-event subscription fd for keyboard updates. Defaults: cpu/memory/sound 1 s, net/time/keyboard 5 s, disk 10 s, battery 30 s, weather 300 s. | Fixed tick recomputing all blocks. | Deterministic, single-threaded output loop; keyboard reacts immediately to sway events. |
| D15 | Native popup implementation: raw Wayland client over `$WAYLAND_DISPLAY` (wl_display/wl_registry/wl_compositor/wl_shm/wl_seat + zwlr_layer_shell_v1), wl_shm buffers via memfd + SCM_RIGHTS, keyboard interactivity exclusive for Esc/click-outside close. Shapes are hard-edged Cairo rectangles; text is rendered at runtime with Pango/Cairo using `JetBrainsMono Nerd Font 10.5`, RGB subpixel antialiasing, fractional glyph positions and single-paragraph layout matching swaybar. Build links system Pango/Cairo (pkg-config in Nix; Nix-store dev fallback for plain `zig build`). | Pre-rasterized bitmap atlas; GTK/gtk4-layer-shell; libwayland-client. | Matches bar font rendering; only Pango/Cairo linked (no GTK); raw Wayland subset kept minimal. |
| D16 | Popup code organization: `src/popup/` hosts the generic layer-shell popup manager, shared Cairo canvas/palette, raw Wayland client, Pango text layer and xkbcommon wrapper; `src/widgets/` owns each widget's state/commands/rendering/input (calendar, volume, disk, battery, Wi-Fi). Widgets know nothing about Wayland buffers/events. | Single `popup.zig` monolith; per-widget Wayland clients. | Clear responsibility split; widgets are independently testable; shared host avoids duplicated protocol code. |
| D17 | Popup typography source: by default native popup text uses the running sway bar's font, read via sway IPC `GET_BAR_CONFIG` (first configured bar) at popup-manager init; config `font` is an optional override; fallback is `JetBrainsMono Nerd Font 10.5`. | Hardcoded font; separate manual config only; parsing sway config file text. | Matches the live bar without duplicating sway config; IPC returns the resolved bar font (including fontconfig aliases). |
| D18 | Centered bar item: per-block `.centered = true`, validated to at most one block. Removed from the right-aligned i3bar status array and rendered by a persistent native layer-shell surface anchored top only (no left/right anchor → compositor centres horizontally), bottom layer like swaybar (so sway hides it in fullscreen), opaque bar-colored background, same block formatting/theme/actions. Clicks synthesize normal `I3S_*` geometry centred on the output so popups anchor under it. | Spacer blocks in swaybar status line (tray-width dependent); separate bar tool; fixed tray-width offset. | Exact output centre independent of tray/status-line layout; reuses existing Wayland/Pango code. |
| D19 | Configurable popup presentation/data: `config.widgets` exposes `background` (null → sway bar background from `GET_BAR_CONFIG`, fallback `#1e1e2e`), `surface`/`surface_alt`/`border`, calendar geometry + `week_start`, and volume sink + widget/rail/knob geometry. Sway `GET_BAR_CONFIG` parsing provides font, bar background/statusline colors, bar height and edge padding; popup/centered palettes use these with config overrides. Block threshold defaults are centralized in `config.zig` (`defaultThresholds`/`effectiveInfo/Warning/Critical`) instead of duplicated in `blocks.zig`. | Hardcoded palette/layout/sink/thresholds in widgets/modules; popup background fixed #1e1e2e; only font from sway. | Matches live swaybar theme/metrics, configurable UI, single source of truth for defaults. |
| D20 | Disk usage popup, battery level fallback, configurable weather: `.widget = .disk` action opens a Cairo/Pango popup listing each unique local real filesystem from `/proc/mounts` (whitelisted fstypes, duplicate devices and `/nix/store` bind mount skipped) with name, horizontal bar and used/total percent. Battery auto-scans all `/sys/class/power_supply` devices with `type=Battery` (optional `.battery` pins one), shows the lowest/worst on the bar (numeric percent or `capacity_level` fallback), and `.widget = .battery` opens a list of device name, level/percent and status. Weather adds per-block `api_url`/`api_key`/`headers`/`locations`/`value_path`/`format`; `curl` fetches JSON and a dot path extracts the value; placeholder when unconfigured. | Hardcoded provider/device lists; weather-only placeholder. | Completes battery/disk/weather scope with configurable sources and credentials. |
| D21 | Wi-Fi widget: native layer-shell list anchored under the net block (`net` left click `.widget = .wifi`), `nmcli` backed. Auto-refresh: rescan on open + every 10s, poll cached list every 1s preserving selection/filter; no R row, no nmtui row. Type-to-filter and inline masked password input using compositor xkb keymap via xkbcommon (keycode = evdev + 8); saved profiles via `connection up id`, open networks direct, secured new prompt password; stays open showing Connected status; async nmcli jobs on a worker thread; config `.widgets.wifi` geometry/timers/prompt/labels. | fuzzel menu; synchronous nmcli; hardcoded US keymap. | Matches existing menu behavior without external popup, auto-refreshes, supports real keyboard layout input, does not block bar output loop. |
| D24 | Bluetooth widget (see `doc/bluetooth-plan.md`): opt-in `.bluetooth` block; fixed Nerd Font glyphs for off/on/connected + connected count, hidden without adapter. Popup views: paired list (BlueZ `Icon` hint mapped to local glyph codepoints, battery, Connect/Disconnect, row→details), details (Trust/Untrust, Forget/Remove confirmation), scan (RSSI, Pair, 20s auto-stop/Stop), native pairing prompts (confirm/PIN/passkey masked input via xkbcommon), adapter-off/empty, discoverable toggle. State via `busctl --system --json=short ... GetManagedObjects`; actions via `bluetoothctl`; persistent `bluetoothctl --timeout 30 scan on` child for discovery; no BlueZ/D-Bus build dependency; daemon-lifetime `src/bluetooth.zig` service owns a persistent `bluetoothctl --agent KeyboardDisplay` default agent (widget- and device-initiated pairing prompts auto-open the popup), snapshot polling and transient `notify-send` connect/disconnect notifications matching Blueman (`<name>` / `Connected NN%|Connected|Disconnected`). Intended to replace `blueman-applet` (temporary migration fallback only). | Flat all-buttons row; Blueman-only pairing; linked libbluetooth/libdbus; agent/pairing only while popup open. | Full native paired management + pairing + discoverable + notifications with minimal build deps; replaces the Blueman applet; detailed handover in `doc/bluetooth-plan.md`. |
| D23 | Removable-storage widget: opt-in `.removable` block detects USB/SD/MMC physical devices via `lsblk -J -b` (`rm`/`hotplug`/`tran=usb|mmc`, excluding optical/empty readers/internal disks); hidden when none attached; shows icon + physical-device count. Left click opens a native popup with a title bar, one header per physical device (single `Mount`/`Unmount` button), and a tree of partitions below; each partition block shows name, size/filesystem, and the full mount path or `Unmounted` on three lines. Mount mounts all unmounted mountable partitions; Unmount unmounts all mounted partitions of the device, verifies none remain mounted, then runs `udisksctl power-off` on the parent disk; any unmount failure prevents power-off and reports the error; after the follow-up refresh, the popup closes automatically when no removable devices remain. Async worker thread, bounded timeouts, wheel scrolling, 1s popup refresh / 2s bar poll. | Per-partition buttons; hardcoded device list; synchronous udisks2 code. | Matches daily USB/SD use, keeps one action per physical device, and makes safe removal atomic without blocking the bar loop. |
| D22 | Hover feedback: manager dispatches `wl_pointer.enter`/`motion`/`leave` only to widgets with interactive hit targets; hover highlights interactive items only (calendar prev/next buttons and title, volume rail/knob, Wi-Fi network rows) and clears on leave. Non-interactive items (calendar day cells, disk/battery rows, Wi-Fi input/status line) and bar blocks never highlight. Native surfaces set cursor shape explicitly via `wp_cursor_shape_manager_v1` (default arrow on non-interactive areas, pointer hand on interactive items and the centered clickable item) so stale cursor images from other surfaces cannot leak in. Bar blocks cannot support hover because i3bar delivers click events only. | CSS-like hover on bar blocks; hover on all rows/areas; leaving cursor shape to the compositor's previous image. | Makes interactive controls responsive without implying non-interactive items are clickable; respects protocol limits and Wayland cursor semantics. |

## Architecture (proposed)

```
src/main.zig        parse flags/config, install signal handlers, run the event loop
src/config.zig      ZON config loading: theme/icons, widget layouts, blocks, validation
src/protocol.zig    i3bar output: header, status arrays, block fields, JSON escaping;
                    stdin click-event parsing (strip `[`/`,` framing, JSON object)
src/blocks.zig      block model + implementations: cpu, memory, net, sound, keyboard layout,
                    time, battery, disk, removable, bluetooth, weather; each returns fields/text/color/background/
                    min_width/align
src/sway.zig        sway IPC client over $SWAYSOCK: GET_INPUTS, SUBSCRIBE ["input"],
                    GET_OUTPUTS, GET_TREE, RUN_COMMAND (for layout switch and popup placement)
src/actions.zig     click dispatch: built-in widget actions, popup placement, external commands
src/popup/manager.zig  generic layer-shell popup host (lifecycle, buffers, input, dispatch)
src/popup/ui.zig       shared Rect/Rgb/Palette/Cairo Canvas
src/popup/wayland.zig  minimal raw Wayland client (wl_shm, layer-shell, seat/pointer/keyboard)
src/popup/text.zig     Pango/Cairo text rendering matching swaybar font options
src/popup/xkb.zig      xkbcommon wrapper for keyboard input (layout/modifiers)
src/widgets/calendar.zig   calendar widget (date math, month grid, hit testing)
src/widgets/volume.zig     vertical volume widget (wpctl, slim rail, hit testing)
src/widgets/disk.zig       all-disks usage widget
src/widgets/battery.zig    battery list widget (auto-scanned devices)
src/widgets/wifi.zig       Wi-Fi list widget (nmcli auto-refresh, filter, password)
src/widgets/removable.zig  removable storage tree widget (lsblk + udisksctl)
src/bluetooth.zig          Bluetooth backend/service (BlueZ snapshot, persistent agent, scan, notifications)
src/widgets/bluetooth.zig  Bluetooth popup widget (paired list/details, scan, pairing prompts)
src/centered/centered.zig  unique top-center layer-shell bar item
build.zig(+.zon)    build; `zig build test` runs unit tests
flake.nix           package (zigStdenv + zig.hook, ReleaseSafe) + devShell
doc/                plan, milestones, protocols, handover, Zig 0.17 patterns
tools/zig_probe.zig hermetic Zig 0.17 API probe
```

### Data flow

```
swaybar ──spawn──▶ i3status-zig
   ▲                    │ stdout: header line + infinite JSON status arrays
   │                    │
   └── click event ────▶│ stdin: `[\n` then `{name,button,x,y,relative_x,relative_y,width,
                        │ height,event,scale}` lines (`,` prefixed after the first)
                        ▼
              dispatch by block name
                ├─ external command with I3S_* geometry env (btop, pavucontrol)
                ├─ keyboard layout: sway IPC RUN_COMMAND xkb_switch_layout next
                └─ native layer-shell widgets: calendar, volume, disk, battery, Wi-Fi, removable storage
```

### Event loop

* Write header `{"version":1,"click_events":true}` + newline, flush.
* Immediately write the first status: `[` + JSON array of blocks, flush.
* Poll `stdin` (fd 0) with timeout = time until the next block refresh (time block 5 s, etc.).
* On stdin readable: read lines, skip `[` and leading `,`, parse JSON click event; dispatch by
  `name`/`button`.
* On timer: recompute due blocks, emit `,\n` + next status array (no closing `]`), flush.
* Keep stdin non-blocking or use poll before read so output refreshes are never blocked by
  click input; never block on click commands (spawn detached / reaped).
* Handle EOF on stdin (swaybar gone) by exiting; SIGTERM/SIGINT exit cleanly.

### Block model

Each block emits the swaybar-supported fields: `name` (required for clicks), `instance`,
`full_text` (plain text with Nerd Font glyphs; `markup` default none), `color`, `background`,
`border`/border sides if needed, `min_width` (px), `align` (`left`/`center`/`right`),
`separator` (false; bar uses `separator_symbol ""`), `separator_block_width`, `urgent`.
Defaults from the current theme: Catppuccin Mocha, idle transparent bg, state backgrounds for
info/good/warning/critical.

### Testing

Unit tests for: i3bar JSON framing (header, status arrays, comma placement, escaping),
click-event stripping/parsing (including `[\n` and `,{...}`), min_width/align emission,
config parsing and validation, keyboard layout code selection (index → code list,
missing/unknown names), sway IPC message encode/decode, calendar date math and hit testing,
volume slider math and hover, disk/battery/Wi-Fi parsing and hover, block formats
(cpu/memory/sound/net/time) from fixed inputs. No live sway socket / /proc / network
dependencies in tests.

## Risks and mitigations

| Risk | Mitigation |
|---|---|
| Fixed pixel `min_width` depends on font/bar; text wider than slot shifts again | Choose generous defaults tested against JetBrainsMono Nerd Font 10.5; make widths configurable; test with worst-case values (CPU 100%, muted icon, long SSID). |
| Icon width changes (muted 2-glyph icon) inside fixed slot | Decide consistent glyph widths or split icon/value into adjacent fixed-width blocks with `separator=false`/0 spacing; verify visually on the real bar. |
| Click coordinates are output-local; multi-output anchors need the clicked output origin | Single output now; use `GET_OUTPUTS` focused as fallback; document limitation or derive output from IPC if multi-output is enabled later. |
| sway IPC protocol details (magic string, length, JSON payload) | Verify with a probe/tests; read sway IPC docs/source; keep IPC client small and test message framing. |
| External tools for sound/net (pactl/wpctl/nmcli) may be missing or slow | Use timeouts and cached values; fall back to placeholders; document dependencies; choose simplest source (proc/sysfs where possible). |
| Sway config `xkb_layout` parsing (includes, multiple keyboard sections, quotes) | Fetch config via `GET_CONFIG` (file fallback), strip comments, accept block and single-line `xkb_layout` directives, skip empty code lists; tests. Config files included from elsewhere are not followed yet; a two-letter active name still works and the config path can be pointed at via `SWAY_CONFIG`. |
| i3bar streaming JSON parsing quirks in swaybar (header must arrive completely first, comma framing) | Follow `doc/protocols.md`; test live with swaybar early (M1) and keep a plain-text fallback only for debugging. |
| No popup support in protocol | Native layer-shell popups rendered in-process; focused-output placement; documented multi-output limitation. |
