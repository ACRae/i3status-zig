# i3status-zig

A minimal [i3bar JSON protocol](https://swaywm.org) status generator for **swaybar**, written
in Zig. The core status generator has no third-party Zig dependencies; the native popup
widgets link the system **Pango/Cairo** libraries for text rendering so their typography
matches swaybar, and **libxkbcommon** for keyboard-layout-aware Wi-Fi text input. It replaces the i3status-rust + proxy setup on this NixOS + sway machine and
fixes the gaps i3status-rust never solved natively:

* fixed-width blocks (`min_width` + `align`) with adjacent fixed icon/value slots so values
  changing (mute, CPU 100%) never shift the bar;
* native click geometry (`x`, `relative_x`, `width`, `height`, …) exposed to external click
  commands as `I3S_*` environment variables and used by the built-in calendar action;
* a unique centered bar item (`.centered = true`) rendered at the exact horizontal centre of
  the output, independent of swaybar's right-aligned status line and tray;
* a built-in keyboard-layout block that derives the short layout code (PT/US) from sway's
  `xkb_layout` directives (fetched via sway IPC `GET_CONFIG`, with config-file fallback) and
  the active layout index from `GET_INPUTS`;
* no proxy wrapper script — swaybar talks to i3status-zig directly.

The exact centre-of-bar clock request is a swaybar limitation (swaybar right-aligns the whole
status line) and is out of scope.

## Status

**v0.1.7** — all milestones M0–M11 are implemented and live-tested in swaybar: the i3bar
protocol loop, keyboard layout over direct sway IPC, core blocks, fixed-width slots, click
geometry and built-in actions, a unique centered bar item, native layer-shell widgets
(calendar, volume, disk, battery, Wi-Fi), configurable presentation and HTTP weather, and
hover feedback. v0.1.1 limits hover highlighting to interactive items and sets cursor shapes
explicitly on native surfaces; v0.1.2 makes keyboard layout codes config-driven with no
hardcoded language-name fallback; v0.1.3 makes external click actions single-instance per
command; v0.1.4 adds the removable-storage block and tree popup widget; v0.1.5 redesigns the
popup with full mount paths and auto-closes it after ejecting the last device; v0.1.6 shows
`iso9660`/`udf` mounts in the disk popup and gives each disk row a full-width usage bar;
v0.1.7 hides the centered item in fullscreen and shows the hand cursor on it only when it has
a left-click action. Unreleased: native Bluetooth block/widget (`.bluetooth`), intended to
replace `blueman-applet`, including paired-device management, discoverable mode, a
persistent pairing agent for widget- and device-initiated pairing, and connect/disconnect
notifications matching Blueman — see [doc/bluetooth-plan.md](doc/bluetooth-plan.md). See
[CHANGELOG.md](CHANGELOG.md), [doc/plan.md](doc/plan.md),
[doc/milestones.md](doc/milestones.md), [doc/protocols.md](doc/protocols.md) and the
[handover notes](doc/handover.md).

## Build and test

Requires Zig 0.17.1 plus the Pango/Cairo development/shared libraries (PangoCairo, Pango,
Cairo, GObject, GLib) and libxkbcommon. The flake devShell provides `zig`, `pkg-config`,
`pango`, `cairo`, `glib` and `libxkbcommon`; on this NixOS machine plain `zig build` also
finds the 64-bit Nix store dev files when `pkg-config` is not on PATH.

```sh
zig build                          # Debug build -> zig-out/bin/i3status-zig
zig build run
zig build test --summary all
zig test tools/zig_probe.zig       # Zig 0.17 std API probe
zig fmt --check src build.zig tools
```

With Nix (release checkpoint only, see `AGENTS.md`):

```sh
nix build .        # or: nix run .
```

## Usage

```sh
i3status-zig [--config PATH] [--version] [--help] [--calendar]
```

The status command is `i3status-zig` directly (swaybar writes click events to its stdin and
reads the i3bar JSON protocol from stdout). Without `--config` it reads
`$XDG_CONFIG_HOME/i3status-zig/config.zon` (or `~/.config/i3status-zig/config.zon`) if
present and otherwise uses built-in defaults matching the current bar. `--calendar` opens the
native calendar popup with the right-aligned fallback position (for a sway keybind).
Configuration errors print the file/line diagnostics and exit non-zero.

## Blocks

Default built-in blocks: `cpu`, `memory`, `net` (`wlp7s0`), `sound`, `keyboard`, `time`.
Additional block kinds available when added to config: `disk` (`df`, left click opens the
all-disks usage popup), `battery` (auto-scans `/sys/class/power_supply` for every `type=Battery`
device and adds Bluetooth/BlueZ batteries from `upower -d` — mouse, keyboard, laptop, etc.;
optional `.battery = "name"` pins one sysfs device; UPower entries also act as a fallback if a
sysfs device transiently misses a scan; bar shows the worst/lowest device and left click lists
all devices with name, level/percent and status), `weather` (HTTP API configured with
URL/credentials/headers/locations/JSON `value_path`; renders a placeholder until an API URL,
value path and location are configured), `removable` (USB/SD/MMC storage: hidden
unless a physical removable device with media is attached, shows icon + physical device count;
left click opens the mount/unmount popup), and `bluetooth` (opt-in: hidden without an adapter;
dynamic off/on/connected glyphs plus connected-device count; left click opens the native
Bluetooth popup replacing `blueman-applet`).

Data sources: `/proc/stat` and `/proc/meminfo` for cpu/memory, `wpctl` for sound, `nmcli` for
net (`nmcli`/`wpctl` calls have timeouts and cached fallbacks), `/sys/class/power_supply` for
battery (`capacity` or `capacity_level`), `df -P -B1` for disk and the disk popup (devices are
deduplicated; bind mounts such as `/nix/store` are skipped), `lsblk` for removable-device
detection with `udisksctl` for mount/unmount/power-off, `curl` for configured weather APIs,
`busctl --system --json=short` for BlueZ state and `bluetoothctl` for Bluetooth
power/scan/pair/device actions (persistent `KeyboardDisplay` pairing agent and discovery
child; `notify-send` for connect/disconnect notifications), and direct sway IPC (`$SWAYSOCK`)
for keyboard layout, input events, outputs/tree and commands. Native popup text is rendered
at runtime with Pango/Cairo using the bar font (`JetBrainsMono Nerd Font 10.5`) and swaybar's font options (RGB subpixel
antialiasing, fractional glyph positions, single-paragraph layout).

Fixed widths: icon and value are emitted as adjacent blocks with the same `name`/click
action, `separator = false`, `separator_block_width = 0`, and per-slot `min_width`/`align`
(configurable via `icon_width`/`value_width`; single blocks use `min_width`). Defaults are
calibrated for JetBrains Mono at bar size 10.5: icons 28px (sound 46px for the two-glyph
muted icon), cpu/sound value 56px, memory 156px, net 160px, keyboard 36px, time 148px. If
text or fonts grow, increase the widths in the config so blocks never shift.

To opt out of fixed widths (natural text width like the old i3status-rust bar):
set `.split = false` and `.min_width = 0` on each block, and remove/ignore
`icon_width`/`value_width`. Alternatively keep split slots but set `.icon_width = 0` and
`.value_width = 0` for natural-width icon/value sub-blocks. With `min_width = 0`, swaybar uses
the measured text width, so values can shift as they change.

## Configuration (ZON)

All fields are optional; missing fields use the defaults below.

```zig
.{
    .bar_height = 25,
    .bar_gap = 4,
    // .font = "JetBrainsMono Nerd Font 10.5", # optional override; default from sway bar config
    .widget_margin = 4,
    .edge_padding = 8,
    .theme = .{
        .foreground = "#cdd6f4",
        .idle_bg = "#00000000",
        .info_bg = "#89b4fa",
        .good_bg = "#a6e3a1",
        .warning_bg = "#f9e2af",
        .critical_bg = "#f38ba8",
        .state_fg = "#1e1e2e",
    },
    .widgets = .{
        .background = null,
        .surface = "#313244",
        .surface_alt = "#45475a",
        .border = "#585b70",
        .calendar = .{ .width = 216, .height = 206, .week_start = .monday },
        .volume = .{ .sink = null, .width = 72, .height = 210, .rail_width = 4, .knob_width = 20, .knob_height = 8 },
        .disk = .{ .width = 480, .row_height = 28, .margin = 10, .bar_height = 8 },
        .battery = .{ .width = 480, .row_height = 28, .margin = 10 },
        .wifi = .{ .width = 392, .row_height = 24, .margin = 8, .max_rows = 8, .refresh_interval_ms = 1000, .rescan_interval_ms = 10000 },
        .removable = .{ .width = 560, .row_height = 28, .line_height = 18, .margin = 10, .max_rows = 8, .status_height = 22, .button_width = 84, .refresh_interval_ms = 1000 },
        .bluetooth = .{ .width = 620, .row_height = 28, .line_height = 18, .margin = 10, .max_rows = 8, .status_height = 22, .button_width = 140, .refresh_interval_ms = 1000, .scan_duration_ms = 20000, .notifications = true },
    },
    .blocks = .{
        .{
            .kind = .cpu,
            .info = 20, .warning = 60, .critical = 90,
            .clicks = .{ .{ .button = 1, .cmd = "foot -e btop" } },
        },
        .{ .kind = .memory },
        .{
            .kind = .net,
            .device = "wlp7s0",
            .clicks = .{ .{ .button = 1, .action = .{ .widget = .wifi } } },
        },
        .{
            .kind = .sound,
            .clicks = .{
                .{ .button = 1, .action = .{ .widget = .volume } },
                .{ .button = 3, .cmd = "pavucontrol" },
            },
        },
        .{
            .kind = .keyboard,
            .clicks = .{ .{ .button = 1, .action = .layout_next } },
        },
        .{
            .kind = .time,
            .format = "%a %d/%m %R",
            // .centered = true, // at most one block; renders at output centre
            .clicks = .{ .{ .button = 1, .action = .{ .widget = .calendar } } },
        },
        // Optional, off by default:
        // .{ .kind = .disk, .mount = "/", .clicks = .{ .{ .button = 1, .action = .{ .widget = .disk } } } },
        // .{ .kind = .battery, .clicks = .{ .{ .button = 1, .action = .{ .widget = .battery } } } },
        // .{ .kind = .removable, .clicks = .{ .{ .button = 1, .action = .{ .widget = .removable } } } },
        // .{
        //     .kind = .bluetooth,
        //     .interval_ms = 5000,
        //     .split = false,
        //     .min_width = 0,
        //     .clicks = .{ .{ .button = 1, .action = .{ .widget = .bluetooth } } },
        // },
        // .{
        //     .kind = .weather,
        //     .api_url = "https://api.example/weather?lat={lat}&lon={lon}&key={api_key}",
        //     .api_key = "YOUR_KEY",
        //     .headers = .{ .{ .name = "Authorization", .value = "Bearer {api_key}" } },
        //     .locations = .{ .{ .name = "Lisbon", .lat = 38.7, .lon = -9.1 } },
        //     .value_path = "current.temperature_2m",
        //     .format = "{location} {value}°C",
        // },
    },
}
```

Top-level fields: `bar_height`, `bar_gap`, `widget_margin`, `edge_padding`, `theme`,
`widgets`, `blocks`, and optional `font`. By default native popup text uses the running sway
bar's font, read via sway IPC (`GET_BAR_CONFIG`), falling back to
`JetBrainsMono Nerd Font 10.5`; setting `font` overrides it.

`widgets` configures the native widgets and centered item: `background` (null = sway bar
background from `GET_BAR_CONFIG`, fallback `#1e1e2e`), `surface`/`surface_alt`/`border`
(Catppuccin surface colors), `calendar` (width, height, margins, header/weekday/grid/cell
geometry, `week_start = .monday` or `.sunday`), `volume` (`sink` — null uses the sound
block's `sink` or `@DEFAULT_AUDIO_SINK@` — plus width, height, slim rail and knob geometry),
`disk` (width, row_height, margin, bar_height, numbers_gap) for the all-disks usage popup, `battery` (width, row_height, margin, name_gap, value_gap) for the all-batteries popup,
`wifi` (width, row_height, margin, max_rows, refresh_interval_ms, rescan_interval_ms,
prompt, scanning_label) for the Wi-Fi widget, `removable` (width, row_height, line_height,
margin, max_rows, status_height, button_width, refresh_interval_ms) for the removable-storage
popup, and `bluetooth` (width, row_height, line_height, margin, max_rows, status_height,
button_width, refresh_interval_ms, scan_duration_ms, notifications) for the Bluetooth popup.

Per-block fields: `kind`, `name`, `instance`, `interval_ms`, `icon`, `icon_width`,
`value_width`, `min_width`, `text_align` (`.left`/`.center`/`.right`; emitted as the i3bar
`align` field), `split`, `centered` (at most one block may set `true`), `format`, thresholds
`info`/`warning`/`critical`, `device`, `sink`, `mount`, `battery`, `lat`, `lon`,
`placeholder`, `api_url`, `api_key`, `headers`, `locations`, `value_path`, and `clicks`.
For `battery`, omitting `.battery` scans all `type=Battery` devices and shows the worst/lowest
one; setting `.battery = "hidpp_battery_0"` (or an absolute sysfs path) pins a single device.
Weather URL/templates support `{lat}`, `{lon}`, `{location}`, `{api_key}`, `{value}`
placeholders; `value_path` is a dot-separated JSON path into the API response.

Click actions: each click entry has `button` (X11 button number: 1 left, 2 middle, 3 right,
4–7 wheel, 8/9 side/extra; `0` matches any button), and either `cmd` (run via `/bin/sh -c`
with the geometry env vars below) or `action` (`.{ .widget = .volume }`,
`.{ .widget = .calendar }`, `.{ .widget = .disk }`, `.{ .widget = .battery }`,
`.{ .widget = .wifi }`, `.{ .widget = .removable }`, `.{ .widget = .bluetooth }` or `.layout_next`). Custom `cmd` scripts work for any matching button
on normal and centered blocks. External commands are spawned detached and reaped off the
output loop, and are single-instance per command string: while a command is still running,
clicking its action again does nothing (implemented with an advisory `flock` lock in
`$XDG_RUNTIME_DIR`). Closing the command releases the lock for the next click.
Default mapping: net left-click opens the native Wi-Fi widget, time left-click opens the
native calendar, sound left-click opens the native volume widget, sound right-click opens
`pavucontrol`, and keyboard left-click switches layout. Disk, battery, removable-storage and
Bluetooth left-click actions open their native popups when those optional blocks are
configured.

### Click environment variables

External click commands receive the parent environment plus:

`I3S_BLOCK_NAME`, `I3S_INSTANCE`, `I3S_BUTTON`, `I3S_EVENT`, `I3S_X`, `I3S_Y`,
`I3S_RELATIVE_X`, `I3S_RELATIVE_Y`, `I3S_WIDTH`, `I3S_HEIGHT`, `I3S_SCALE`,
`I3S_CENTER_X` (pixel values rounded to integers; `I3S_CENTER_X = x - relative_x + width/2`).

### Centered bar item

Setting `.centered = true` on a block moves it out of the right-aligned i3bar status array
into a persistent native layer-shell surface anchored to the top edge. Layer-shell centres a
top-anchored surface with no left/right anchor horizontally, so the item sits at the exact
output centre (960px on a 1920px output) regardless of tray width or other blocks. It uses
the same bottom layer as swaybar, so sway hides it together with the bar in fullscreen. Only one
block may set `centered`; multiple entries are rejected as an invalid config. The centered
item keeps its block formatting, theme/state backgrounds, refresh interval and click actions;
its clicks synthesize normal `I3S_*` geometry centred on the output, so the calendar popup
opens centred beneath it. Its cursor shows the pointer hand only when a left-click action is
configured. Multi-output anchoring uses the focused output (same v1 limitation).

### Disk usage popup (`.{ .widget = .disk }`)

The disk popup lists local real filesystems (ext/xfs/btrfs/vfat/exfat/ntfs/f2fs/iso9660/udf)
with two-line rows: mountpoint name on the left and `used/total percent` numbers on the right
of the first line, then a full-width horizontal usage bar beneath. Long mountpoint names are
ellipsized if needed, but never squeeze the usage bar. Bind mounts and duplicate devices are skipped, so
`/nix/store` (same ext4 device as `/`) is not listed separately.

### Battery popup (`.{ .widget = .battery }`)

Left click opens a vertical list of all discovered battery devices: model/name on the left,
level or percent in the middle-right, and raw status (`Discharging`, `Charging`, `Full`, …) on
the right. The bar block itself shows the worst/lowest battery using icon + level/percent and
state colors.

### Removable storage widget (`.{ .widget = .removable }`)

The removable block detects USB/SD/MMC devices via `lsblk`. It is hidden when no physical
removable device with media is present; otherwise it shows an icon plus the number of
physical devices (not partitions). Left click opens a native popup anchored under the block.
The popup has a `Removable storage` title, then one card/header per physical device with a
single `Mount`/`Unmount` button. Partitions appear under the header as a tree (`├─`/`└─`) with
three lines per partition: name, size/filesystem, and the full mount path (or `Unmounted`).
The popup status line shows operation progress and errors. `Mount` mounts all unmounted
mountable partitions of that device; `Unmount` unmounts all mounted partitions of the device
and then powers off the parent disk with `udisksctl power-off`. If any unmount fails (e.g.
busy), the device is not powered off and the error appears in the popup status line. When
unmounting removes the last removable device, the popup closes automatically. Wheel
scrolling moves through entries beyond the visible area. Requires `lsblk` and `udisksctl`
(udisks2). Partition rows are informational; only device buttons highlight on hover.

### Wi-Fi widget (`.{ .widget = .wifi }`)

Left click on the network block opens a native Wi-Fi list anchored under it. It auto-refreshes
(no `r) rescan` entry): triggers `nmcli device wifi rescan` on open and every 10s while open,
and polls the cached NetworkManager list every 1s while preserving selection/filter. Typing
filters SSIDs (case-insensitive substring), arrows move, Enter/click connects, Esc closes.
Saved profiles use `nmcli connection up id`; open networks connect directly; new secured
networks show an inline masked password prompt (Enter connects, Esc returns to list).
Successful connections keep the widget open showing `Connected to SSID`. There is no nmtui
row; `wifi-menu` remains available as an external `cmd` if wanted. Keyboard text uses the
compositor's xkb keymap/layout via xkbcommon.

### Bluetooth widget (`.{ .widget = .bluetooth }`)

The opt-in `.bluetooth` block is hidden when no Bluetooth adapter exists; otherwise it shows
dynamic glyphs for powered off/on/connected plus the connected-device count when non-zero.
Left click opens the native popup anchored under the block. The popup replaces
`blueman-applet` for daily use:

- **Paired list:** connected devices first, then alphabetical; each row shows the device-type
glyph (fixed Nerd Font codepoint mapped from BlueZ `Icon`), name, battery percentage when
reported, `Connected`/`Disconnected`, and a `Connect`/`Disconnect` button; clicking a row opens
details. Wheel scrolls long lists.
- **Details:** glyph, name, `Icon` hint + MAC, status, paired/bonded/trusted/battery flags, and
buttons for connect/disconnect, trust/untrust, and forget/remove with a confirmation view.
- **Scan view:** unpaired discovered devices sorted by RSSI descending then name, with
`-NN dBm`/`—` and `Pair`; scanning stops automatically after `scan_duration_ms` (20 s), `Stop`
ends early, and `Back` stops discovery. Uses a persistent `bluetoothctl --timeout 30 scan on`
child while active.
- **Discoverable mode:** header toggle reflects `Adapter1.Discoverable` with active styling
(BlueZ's `DiscoverableTimeout` still applies).
- **Pairing:** native prompts for passkey confirmation, masked PIN/passkey input (digits via
xkbcommon, Enter submits, Esc cancels), display PIN/passkey, accept-pairing and authorize-service
confirmations. A daemon-lifetime `bluetoothctl --agent KeyboardDisplay` default agent handles
both widget-initiated pairing and pairing initiated from another device; a prompt arriving
while the popup is closed auto-opens the popup on the prompt view. Closing the popup cancels a
pending pairing. Pairing has a 30 s timeout and the agent restarts if it exits.
- **Notifications:** after the initial baseline, connect/disconnect transitions send transient
`notify-send` notifications matching Blueman's format: summary is the device name, body is
`Connected NN%` when `Battery1.Percentage` is reported (otherwise `Connected`), or
`Disconnected`. Battery appearing shortly after connect replaces the same notification; set
`.widgets.bluetooth.notifications = false` to disable.

The daemon-lifetime service in `src/bluetooth.zig` owns snapshot polling (1 s), the persistent
agent, the scan child, action queue and notifications; the popup (`src/widgets/bluetooth.zig`)
is UI-only, so closing it never blocks on an in-flight action and the agent survives across
popup opens. State is read via `busctl --system --json=short call org.bluez /
org.freedesktop.DBus.ObjectManager GetManagedObjects`; actions use `bluetoothctl`; no
libbluetooth/libdbus/BlueZ headers or build dependency is added. Requires the running BlueZ
daemon, `busctl`, `bluetoothctl` and `notify-send` (libnotify). During migration,
`blueman-applet` may remain as a fallback; stop/disable it once the Bluetooth popup passes
standalone pairing/device tests.

### Hover feedback

Hover highlighting is limited to interactive widgets/items: calendar prev/next buttons and
title (click resets to today), volume rail + knob (click/drag), Wi-Fi network rows (click
connects), paired-list rows and controls in the Bluetooth widget, and the single
Mount/Unmount button on each removable-device header. Non-interactive
areas do not highlight: calendar day cells, disk/battery/removable partition rows, scan rows
in Bluetooth, and the Wi-Fi input/status line. The status bar blocks themselves cannot receive hover
events — swaybar/i3bar only forwards click events, not pointer motion.

Native surfaces also set their cursor explicitly with `wp_cursor_shape_manager_v1`: the
default arrow over popup backgrounds and non-interactive areas, a pointer hand over
interactive items and the centered bar item when it has a left-click action. This prevents the
compositor's previous cursor image (for example a text I-beam from an editor) from leaking
into popups when the pointer enters from another window. Normal swaybar blocks are rendered
by swaybar itself, which always sets the default arrow cursor and has no per-block cursor
field in the i3bar protocol; showing a hand cursor there would require patching swaybar or
rendering the status line natively.

### Native popup widgets

All `.widget` actions open hard-edged (square, no curves) Wayland layer-shell surfaces
directly from i3status-zig, using a minimal raw Wayland client (`wl_shm`, `wl_compositor`,
`wl_seat`, `zwlr_layer_shell_v1`) with no GTK/gsimplecal dependency. Shapes are sharp Cairo
rectangles; text is rendered at runtime with Pango/Cairo using the same font description and
font options as swaybar (`JetBrainsMono Nerd Font 10.5`, subpixel RGB antialiasing,
fractional glyph positions), so widget text matches the bar. All widgets support hover
feedback and close on Esc or click outside (Wi-Fi keeps Esc for returning from password mode
to the network list).

* **Calendar** (time left-click, or `i3status-zig --calendar` for a right-aligned keybind
  fallback): month grid, today highlight, square `<`/`>` month buttons, title click resets to
  today, week starts Monday or Sunday per config.
* **Volume** (sound left-click): vertical slim rail with a rectangular handler/knob;
  click/drag sets the default PipeWire sink volume via `wpctl set-volume`, updates the bar
  immediately, and unmutes when dragged. Sound right-click still runs `pavucontrol`.
* **Disk**, **battery**, **Wi-Fi**, **removable storage** and **Bluetooth**: see the dedicated
  sections above; each anchors under the clicked block and clamps to the focused output.

Popup placement is anchored under the clicked logical block (for split icon/value blocks such
as sound, the whole block is used rather than just the clicked half) and clamped to the
focused output; click events carry output-local coordinates and no output id, so multi-output
anchoring uses the focused output origin (single-output limitation for v1).

## License

MIT — see [LICENSE](LICENSE).
