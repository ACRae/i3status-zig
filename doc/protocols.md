# Protocol and environment notes

Verified facts for swaybar 1.12's i3bar status-line protocol, sway IPC, and the current bar
integration. Sources: sway 1.12 `swaybar/status_line.c`, `swaybar/i3bar.c`,
`swaybar/render.c`, `swaybar/swaybar-protocol.7.scd`, and live checks on this machine.

## i3bar JSON protocol (swaybar 1.12)

### Header

* First output line must be a complete JSON object followed by `\n`; swaybar reads the
  available bytes once, finds a newline, parses the object at the start of the buffer and
  requires `"version": 1`. Write the header and flush before writing the body.
* `"click_events": true` makes swaybar write `[\n` to the status command's stdin and enable
  click events. Default false.
* Optional `"stop_signal"` / `"cont_signal"` (defaults SIGSTOP / SIGCONT) for bar hiding.
* Optional `"float_event_coords": true` makes click coordinates JSON doubles instead of ints.
* If the header is not recognized (or not complete in the first read), swaybar falls back to
  **text protocol** (plain line of text) or shows `[invalid i3bar json]` / `[failed to parse
  i3bar json]`; EOF / read errors show error text and close the status line.

Minimal header:

```json
{"version":1,"click_events":true}
```

### Body (infinite array)

* After the header, swaybar ignores whitespace and expects `[` to start the body array.
* The body is an **infinite JSON array**; each element is a JSON array of block objects
  representing one complete status line. Statuses are separated by commas; **never write the
  closing `]`**. Newlines/whitespace between elements are fine.
* Typical framing: header line, then `[` + blocks for the first status, then for each update
  `,\n` + blocks. (i3bar's `json_tokener` parser requires a whole status array at a time,
  separated by `,`; trailing garbage/EOF triggers an error display.)
* Swaybar starts its blocks list empty; the first status array replaces it.

### Block fields (swaybar `i3bar.c`)

Only `full_text` is required. Supported fields (unknown fields are ignored):

| Field | Type | Notes |
|---|---|---|
| `full_text` | string | Text to display. If missing/empty the block is skipped. Rendered with Pango (font from bar config). |
| `short_text` | string | Used instead of `full_text` if the bar decides it needs shortening (when the whole status doesn't fit). |
| `color` | string `#RRGGBBAA`/`#RRGGBB` | Foreground. |
| `background` | string | Background; transparent allowed (`#00000000`); default transparent. |
| `border`, `border_top/bottom/left/right` | color + ints | Borders (default 1 each side if border set). |
| `min_width` | int px **or** string | Block width is at least this. If a string, swaybar measures the string width with the bar font and uses that. |
| `align` | `left` / `center` / `right` | Text alignment inside the block width; default `left`. |
| `name` | string | **Required for click events** — `i3bar_block_send_click` returns without sending if `block->name` is NULL. |
| `instance` | string | Optional instance id, echoed in click events. |
| `urgent` | bool | Urgent styling (uses urgent workspace colors). |
| `separator` | bool | Draw separator after block (default true); bar has `separator_symbol ""`, so only spacing matters. |
| `separator_block_width` | int px | Space reserved for separator (default 9). |
| `markup` | `"pango"` / `"none"` | Pango markup in text (default none). |

Width/alignment semantics (`render.c`):

* `width = max(text_width, min_width)`; if `min_width` is a string, its measured text width
  becomes `min_width`.
* The block's hotspot (click area) has `width` = that width, `height` = bar height; border and
  separator widths are added outside the content width.
* `align` offsets the text inside the content width: left → x_pos; center → x_pos +
  (width − text_width)/2; right → x_pos + width − text_width.
* Blocks are laid out **right to left** from the right edge of the output (minus edge padding),
  to the left of the tray, in array order reversed (last block in the array is rightmost).
* The status line is right-aligned as a group; there is no per-block x position or true centre
  placement. `status_edge_padding` (8 on this bar) is applied at the right edge; each block
  subtracts its width, borders, and separator block width.

### Click events (stdin)

If `click_events` is true, swaybar writes to the status command's stdin:

* First `[\n` when clicks are enabled (this is not an event; ignore it).
* On each click on a named block: a JSON object line, prefixed with `,` for every event after
  the first (because the events form another JSON array that is never closed):
  `,{"name":"clock",...}\n`.
* Fields sent by swaybar 1.12 (`i3bar.c`):
  * `name` (string), `instance` (string, only if block had one)
  * `button` (int, X11 button number; `0` for buttons without X11 mapping)
  * `event` (int, raw Wayland button code — extra field vs i3bar)
  * `x`, `y` (number; output-local bar coordinates — 0,0 is the top-left of the bar surface
    on the output)
  * `relative_x`, `relative_y` (number; pointer position relative to the block's hotspot; y is
    0 for blocks since hotspots span the bar height)
  * `width`, `height` (number; block hotspot size)
  * `scale` (int; output scale)
  * No `modifiers` field on swaybar (difference from i3bar protocol).
  * With `float_event_coords: true` coordinates are doubles; otherwise integers.
* Click is sent on press (released events are consumed internally, not sent).
* Coordinates help:
  * block centre in output-local coordinates = `x - relative_x + width / 2`.
  * y of bar bottom = `y`-independent; bar height from sway config/output rect.
* A block without `name` never receives click events.

## sway IPC facts

* Socket path: `$SWAYSOCK` (e.g. `/run/user/1000/sway-ipc.1000.1540.sock`).
* Wire format: 6-byte magic `i3-ipc`, u32 little-endian payload length, u32 little-endian
  message type, then JSON payload. Types include `RUN_COMMAND` (0), `GET_OUTPUTS` (3),
  `GET_TREE` (4), `GET_BAR_CONFIG` (6), `GET_CONFIG` (9), `GET_INPUTS` (100), `SUBSCRIBE` (2);
  replies have `(1 << 31)` bit set and carry a matching type. Subscriptions produce a reply then event messages of the subscribed
  type (e.g. `input`, bit set).
* `GET_INPUTS` returns input devices; keyboard entries include:
  `xkb_layout_names` (display names, e.g. `["Portuguese","English (US)"]`),
  `xkb_active_layout_index` (0-based index), `xkb_active_layout_name` (display name).
  Layout codes like `pt`/`us` are not in the IPC reply; they come from sway's config
  `input type:keyboard { xkb_layout "pt,us" }` directive. `GET_CONFIG` (type 9) returns JSON
  `{ "config": "..." }` with the main config text (includes are not expanded). i3status-zig
  parses `xkb_layout` directives in both block and single-line forms (ignoring comments),
  splits on `,`, picks the active index, and uppercases the code.
* `RUN_COMMAND` with `"input type:keyboard xkb_switch_layout next"` switches layout (same as
  the keybind). Verified on sway 1.12: the `RUN_COMMAND` payload is the raw command string
  (not JSON-quoted; e.g. bytes `reload` or `[app_id="gsimplecal"] move absolute position X Y`),
  and the reply is JSON like `[ { "success": true } ]`. A JSON-quoted payload is rejected as
  an unknown command.
* `SUBSCRIBE` with `["input"]` notifies on input changes (layout switches); keep the
  subscription socket open and re-read `GET_INPUTS` or track events.
* `GET_OUTPUTS` returns outputs with `name`, `focused`, `rect {x,y,width,height}`, `scale`.
* `GET_TREE` returns the container/window tree; used to find a floating window's `app_id`
  (`gsimplecal`) and its `rect {width,height}`.
* `RUN_COMMAND` with `[app_id="gsimplecal"] move absolute position X Y` moves a floating
  window (works in sway 1.12; used by `~/.local/bin/calendar`).

## Native popup widgets (M6)

i3status-zig no longer uses `gsimplecal`. Both popups are native Wayland layer-shell
surfaces created directly by the status generator over `$WAYLAND_DISPLAY`:

* Raw Wayland subset: wl_display (sync/get_registry), wl_registry.bind, wl_compositor,
  wl_shm (memfd + SCM_RIGHTS fd via sendmsg), wl_seat pointer/keyboard,
  zwlr_layer_shell_v1 (`overlay` layer, anchor top|left, margins = output-local x/y,
  keyboard interactivity exclusive). Surface buffers are XRGB8888 wl_shm buffers.
* Placement: click-geometry math anchored under the clicked logical block (for split
  icon/value blocks the full logical block is used, not just the clicked slot), clamped to the
  focused output with `widget_margin`; `y = output.y + bar_height + gap`. Margins sent to
  layer-shell are output-local (absolute position minus focused output origin).
* Rendering: hard-edged Cairo rectangles only (no rounded corners/curves); text is rendered
  at runtime with Pango/Cairo using the running sway bar's font (read via sway IPC
  `GET_BAR_CONFIG`, overridable with config `font`, fallback `JetBrainsMono Nerd Font 10.5`),
  RGB subpixel antialiasing, fractional glyph positions and single-paragraph layout (same
  options as swaybar).
* Volume controller: vertical slim 4px rail with a rectangular knob; click/drag maps y to
  0..100% and runs `wpctl set-volume @DEFAULT_AUDIO_SINK@ N%`, unmuting if needed; bar
  sound block refreshes immediately. Sound left-click opens it; sound right-click runs
  `pavucontrol`.
* Calendar: Monday-start month grid, today highlight, `<`/`>` square buttons, title click
  resets to today; Esc, click-outside (keyboard leave), layer closed, or toggling the time
  block closes it. `i3status-zig --calendar` opens it standalone right-aligned for keybinds.
* Centered item (`.centered = true`, validated at most once): not emitted in the i3bar status
  array; hosted by a persistent layer-shell surface anchored top only (no left/right anchor
  → centred horizontally), bottom layer like swaybar (hidden in fullscreen), height = bar height, exclusive zone -1, keyboard
  interactivity none. It draws the same block slots (text/colors/background/align/min_width)
  and synthesizes normal click events whose `x - relative_x + width/2` equals the output centre,
  so popups anchor under it. Multi-output still uses the focused/compositor-chosen output.
* Verified on sway 1.12: `RUN_COMMAND` payload is the raw command string (not JSON-quoted)
  and replies are JSON like `[ { "success": true } ]`; JSON-quoted payloads are rejected.

## Current bar and block configuration (for parity)

* i3status-rs 0.40.1, `[theme] theme = "ctp-mocha"`, `[icons] icons = "awesome4"`.
* Blocks in order: cpu, memory, net (`device="wlp7s0"`, format `" $icon {$ssid|} "`), sound,
  custom `sway-kb-label` (`format = " $text "`, persistent), time (5 s, format
  `" $timestamp.datetime(f:'%a %d/%m %R') "`).
* Clicks: cpu left → `foot -e btop`; net left → `wifi-menu`; sound left → `pavucontrol`;
  keyboard left → `swaymsg input type:keyboard xkb_switch_layout next`; time left → `calendar`.
* Theme overrides: separator `""`, `idle_bg #00000000`, `info_bg #89b4fa`, `good_bg #a6e3a1`,
  `warning_bg #f9e2af`, `critical_bg #f38ba8`, foregrounds `#1e1e2e` for state blocks.
* Bar: top, height 25, `status_padding 0`, `status_edge_padding 8`, `separator_symbol ""`,
  `tray_output *`, `tray_padding 6`, font `pango:JetBrainsMono Nerd Font 10.5`, Catppuccin
  colors; tray sits to the right of the status line.

## i3status-zig actions (M4)

* External click commands are spawned via `/bin/sh -c` detached and reaped on a helper
  thread; they receive the parent environment plus `I3S_BLOCK_NAME`, `I3S_INSTANCE`,
  `I3S_BUTTON`, `I3S_EVENT`, `I3S_X`, `I3S_Y`, `I3S_RELATIVE_X`, `I3S_RELATIVE_Y`,
  `I3S_WIDTH`, `I3S_HEIGHT`, `I3S_SCALE`, `I3S_CENTER_X` (rounded integer pixels;
  `I3S_CENTER_X = x - relative_x + width/2`).
* Built-in `.layout_next` runs `RUN_COMMAND input type:keyboard xkb_switch_layout next` over
  sway IPC.
* Built-in `.calendar` and `.volume` open native layer-shell popups in-process; see
  "Native popup widgets" above. Without click geometry (`i3status-zig --calendar` keybind
  path) placement falls back to right alignment:
  `output.x + output.width - window_w - edge_padding`.

## Zig 0.17 notes

See `doc/zig-0.17.md` for verified std APIs (sockets for sway IPC, JSON parse/stringify, poll,
clocks, ArrayList, build system, traps). Every std API in new code is checked in the installed
std source or by a probe first.
