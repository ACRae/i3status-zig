# Bluetooth widget — implementation plan / handover

**Status: planned, not implemented** (working tree at `v0.1.7`, commit `1c4d377`).

An initial prototype was developed and then reverted at the user's request; no
`src/widgets/bluetooth.zig` or Bluetooth code remains in the tree. Treat this document as the
source of truth for the design. The user approved the UI/UX, glyph mapping, runtime approach
(`busctl` + `bluetoothctl`; no BlueZ/D-Bus build dependency), and scope below.

## User-approved scope and decisions

- **Block:** opt-in `.kind = .bluetooth`; visible whenever a Bluetooth adapter exists (hidden
  with no adapter). Dynamic Nerd Font glyphs:
  - powered off: `\u{f00b2}` (󰂲)
  - powered on, 0 connected: `\u{f00af}` (󰂯)
  - connected: `\u{f00b1}` (󰂱) + connected device count, e.g. `󰂱 1`
  - count is omitted when powered off or 0 connected.
  - Left click opens the native popup (`action = .{ .widget = .bluetooth }`).
- **Popup views:** paired list, device details, scan, pairing prompt/confirmation/input,
  forget confirmation; adapter-off and empty states.
- **Paired list:** connected devices first, then alphabetical by name; row shows device type
  glyph, name, battery percentage (if BlueZ `Battery1` reports it), state
  (`Connected`/`Disconnected`), and `[Connect]`/`[Disconnect]` button. Clicking the row opens
  details. Wheel scrolls long lists.
- **Device details:** glyph, name, BlueZ `Icon` hint + MAC address, status, paired/bonded/
  trusted/battery; buttons `[Connect|Disconnect]`, `[Trust|Untrust]`, `[Forget / Remove]`.
- **Forget vs Remove:** BlueZ only has `RemoveDevice`; use one `Forget / Remove` action with a
  confirmation view. Trust/Untrust is a separate toggle.
- **Scan view:** only unpaired discovered devices, sorted by RSSI desc then name; row shows
  glyph, name, `-NN dBm`/`—`, and `[Pair]`; header has `‹ Back` and `[Stop]`/`[Scan]`.
  Scanning auto-stops after 20 s (`scan_duration_ms = 20000`); Stop ends it early.
- **Pairing:** native via `bluetoothctl`'s `KeyboardDisplay` agent. Prompt views show:
  - numeric confirmation (`Confirm passkey NNNNNN (yes/no)`) with Confirm/Cancel,
  - PIN/passkey text input (masked, digits via xkbcommon keyboard input, Enter submits,
    Esc cancels),
  - display-code mode (`Enter this PIN/passkey on the device: NNNNNN`) with Cancel,
  - `Accept pairing` / `Authorize service ...` confirmation text.
- **Glyph policy:** use fixed local Nerd Font codepoints, mapped from BlueZ's `Icon` string
  hint; no icon files/theme lookup, no BlueZ icon asset dependency. Bar block `.icon` stays
  configurable; device icons use the table below.
- **Runtime/backend:** BlueZ daemon required (it is the Bluetooth stack). State read via
  `busctl --system --json=short ... GetManagedObjects`; actions via `bluetoothctl` CLI
  (power/connect/disconnect/trust/untrust/remove, persistent scan child, pairing agent).
  **No `libbluetooth`/`libdbus`/BlueZ headers or build dependency.**
- Keep `blueman-applet` running as a fallback pairing UI; our `bluetoothctl` agent is
  temporary for the pairing session.

## Verified device glyph codepoints

Verified present in installed `JetBrainsMono Nerd Font 3.5.0`:

| BlueZ `Device1.Icon` hint | Codepoint | Glyph |
|---|---|---|
| `input-keyboard` | `\u{f11c}` |  |
| `input-gaming` | `\u{f11b}` |  |
| `audio-headphones`, `audio-headset`, `audio-card` | `\u{f025}` |  |
| `input-mouse` | `\u{f245}` |  |
| `phone` | `\u{f10b}` |  |
| `computer`, `video-display` | `\u{f108}` |  |
| unknown/missing | `\u{f294}` |  |

Bar state glyphs verified: `\u{f00b2}` off, `\u{f00af}` on, `\u{f00b1}` connected.

## Environment facts (this NixOS + sway machine)

- BlueZ `5.87`, `bluetooth` service active; adapter `hci1` (`nixos`, address
  `3C:E9:F7:DE:16:CD`), powered on.
- Paired devices: Keychron B6 Pro (connected, `input-keyboard`, Battery1 98%),
  GuliKit Controller XW (`input-gaming`), WF-1000XM5 (`audio-headset`),
  ATH-M50xBT2 (`audio-headphones`).
- `busctl --system --json=short call org.bluez / org.freedesktop.DBus.ObjectManager
  GetManagedObjects` works as user (~24 KB) and returns wrapper:
  `{"type":"a{oa{sa{sv}}}","data":[{objpath: {iface: {prop: {"type":..., "data":...}}}}]}`.
  Adapter object `/org/bluez/hci1` has `org.bluez.Adapter1`
  (`Powered`, `Discovering`, `Name`/`Alias`, `Address`); device objects
  `/org/bluez/hci1/dev_<MAC>` have `org.bluez.Device1` (`Address`, `Alias`/`Name`, `Icon`,
  `Paired`, `Bonded`, `Trusted`, `Connected`, `RSSI`) and optionally
  `org.bluez.Battery1` (`Percentage`, type `y`).
- `bluetoothctl --help` supports `--agent <capability>`, `--timeout`, `scan`, `pair`,
  `cancel-pairing`, `trust`, `untrust`, `remove`, `connect`, `disconnect`, `power`.
- **Scan pitfall:** `busctl ... Adapter1.StartDiscovery` returns success, but BlueZ stops
  discovery as soon as the short-lived `busctl` D-Bus connection exits (`Discovering: false`).
  Must hold a long-lived client: spawn `bluetoothctl --timeout 30 scan on` as a child and keep
  it alive until Stop/deadline/cancel; killing the child ends discovery. Refresh state via
  `busctl` JSON while scanning.
- **Interactive pairing pitfall:** `bluetoothctl` emits ANSI colour/control sequences and shell
  prompts even on piped stdout; strip `ESC[...m`, `\r`, BEL and control bytes before parsing.
  Spawn `bluetoothctl --agent KeyboardDisplay` with stdin/stdout/stderr pipes; write
  `scan off\npair <MAC>\n`. Prompt strings from BlueZ agent (`client/agent.c`):
  `Confirm passkey %06u (yes/no):`, `Enter PIN code:`,
  `Enter passkey (number in 0-999999):`, `Accept pairing (yes/no):`,
  `Authorize service ... (yes/no):`, `PIN code: ...` / `Passkey: ...`.
  Completion tokens: `Pairing successful`, `Failed to pair`, `org.bluez.Error`.
- Zig 0.17 notes: `std.posix.write` does not exist; use `std.os.linux.write` or `Io` writer.
  `std.process.Child.kill(io)`/`wait(io)` cleanup pipes; close stdin + set
  `child.stdin = null` to send EOF. Build/test on this machine with
  `nix develop --command zig build ...` (plain `zig build` may fail when dev `.pc` outputs are
  not in the store/path).

## UI mockups (approved in discussion)

### Bar states

```text
No adapter: hidden
Off:        󰂲
On, 0:      󰂯
Connected:  󰂱 1        (count = connected devices)
```

### Paired view

```text
┌────────────────────────────────────────────────────────────────────┐
│ Bluetooth · hci1                             [ Scan ]   [ Off ]   │
├────────────────────────────────────────────────────────────────────┤
│   Keychron B6 Pro          97%  Connected    [ Disconnect ]      │
│   ATH-M50xBT2              —    Disconnected [ Connect ]         │
│   GuliKit Controller XW    —    Disconnected [ Connect ]         │
│   WF-1000XM5               —    Disconnected [ Connect ]         │
└────────────────────────────────────────────────────────────────────┘
```

### Details view

```text
‹ Back   Keychron B6 Pro
  Keychron B6 Pro
input-keyboard · D3:A5:4E:38:24:AA
Status: Connected
Paired: yes   Bonded: yes   Trusted: yes   Battery: 97%
[ Disconnect ]  [ Untrust ]  [ Forget / Remove ]
```

### Scan view

```text
‹ Back   Scanning…                                  [ Stop ]
[ear]  WF-1000XM5             -48 dBm    [ Pair ]
[ear]  New Keyboard           -61 dBm    [ Pair ]
```

### Pairing confirm / input / display

```text
Pairing WF-1000XM5
Confirm passkey: 123456
[ Confirm ]              [ Cancel ]

Pairing New Keyboard
Enter PIN:  ******
[ Pair ]                 [ Cancel ]

Pairing WF-1000XM5
Enter this PIN on the device: 123456
[ Cancel ]
```

### Adapter off / empty / forget confirmation

```text
Bluetooth · Off                              [ Power On ]
Bluetooth is powered off.
```

```text
Bluetooth · hci1               [ Scan ]   [ Off ]
No paired devices. Use [ Scan ] to find nearby devices.
```

```text
‹ Back   Forget device?
Remove pairing for "Keychron B6 Pro"?
[ Forget ]              [ Cancel ]
```

## Proposed implementation architecture

### `src/config.zig`

- Add `Kind.bluetooth` and `WidgetKind.bluetooth`.
- `BluetoothConfig`:
  `width=560`, `row_height=28`, `line_height=18`, `margin=10`, `max_rows=8`,
  `status_height=22`, `button_width=88`, `refresh_interval_ms=1000`,
  `scan_duration_ms=20000`.
- `WidgetsConfig.bluetooth: BluetoothConfig = .{}`.
- Defaults: `effectiveInterval(.bluetooth) = 5000`, `defaultIcon(.bluetooth) = "\u{f00af}"`,
  icon width 28, value width 36. Bluetooth block remains opt-in (not in `default_blocks`).
- Document optional block:

```zig
.{
    .kind = .bluetooth,
    .interval_ms = 5000,
    .split = false,
    .min_width = 0,
    .clicks = .{ .{ .button = 1, .action = .{ .widget = .bluetooth } } },
},
```

### `src/blocks.zig`

- `BluetoothDevice`: fixed buffers for address (18), name (96), icon hint (32); `battery: ?u8`,
  `rssi: ?i32`, `paired/bonded/trusted/connected` bools; accessors `address()`, `name()`,
  `icon()`.
- `BluetoothSnapshot`: `has_adapter`, `powered`, `discovering`, adapter path/name/address,
  `devices: [24]BluetoothDevice`, `count`, `connected_count`.
- `parseBluetoothSnapshot(gpa, json_text)`: parse wrapper `data[0]` object; choose first
  `/org/bluez/hciN` with `org.bluez.Adapter1`; parse Device1 objects whose path starts with
  adapter path and contains `/dev_`; parse Battery1 Percentage (`y` variant); fallback name =
  Alias → Name → Address.
- `scanBluetooth(io, gpa)`: `std.process.run` `busctl --system --json=short call org.bluez /
  org.freedesktop.DBus.ObjectManager GetManagedObjects`, stdout limit 512 KB, timeout 1500 ms.
- Bar block `refreshBluetooth`: `scanBluetooth`; hidden if `!has_adapter`; else set dynamic
  glyph and value = connected count only when >0; state `.idle`.
- `appendBlocks`: handle empty value when `split`/icon-only (currently single block text needs
  `icon + value` / `icon` / `value` cases).

### `src/widgets/bluetooth.zig`

- `View = { paired, detail, scan, pair_wait, pair_confirm, pair_input, pair_display,
  ask_forget }`.
- Async `Job` on worker thread with fixed state/status buffers; kinds:
  `refresh`, `power`, `connect`, `disconnect`, `trust`, `untrust`, `remove`, `scan_start`,
  `pair`. Pair job additionally has prompt/response atomics:
  - `prompt_state` (`none/confirm/pin/passkey/display/authorize`), `prompt_code`,
    `prompt_text_buf/len`, `response_state` (`none/yes/no/text`), `response_buf/len`,
    `cancel`.
  - Pair thread: spawn `bluetoothctl --agent KeyboardDisplay` with `.pipe` stdin/stdout/stderr;
    write `scan off\npair MAC\n`; poll fds + cancel/deadline; sanitize output; detect prompts;
    expose via prompt atomics; wait for response atomically; write `yes\n`/`no\n`/`text\n`;
    detect success/failure; cancel writes `cancel-pairing\n` and kills child; 30 s timeout.
  - Scan job: spawn `bluetoothctl --timeout 30 scan on` (ignore output), loop sleeping 25 ms
    until `cancel` set, then kill child; widget 20 s deadline / Stop / Back / popup close sets
    cancel. State refresh continues every 1 s while popup open.
  - Actions: `bluetoothctl` commands with timeouts: power 5 s, connect 15 s, disconnect 8 s,
    trust/untrust/remove 5 s. Capture first stderr/stdout line into status on failure.
  - `requestJob` queues one pending action while a refresh/scan job is running; ignore action
    clicks while a connect/disconnect/trust/remove job is active.
- UI details:
  - Fixed size `width x (margin*2 + title_height(24) + divider(1) + max_rows*row_height +
    status_height)` — same shell as removable widget.
  - Header: paired view title `Bluetooth · <adapter>` / `Bluetooth · Off` + `[Scan]` and
    `[Off|Power On]`; scan `[‹ Back]` + title + `[Stop|Scan]`; detail/forget `[‹ Back]` +
    title; pair views title `Pairing <name>`.
  - Paired/scan list rows scrolled by wheel (`pointerAxis`); paired sorted connected first then
    case-insensitive name; scan unpaired sorted RSSI desc then name.
  - Render buttons with `surface0` fill / `surface2` frame; hover `surface1` + accent frame +
    accent text; disabled dim; pointer shape hand only when `hover != none`.
  - Detail lines: glyph+name, `icon-hint · MAC`, `Status: Connected/Disconnected`, flags line
    with paired/bonded/trusted/battery, buttons at `rowsTop + 4*line_height + 20` (avoid
    overlapping flags; earlier prototype overlapped at `4*line_height+8`).
  - Pair views use prompt data from job; input masks with `*`, caret accent; digits only, max
    32 chars.
  - `key(raw_key, text) -> KeyOutcome{changed, close}`: pair input handles Esc/Enter/Backspace/
    digits via `Display.keyText`; Esc on paired returns close; Esc on other views goes back/
    cancels pair.
  - `deinit`: cancel `pair`/`scan_start` jobs before join; otherwise closing popup waits up to
    pairing timeout or leaves discovery active.
- Tests (hermetic):
  - JSON fixture parsing adapter/devices/battery/RSSI (done in prototype, 1 test).
  - Glyph mapping (`input-keyboard`, `input-gaming`, `audio-headset`, unknown).
  - Header/row/detail/button hit testing with synthetic snapshot or geometry checks.
  - Pairing prompt detection (`Enter PIN code:`, `Confirm passkey 123456 (yes/no):`,
    `Authorize service ...`, `Enter passkey...`) using a stack `Job`; no real Bluetooth.
  - Config parsing/bluetooth widget defaults.

### Wiring to existing files

- `src/popup/manager.zig`: import `../widgets/bluetooth.zig`; `Kind.bluetooth`; `widgetSize`,
  `measureWidget`, `Widget` union, `openPopup` init, `closePopup` deinit, `draw` render,
  `currentCursorShape`, pointer press/motion/leave/axis, keyboard routing to `bt.key` (like
  Wi-Fi), `maxPollTimeoutMs` include `.bluetooth` (100 ms), `tick` MUST include `.bluetooth`
  case (`if (bt.tick(now_ms)) self.draw();`), `takeBluetoothDirty`.
- `src/actions.zig`: `.bluetooth => .bluetooth` in popup kind mapping.
- `src/main.zig`: import `widgets/bluetooth.zig` in test block; on
  `popups.takeBluetoothDirty()` mark `.bluetooth` block due immediately.
- `src/widgets/bluetooth.zig`: new widget module.
- Docs to update when implemented: README Bluetooth widget section + sample config, AGENTS
  layout/status, `doc/plan.md` D24, `doc/milestones.md` M12, CHANGELOG entry.

## Known pitfalls / lessons from the reverted prototype

1. Manager `tick` switch originally lacked `.bluetooth` after wiring; popup stayed on "No
   Bluetooth adapter found" because the refresh job was never joined. Add `.bluetooth` tick.
2. `std.posix.write` is unavailable in Zig 0.17; use `std.os.linux.write` (check signed result)
   or an `Io` writer.
3. Scan via short-lived `busctl StartDiscovery` does NOT persist; use persistent
   `bluetoothctl --timeout 30 scan on` child and kill on cancel/Stop/deadline.
4. Detail button row overlapped the flags line at `rowsTop + line_height*4 + 8`; use
   `rowsTop + line_height*4 + 20` (or compute from actual line metrics).
5. Deinit while pairing/scanning must set `job.cancel` before joining the worker; otherwise
   closing the popup stalls.
6. `bluetoothctl` interactive output includes ANSI sequences and `\r`; sanitize before prompt
   matching. Keep a bounded output buffer (sliding tail if near full).
7. Current live system package may lag behind `main`; after implementing release a new version
   and update `/etc/nixos/modules/i3status-zig.nix` (version/rev/hash) + rebuild NixOS, and add
   the `.bluetooth` block/widget to `~/.config/i3status-zig/config.zon`. The user's live config
   already has `.removable`; follow the same pattern.
8. Build/test command on this machine: `nix develop --command zig build`,
   `nix develop --command zig build test --summary all`,
   `nix develop --command zig fmt --check src build.zig tools`,
   `nix develop --command zig test tools/zig_probe.zig`. Plain `zig build` can fail because
   `pkg-config`/dev `.pc` files may be missing after Nix GC.

## Acceptance checklist

- [ ] Bar block hidden with no adapter; off/on/connected glyphs + connected count correct.
- [ ] Paired list sorted connected-first then name; glyphs/battery/state/buttons; row→details.
- [ ] Detail view: Connect/Disconnect, Trust/Untrust, Forget/Remove confirmation; no overlap.
- [ ] Scan view: Start/Stop/20s timeout, RSSI list, Pair button, Back stops discovery.
- [ ] Pairing prompts: confirm/PIN/passkey/display/authorize parse with sanitized
  `bluetoothctl` output; confirm/input/cancel transitions; timeout/cancel cleanup.
- [ ] Async jobs never block bar loop; popup closes cleanly while jobs active.
- [ ] Hermetic tests pass; live test with an unpaired device (pair, connect, disconnect,
  trust, untrust, forget) and with current paired devices.
- [ ] Release/version sync + NixOS module/update instructions once live-tested.
