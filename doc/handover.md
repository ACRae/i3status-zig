# Handover notes

What the previous i3status-rust setup on this machine did, why it fell short, and what the
next project (`i3status-zig`) should fix natively.

## The five gaps from the i3status-rust attempts

| # | Request | What happened with i3status-rust 0.40.1 / swaybar 1.12 | Verdict for i3status-zig |
|---|---|---|---|
| 1 | Fixed-width blocks so items don't shift when values change (muted icon, CPU 100%) | i3status-rust has no per-block `min_width`/`align`; its formatter width specifiers are unreliable (`.str(w:4)` fails, `.eng(w:)` adds decimals). A Python wrapper (`i3status-fixed`) rewrote the i3bar JSON to inject `min_width`/`align` for CPU (80 px) and sound (90 px); it stopped the shifting but the muted 2-glyph icon looked cramped inside a fixed slot, and it was reverted on user request. | **Solvable natively.** swaybar supports `min_width` (int px or string) and `align` (`left`/`center`/`right`) per block. Width = `max(text_width, min_width)`, and the click hotspot covers the full width. Design per-block widths + alignment carefully (see open question 3). |
| 2 | Click geometry/position for popups (calendar anchored to the date/time block) | swaybar sends `x`, `y`, `relative_x`, `relative_y`, `width`, `height`, `button`, `event`, `scale` in click events, but i3status-rust 0.40.1 discards everything except block id + button. Worked around with `~/.local/bin/i3status-rs-proxy` (a Python proxy between swaybar and i3status-rust that records the clicked block's centre to `$XDG_RUNTIME_DIR/calendar-geom`). | **Solvable natively.** Parse the raw click event JSON on stdin, keep geometry, pass it to actions (env vars) and use it for anchored popups. Proxy is deleted. |
| 3 | Native calendar / date popup | i3status-rust has no calendar block and no popup mechanism (and the i3bar protocol has none). Worked around with external `gsimplecal` + `~/.local/bin/calendar` + `close_on_unfocus = 1`. | **Native click geometry + anchored external popup** (calendar stays gsimplecal, positioned via sway IPC using the click geometry; no proxy). A fully in-process Wayland calendar window is a separate GUI project — out of scope for a status generator. |
| 4 | Date/time block centred in the bar | swaybar right-aligns the entire status group; i3status-rust cannot place a block at the exact screen centre. Only approximate/spacer hacks; request withdrawn. | **Not solvable from a status command.** swaybar limitation; dropped. |
| 5 | Automatic short keyboard-layout code without a manual mapping table | i3status-rust's `keyboard_layout` block only supports an exact-match mappings table keyed by layout name; sway reports display names (`"Portuguese"`, `"English (US)"`, inconsistent in older versions), so the mapping was fragile. Worked around with `~/.local/bin/sway-kb-label` (reads `xkb_layout "pt,us"` from sway config + active index from sway IPC, subscribes to sway input events). | **Solvable natively.** i3status-zig talks to sway IPC directly: read the configured layout codes and active index, subscribe to `input` events. No external persistent script. |

Already fixed without an i3status-rust gap (keep in mind for feature parity, not new features):

* Theme/bar: Catppuccin Mocha, no chevrons/separators, transparent idle background, state
  backgrounds on info/good/warning/critical, bar height 25, tray padding 6, font
  `JetBrainsMono Nerd Font 10.5`.
* Click actions: CPU → `foot -e btop`; sound → `pavucontrol`; net → `wifi-menu`; keyboard
  layout → `swaymsg input type:keyboard xkb_switch_layout next`; time → `calendar`.
* `wifi-menu` slowness was fixed in the script (async `nmcli device wifi rescan`, polling,
  "Scanning for networks…" label), not an i3status-rust limitation.

## Current bar setup (snapshot 2026-12-19)

`~/.config/sway/config` bar block:

```
bar {
    position top
    height 25
    status_padding 0
    status_edge_padding 8
    separator_symbol ""
    tray_output *
    tray_padding 6
    icon_theme "breeze"
    font pango:JetBrainsMono Nerd Font 10.5
    status_command i3status-rs-proxy ~/.config/i3status-rust/config.toml
    colors {
        background #1e1e2e
        statusline #cdd6f4
        separator  #313244
        focused_workspace  #89b4fa #89b4fa #1e1e2e
        active_workspace   #313244 #313244 #cdd6f4
        inactive_workspace #1e1e2e #1e1e2e #6c7086
        urgent_workspace   #f38ba8 #f38ba8 #1e1e2e
        binding_mode       #cba6f7 #cba6f7 #1e1e2e
    }
}
```

`~/.config/i3status-rust/config.toml` (i3status-rs 0.40.1, theme `ctp-mocha`, icons
`awesome4`):

* `cpu` (info/warning/critical at 20/60/90; click → `foot -e btop`)
* `memory`
* `net` (`device = "wlp7s0"`, format `" $icon {$ssid|} "`, click → `wifi-menu`)
* `sound` (click → `pavucontrol`)
* custom persistent block `sway-kb-label`, format `" $text "`, click →
  `swaymsg input type:keyboard xkb_switch_layout next`
* `time` (interval 5, format `" $timestamp.datetime(f:'%a %d/%m %R') "`, click → `calendar`)
* Theme overrides: `separator = ""`, transparent idle background, Catppuccin state
  backgrounds (`info_bg #89b4fa`, `good_bg #a6e3a1`, `warning_bg #f9e2af`, `critical_bg
  #f38ba8`, foreground `#1e1e2e` on states).

### Helper scripts in `~/.local/bin` (and what replaces them)

| Script | What it does | In i3status-zig |
|---|---|---|
| `i3status-rs-proxy` (Python) | Wraps i3status-rs as `status_command`; forwards stdin click events and records left-click block centre (`x - relative_x + width/2`) to `$XDG_RUNTIME_DIR/calendar-geom`; stdout passes through to i3status-rs unchanged. | **Deleted** — click geometry is native; actions get env vars or built-in calendar handling. |
| `calendar` (bash) | Toggles `gsimplecal` (`pgrep -x gsimplecal`), waits for its window in `swaymsg -t get_tree`, reads `swaymsg -t get_outputs` focused output rect, centres on fresh (<2 s) `calendar-geom` (fallback right-aligned), clamps 4 px margins, `y = output.y + 25 + 4`, then `swaymsg [app_id="gsimplecal"] move absolute position x y`. | Keep `gsimplecal`; the status generator supplies exact click geometry and runs the toggle/position logic (or passes geometry env vars to this script). No proxy, no geom file. |
| `sway-kb-label` (sh) | Reads `xkb_layout "pt,us"` from sway config (first line), gets active index via `swaymsg -t get_inputs | jq` (`xkb_active_layout_index` of first keyboard with `xkb_active_layout_name`), prints uppercase code, re-emits on `swaymsg -m -t subscribe '["input"]'`. | **Built-in block** using direct sway IPC (`SWAYSOCK`): no subprocess/jq, no persistent custom block. |
| `wifi-menu` (sh) | fuzzel + nmcli menu for wifi; handles async rescan, `--rescan`, `--list`. | Reused unchanged as the `net` block's click command. |
| `power-menu`, `swaylock-blur`, `vivaldi` | Unrelated to the bar (sway keybinds / lock screen). | Unchanged. |

`~/.config/gsimplecal/config`: `close_on_unfocus = 1`, `mainwindow_position = mouse`.
`~/.config/sway/config`: `for_window [app_id="gsimplecal"] floating enable, border none`.

## Does the plan make sense?

Yes, with two corrections:

1. **#1 is genuinely native and is the only active unmet need.** swaybar's i3bar subset already
   has `min_width` and `align` (i3status-rust simply never exposed them). A Zig status
   generator writes the JSON directly, so it can set both per block.
2. **#2/#3/#5 are native too, with #3 keeping gsimplecal.** Click geometry is sent by swaybar
   (`i3bar_block_send_click`), keyboard layout comes from sway IPC + `xkb_layout`, and the
   calendar is an external Wayland window that the status generator anchors via sway IPC.
   **#4 cannot be fixed by any status command** because swaybar renders the status group
   right-aligned from the output's right edge and the i3bar protocol has no block positioning;
   it stays dropped unless swaybar itself is patched.

## Open questions to settle before/while coding M1

1. **Config format**: ZON (`std.zon.parse` in 0.17, comments, no deps), JSON (`std.json`), or a
   tiny custom format? The current config is TOML (i3status-rust); the new project needs its
   own config style. ZON is the natural Zig-native choice; JSON is more familiar. Decide and
   document in `doc/plan.md` D4.
2. **Block scope for v1**: cpu, memory, net, sound (volume/muted), keyboard layout, time;
   custom blocks? battery? Keep only what the current bar shows. What are the defaults and
   exact formats/icons (Nerd Font `awesome4` glyphs as in the current config)?
3. **Fixed-width design**: per-block `min_width` in pixels + `align`. The pixel widths depend on
   the bar font (`JetBrainsMono Nerd Font 10.5`); `min_width` values must be calibrated and
   configurable (the old wrapper used CPU 80 px, sound 90 px). How to handle icon glyph width
   changes (muted icon is 2 glyphs) — consistent icon choice, padding text, or separate icon
   and value sub-widths inside one block? Note swaybar can only align the block's single
   `full_text`; fixed sub-columns need markup/padding tricks or separate adjacent blocks with
   their own `min_width`/`align` and `separator = false`, `separator_block_width = 0`.
4. **Click actions model**: built-in actions (calendar toggle/anchor, keyboard layout switch,
   maybe command shortcuts) vs generic command with geometry exported as env vars
   (`I3S_BLOCK_NAME`, `I3S_BUTTON`, `I3S_X`, `I3S_Y`, `I3S_RELATIVE_X`, `I3S_RELATIVE_Y`,
   `I3S_WIDTH`, `I3S_HEIGHT`, `I3S_CENTER_X`). Likely both: generic command for existing
   scripts (btop, pavucontrol, wifi-menu) and a built-in calendar action.
5. **Sway IPC**: implement the raw sway IPC protocol over `$SWAYSOCK` (magic `i3-ipc`, 32-bit
   lengths/type, JSON payload) for `GET_INPUTS`, `SUBSCRIBE ["input"]`, `GET_OUTPUTS`,
   `GET_TREE`, `RUN_COMMAND`; avoids spawning `swaymsg`/`jq` per refresh. Decide how to handle
   multiple keyboards / no sway socket / test hermeticity.
6. **Sound/network data sources without C deps**: `pactl`/`wpctl` subprocess vs reading
   PipeWire/Pulse API (C, not allowed) — probably `pactl get-sink-volume`/`get-sink-mute` or
   `wpctl get-volume @DEFAULT_AUDIO_SINK@`; net SSID via `nmcli` or `/proc/net/wireless` + `iw`;
   CPU/memory from `/proc/stat` and `/proc/meminfo`. Discuss and choose per block.
7. **Calendar multi-output anchoring**: click event `x` is output-local; the popup needs the
   clicked output's origin. Single monitor now (`focused` output works); with multiple outputs
   the click event has no output id — decide a strategy (focused output, seat/cursor via sway
   IPC, or document single-output limitation).
8. **Refresh model**: per-block intervals with a single timer poll loop (poll stdin + next
   deadline) vs fixed tick. Time every 5 s in current config; cpu/memory/sound/net intervals to
   choose.
9. **Nix packaging**: flake package/devShell scaffolded; add home-manager/NixOS module only if
   useful (user runs sway `status_command` from `~/.config/sway/config`, which inherits the
   session PATH and does not need the portal/systemd workarounds zingthingtray needed).

## What was already learned from the zingthingtray project (reuse here)

* Zig 0.17.1 discipline: verify every std API in the installed std source or with a probe;
  never code from memory for I/O, allocators, containers, formatting, threads, `build.zig`.
  `doc/zig-0.17.md` and `tools/zig_probe.zig` are copied from that project and verified.
* Dev loop: `zig build` (Debug, self-hosted backend, ~0.3 s). Avoid `nix build` during normal
  work; it is a release checkpoint only (LLVM ReleaseSafe is slow). Flakes only see git-tracked
  files (`git add` new files before `nix build`).
* `zig build test` can replay cached results; use `--summary all` or a fresh `--cache-dir`.
* NixOS lessons: systemd user services get a minimal PATH; GUI helpers should use the XDG
  desktop portal (`OpenURI`) or be given explicit deps via `path`; `xdg-open` depends on PATH
  for the browser Exec command. (Not needed for a sway `status_command`, which inherits sway's
  session PATH, but relevant if a click helper is ever moved to systemd.)
* Repo conventions: keep `doc/` as the source of truth, update docs in the same change, present
  tense, version kept in sync across `build.zig.zon`, `flake.nix` and `src/main.zig`, MIT
  license, small themed commits with `zig fmt --check`.
* GitHub pushes from this machine may hit a stale `gh` credential helper in `~/.gitconfig`; use
  a per-command override rather than editing global config if `git push` fails.
