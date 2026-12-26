# Bluetooth widget — implementation plan / handover

**Status: implemented, unreleased** (working tree based on `v0.1.7`).

**Goal:** this block/widget is the future replacement for `blueman-applet` on this machine:
bar indicator + native popup cover adapter power/discoverable, paired-device management
(connect/disconnect, trust/untrust, forget/remove), discovery/pairing (widget-initiated and
device-initiated via a persistent agent), battery display and desktop connect/disconnect
notifications. `blueman-applet` may stay running as a temporary migration fallback during
implementation and live testing, but the target end state is Blueman stopped/removed with no
runtime dependency on it.

The design was prototyped, reverted, then implemented in `src/bluetooth.zig` (daemon-lifetime
service: BlueZ snapshot parsing, persistent pairing agent, scan child, actions,
notifications) and `src/widgets/bluetooth.zig` (UI-only popup widget). Treat this document as
the design and acceptance reference. The user approved the UI/UX, glyph mapping, runtime
approach (`busctl` + `bluetoothctl`; no BlueZ/D-Bus build dependency), and scope below.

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
- **Discoverable mode:** paired view header has a `[ Discoverable ]` toggle (active styling
  while `Adapter1.Discoverable` is true; disabled/hidden when adapter is off); state is read
  from the snapshot. BlueZ's own `DiscoverableTimeout` still applies; no custom timeout.
- **Notifications:** after the initial snapshot baseline, each connected/disconnected device
  transition triggers a transient `notify-send` notification matching the current Blueman
  `ConnectionNotifier` format: summary = device display name (trimmed Alias → Name → Address),
  body = `Connected` or `Disconnected`, and when the device reports `Battery1.Percentage` the
  connected body includes it as `Connected NN%` (e.g. `Keychron B6 Pro` / `Connected 98%`).
  If battery appears or changes shortly after connecting, replace the same notification (via
  `notify-send -p` id + `-r`) with the updated body and `battery` icon; icon is the device
  BlueZ `Icon` hint otherwise. Use `--transient`, app name `i3status-zig`, configurable with
  `bluetooth.notifications = true`; no startup or initial-scan notifications, and failures
  are ignored. Disconnect notifications always say `Disconnected` (no battery).
- **Persistent pairing agent:** the service keeps a `bluetoothctl --agent KeyboardDisplay`
  child registered as default agent for the daemon's lifetime so pairing initiated from
  another device (phone/PC pairing to this machine) reaches the popup too. When a prompt
  arrives while the Bluetooth popup is closed, the app auto-opens it on the prompt view
  (right-aligned fallback anchor like `--calendar`); closing the popup cancels a pending
  pairing. Widget-initiated `pair <MAC>` commands go through the same agent process.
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
- **Replacement target:** replace `blueman-applet` on this machine. It may stay running as a
  temporary migration fallback while the widget is tested, then be stopped/disabled. A
  persistent `bluetoothctl --agent KeyboardDisplay` agent is owned by a daemon-lifetime
  Bluetooth service (created only when the config has a `.bluetooth` block); discoverable
  toggles use `bluetoothctl discoverable on/off`; notifications use the system `notify-send`
  binary (already installed via `libnotify`).

## Blueman-applet replacement parity

Covered by this widget (daily-use path):

- bar presence (replaces the tray applet indicator; no tray icon needed),
- adapter power on/off and discoverable mode toggle,
- paired-device list, connect/disconnect, trust/untrust, forget/remove,
- discovery/scan and native pairing prompts (widget-initiated and device-initiated),
- battery percentage display,
- desktop connect/disconnect notifications.

Not part of this milestone unless requested:

- file transfer / obex browsing,
- network sharing / audio profile selection (handled by PipeWire/BlueZ),
- Blueman applet plugins/menus beyond the above.

If sway autostarts `blueman-applet`, leave it during migration; once the widget is live-tested
standalone, disable that autostart and optionally remove the package from the NixOS config.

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
  (`Powered`, `Discovering`, `Discoverable`, `DiscoverableTimeout`, `Name`/`Alias`,
  `Address`); device objects
  `/org/bluez/hci1/dev_<MAC>` have `org.bluez.Device1` (`Address`, `Alias`/`Name`, `Icon`,
  `Paired`, `Bonded`, `Trusted`, `Connected`, `RSSI`) and optionally
  `org.bluez.Battery1` (`Percentage`, type `y`).
- `bluetoothctl --help` supports `--agent <capability>`, `--timeout`, `scan`, `pair`,
  `cancel-pairing`, `trust`, `untrust`, `remove`, `connect`, `disconnect`, `power`,
  `discoverable`, `discoverable-timeout`, `agent`, `default-agent`.
- `notify-send` is available at `/run/current-system/sw/bin/notify-send` (installed via
  `libnotify` in the NixOS sway module); no build dependency is added.
- **Scan pitfall:** `busctl ... Adapter1.StartDiscovery` returns success, but BlueZ stops
  discovery as soon as the short-lived `busctl` D-Bus connection exits (`Discovering: false`).
  Must hold a long-lived client: spawn `bluetoothctl --timeout 30 scan on` as a child and keep
  it alive until Stop/deadline/cancel; killing the child ends discovery. Refresh state via
  `busctl` JSON while scanning.
- **Interactive pairing pitfall:** `bluetoothctl` emits ANSI colour/control sequences and shell
  prompts even on piped stdout; strip `ESC[...m`, `\r`, BEL and control bytes before parsing.
  Spawn `bluetoothctl --agent KeyboardDisplay` with stdin/stdout/stderr pipes; send
  `default-agent` after startup (verify on BlueZ 5.87 whether `--agent` already requests
  default) and `scan off\npair <MAC>\n` for widget-initiated pairing. Prompt strings from
  BlueZ agent (`client/agent.c`):
  `Confirm passkey %06u (yes/no):`, `Enter PIN code:`,
  `Enter passkey (number in 0-999999):`, `Accept pairing (yes/no):`,
  `Authorize service ... (yes/no):`, `PIN code: ...` / `Passkey: ...`.
  Completion tokens: `Pairing successful`, `Failed to pair`, `org.bluez.Error`.
- **Persistent agent pitfall:** while `blueman-applet` is still running during migration it
  registers its own pairing agent; both agents can compete for default. Our service should
  send `default-agent` when its `bluetoothctl --agent KeyboardDisplay` child starts (and after
  any restart), and the standalone test must run with Blueman stopped. The child is owned by
  the service, not the popup, so remote-initiated prompts survive popup close/reopen.
- Zig 0.17 notes: `std.posix.write` does not exist; use `std.os.linux.write` or `Io` writer.
  `std.process.Child.kill(io)`/`wait(io)` cleanup pipes; close stdin + set
  `child.stdin = null` to send EOF. Build/test on this machine with
  `nix develop --command zig build ...` (plain `zig build` may fail when dev `.pc` outputs are
  not in the store/path).

## UI mockups (approved in discussion)

Drawing conventions: `[ Label ]` = normal button (surface0 fill, surface2 frame, text);
hover = surface1 fill + accent frame + accent text; `[* Label *]` = active toggle
(discoverable on: accent fill + state_text); `[ … ]` = busy/disabled button (dim);
`<- Back` = plain text link (accent on hover). The pointer-hand cursor appears only over
interactive controls and paired rows; non-interactive rows/lines stay default. Status text is
the fixed bottom status line and persists until the next action or view change.

### Popup shell

Fixed size `width x (margin*3 + title_height(24) + divider(1) + max_rows*row_height +
status_height)` = 620 px wide, 8 list rows, 22 px status line (header content has equal
top/bottom margin padding; content views get a small top pad; wide enough for the
`Discoverable` and `Forget / Remove` button labels without truncation).

```text
+------------------------------------------------------------------+
| Header: title on left, view actions on right                     |
+------------------------------------------------------------------+
| List / content (max 8 rows, wheel scrolls long lists)            |
|                                                                  |
| Status line (blank or last action result/error)                  |
+------------------------------------------------------------------+
```

### Bar states

```text
No adapter: hidden
Powered off:        󰂲
Powered on, 0 conn: 󰂯
Connected (1):      󰂱 1
Connected (2):      󰂱 2
```

Default dynamic glyphs; an explicit block `.icon` still overrides them.

### Paired view

```text
+------------------------------------------------------------------+
| Bluetooth · hci1            [ Scan ] [ Discoverable ] [ Off ]    |
+------------------------------------------------------------------+
|   Keychron B6 Pro        97%  Connected     [ Disconnect ]      |
|   ATH-M50xBT2            —    Disconnected  [ Connect ]         |
|   GuliKit Controller XW  —    Disconnected  [ Connect ]         |
|   WF-1000XM5             —    Disconnected  [ Connect ]         |
|                                                                  |
+------------------------------------------------------------------+
```

Discoverable on (`[*Discoverable*]` = accent fill + dark text; state read from snapshot):

```text
+------------------------------------------------------------------+
| Bluetooth · hci1         [ Scan ] [*Discoverable*] [ Off ]       |
+------------------------------------------------------------------+
|   Keychron B6 Pro        97%  Connected     [ Disconnect ]      |
|   ATH-M50xBT2            —    Disconnected  [ Connect ]         |
|                                                                  |
+------------------------------------------------------------------+
```

Empty paired list:

```text
+------------------------------------------------------------------+
| Bluetooth · hci1            [ Scan ] [ Discoverable ] [ Off ]    |
+------------------------------------------------------------------+
| No paired devices.                                               |
| Use [ Scan ] to find nearby devices.                             |
|                                                                  |
+------------------------------------------------------------------+
```

Adapter off:

```text
+------------------------------------------------------------------+
| Bluetooth · Off                                     [ Power On ] |
+------------------------------------------------------------------+
| Bluetooth is powered off.                                        |
|                                                                  |
+------------------------------------------------------------------+
```

No adapter while popup is open (bar block hidden; Esc closes):

```text
+------------------------------------------------------------------+
| Bluetooth                                                        |
+------------------------------------------------------------------+
| No Bluetooth adapter found.                                      |
|                                                                  |
+------------------------------------------------------------------+
```

Busy action (clicked row button shows `…`, mutating controls dim/disabled, status line shows
progress):

```text
+------------------------------------------------------------------+
| Bluetooth · hci1            [ Scan ] [ Discoverable ] [ Off ]    |
+------------------------------------------------------------------+
|   Keychron B6 Pro        97%  Connected     [ Disconnect ]      |
|   ATH-M50xBT2            —    Disconnected  [ … ]               |
|   GuliKit Controller XW  —    Disconnected  [ Connect ]         |
|   WF-1000XM5             —    Disconnected  [ Connect ]         |
| Connecting ATH-M50xBT2…                                          |
+------------------------------------------------------------------+
```

Failure keeps the current view/list, re-enables buttons and shows the first error line:

```text
+------------------------------------------------------------------+
| Bluetooth · hci1            [ Scan ] [ Discoverable ] [ Off ]    |
+------------------------------------------------------------------+
|   Keychron B6 Pro        97%  Connected     [ Disconnect ]      |
|   ATH-M50xBT2            —    Disconnected  [ Connect ]         |
|   GuliKit Controller XW  —    Disconnected  [ Connect ]         |
|   WF-1000XM5             —    Disconnected  [ Connect ]         |
| Connect failed: org.bluez.Error.Failed                           |
+------------------------------------------------------------------+
```

Success messages use the same status line, e.g. `Connected <name>`, `Disconnected <name>`,
`Trusted <name>`, `Untrusted <name>`, `Forgot <name>`, `Powered on/off`,
`Discoverable on/off`, `Paired <name>`; failures use `<Action> failed: <first error line>`.

### Details view

Connected device:

```text
+------------------------------------------------------------------+
| <- Back   Keychron B6 Pro                                        |
+------------------------------------------------------------------+
|   Keychron B6 Pro                                               |
| input-keyboard · D3:A5:4E:38:24:AA                               |
| Status: Connected                                                |
| Paired: yes  Bonded: yes  Trusted: yes  Battery: 97%             |
|                                                                  |
| [ Disconnect ]  [ Untrust ]  [ Forget / Remove ]                 |
|                                                                  |
|                                                                  |
+------------------------------------------------------------------+
```

Disconnected device without battery:

```text
+------------------------------------------------------------------+
| <- Back   WF-1000XM5                                             |
+------------------------------------------------------------------+
|   WF-1000XM5                                                    |
| audio-headset · 94:DB:56:AA:BB:CC                                |
| Status: Disconnected                                             |
| Paired: yes  Bonded: yes  Trusted: no  Battery: —                |
|                                                                  |
| [ Connect ]  [ Trust ]  [ Forget / Remove ]                      |
|                                                                  |
|                                                                  |
+------------------------------------------------------------------+
```

Busy detail action (clicked button `…`, others dim, status shows progress):

```text
+------------------------------------------------------------------+
| <- Back   Keychron B6 Pro                                        |
+------------------------------------------------------------------+
|   Keychron B6 Pro                                               |
| input-keyboard · D3:A5:4E:38:24:AA                               |
| Status: Connected                                                |
| Paired: yes  Bonded: yes  Trusted: yes  Battery: 97%             |
|                                                                  |
| [ … ]  [ Untrust ]  [ Forget / Remove ]                          |
| Disconnecting Keychron B6 Pro…                                   |
+------------------------------------------------------------------+
```

Forget / Remove confirmation:

```text
+------------------------------------------------------------------+
| <- Back   Forget device?                                         |
+------------------------------------------------------------------+
| Remove pairing for "Keychron B6 Pro"?                            |
|                                                                  |
| [ Forget ]               [ Cancel ]                              |
|                                                                  |
|                                                                  |
|                                                                  |
+------------------------------------------------------------------+
```

Forget confirmation busy uses `[ … ]` on the Forget button and `Forgetting <name>…`; success
returns to the paired view with `Forgot <name>`, Cancel/Back returns to details.

### Scan view

Scanning with discovered unpaired devices (RSSI desc, then name):

```text
+------------------------------------------------------------------+
| <- Back   Scanning…                               [ Stop ]       |
+------------------------------------------------------------------+
|   WF-1000XM5                  -48 dBm  [ Pair ]                 |
|   New Keyboard                -61 dBm  [ Pair ]                 |
|   Nearby Headphones           —        [ Pair ]                 |
|                                                                  |
+------------------------------------------------------------------+
```

Scanning, nothing found yet:

```text
+------------------------------------------------------------------+
| <- Back   Scanning…                               [ Stop ]       |
+------------------------------------------------------------------+
| Searching for nearby devices…                                    |
|                                                                  |
|                                                                  |
|                                                                  |
|                                                                  |
|                                                                  |
|                                                                  |
|                                                                  |
+------------------------------------------------------------------+
```

Scan stopped with results (`Stop` ends early; 20 s deadline also stops it):

```text
+------------------------------------------------------------------+
| <- Back   Scan                                     [ Scan ]      |
+------------------------------------------------------------------+
|   WF-1000XM5                  -48 dBm  [ Pair ]                 |
|   New Keyboard                -61 dBm  [ Pair ]                 |
| Scan stopped.                                                    |
|                                                                  |
|                                                                  |
|                                                                  |
+------------------------------------------------------------------+
```

Scan stopped with no results:

```text
+------------------------------------------------------------------+
| <- Back   Scan                                     [ Scan ]      |
+------------------------------------------------------------------+
| No nearby unpaired devices.                                      |
| Press [ Scan ] to search.                                        |
|                                                                  |
|                                                                  |
|                                                                  |
|                                                                  |
+------------------------------------------------------------------+
```

### Pairing views

Widget-initiated pairing starts with waiting:

```text
+------------------------------------------------------------------+
| Pairing WF-1000XM5                                               |
+------------------------------------------------------------------+
| Waiting for device…                                              |
|                                                                  |
| [ Cancel ]                                                       |
|                                                                  |
|                                                                  |
|                                                                  |
|                                                                  |
+------------------------------------------------------------------+
```

Numeric confirmation:

```text
+------------------------------------------------------------------+
| Pairing WF-1000XM5                                               |
+------------------------------------------------------------------+
| Confirm passkey: 123456                                          |
| Does this match the code on the device?                          |
|                                                                  |
| [ Confirm ]              [ Cancel ]                              |
|                                                                  |
|                                                                  |
|                                                                  |
+------------------------------------------------------------------+
```

Accept pairing request (legacy/remote confirmation):

```text
+------------------------------------------------------------------+
| Pairing 94:DB:56:AA:BB:CC                                        |
+------------------------------------------------------------------+
| Accept pairing request from this device?                         |
|                                                                  |
| [ Confirm ]              [ Cancel ]                              |
|                                                                  |
|                                                                  |
|                                                                  |
|                                                                  |
+------------------------------------------------------------------+
```

Authorize service:

```text
+------------------------------------------------------------------+
| Pairing WF-1000XM5                                               |
+------------------------------------------------------------------+
| Authorize service:                                               |
| Audio Sink (0000110b-0000-1000-8000-00805f9b34fb)                |
|                                                                  |
| [ Authorize ]            [ Cancel ]                              |
|                                                                  |
|                                                                  |
|                                                                  |
+------------------------------------------------------------------+
```

PIN input (masked digits; `|` = accent caret; Enter submits, Esc cancels):

```text
+------------------------------------------------------------------+
| Pairing New Keyboard                                             |
+------------------------------------------------------------------+
| Enter PIN: ******|                                               |
|                                                                  |
| [ Pair ]                 [ Cancel ]                              |
|                                                                  |
|                                                                  |
|                                                                  |
|                                                                  |
+------------------------------------------------------------------+
```

Passkey input:

```text
+------------------------------------------------------------------+
| Pairing New Keyboard                                             |
+------------------------------------------------------------------+
| Enter passkey (0-999999): ******|                                |
|                                                                  |
| [ Pair ]                 [ Cancel ]                              |
|                                                                  |
|                                                                  |
|                                                                  |
|                                                                  |
+------------------------------------------------------------------+
```

Display PIN / passkey (Cancel only; no keyboard input):

```text
+------------------------------------------------------------------+
| Pairing WF-1000XM5                                               |
+------------------------------------------------------------------+
| Enter this PIN on the device: 123456                             |
|                                                                  |
| [ Cancel ]                                                       |
|                                                                  |
|                                                                  |
|                                                                  |
|                                                                  |
+------------------------------------------------------------------+
```

```text
+------------------------------------------------------------------+
| Pairing WF-1000XM5                                               |
+------------------------------------------------------------------+
| Enter this passkey on the device: 123456                         |
|                                                                  |
| [ Cancel ]                                                       |
|                                                                  |
|                                                                  |
|                                                                  |
|                                                                  |
+------------------------------------------------------------------+
```

Pairing failure (stays in pair view; Back returns to the return view; timeout uses the same
view with `Pairing timed out`):

```text
+------------------------------------------------------------------+
| Pairing WF-1000XM5                                               |
+------------------------------------------------------------------+
| Failed to pair                                                   |
| org.bluez.Error.AuthenticationFailed                             |
|                                                                  |
| [ Back ]                                                         |
|                                                                  |
|                                                                  |
|                                                                  |
+------------------------------------------------------------------+
```

Remote-initiated pairing uses the same prompt views with title `Pairing <name or MAC>`; if
the popup is closed, it auto-opens on that prompt (right-aligned fallback anchor). Closing
(Esc/click-outside) or Cancel cancels pairing. Widget-initiated Cancel/failure Back returns
to the scan view; remote-initiated Cancel/Back returns to the paired view; both show
`Pairing canceled`/`Pairing failed` in the status line.

### Notifications

Match Blueman's `ConnectionNotifier` + `BatteryWatcher` text layout (summary = device name,
body = status with battery when reported; transient):

```text
+---------------------------------------------+
| Keychron B6 Pro                             |
| Connected 98%                               |
+---------------------------------------------+
```

```text
+---------------------------------------------+
| WF-1000XM5                                  |
| Connected                                   |
+---------------------------------------------+
```

```text
+---------------------------------------------+
| Keychron B6 Pro                             |
| Disconnected                                |
+---------------------------------------------+
```

`notify-send --transient -a i3status-zig -p -i battery "<name>" "Connected 98%"`; battery
unknown uses `-i <BlueZ Icon hint>` and body `Connected`; disconnect uses `-i <BlueZ Icon
hint>` and body `Disconnected`. Remember the returned notification id while connected and
replace it (`-r <id>`) if battery appears/changes during the connection.

### Actions and interactive regions

- Bar block left click opens/toggles the Bluetooth popup; hidden with no adapter.
- Paired view: row click opens details (row highlights on hover); `[Connect]`/`[Disconnect]`
  per row; `[Scan]` starts scan; `[Discoverable]` toggles; `[Off]`/`[Power On]` toggles power;
  wheel scrolls rows.
- Details: `<- Back` returns to paired; connect/disconnect, trust/untrust, forget/remove
  buttons; `Forget / Remove` opens confirmation.
- Forget confirmation: `[Forget]` removes, `[Cancel]`/`<- Back` returns to details.
- Scan: `<- Back` stops scan and returns to paired; `[Stop]`/`[Scan]`; `[Pair]` starts
  pairing; wheel scrolls rows.
- Pair views: `[Confirm]`/`[Pair]`/`[Authorize]` submit prompt response; `[Cancel]` cancels
  pairing; Esc cancels/backs/closes; input accepts digits, Backspace, Enter; failure `[Back]`
  returns to the return view. Closing the popup while a prompt is active cancels pairing.
- Buttons and paired rows highlight on hover; scan rows are not clickable (only their Pair
  button); disabled/busy controls dim and ignore clicks.

## Implementation architecture

### `src/config.zig`

- Add `Kind.bluetooth` and `WidgetKind.bluetooth`.
- `BluetoothConfig`:
  `width=620`, `row_height=28`, `line_height=18`, `margin=10`, `max_rows=8`,
  `status_height=22`, `button_width=140`, `refresh_interval_ms=1000`,
  `scan_duration_ms=20000`, `notifications=true`.
- `WidgetsConfig.bluetooth: BluetoothConfig = .{}`.
- Defaults: `effectiveInterval(.bluetooth) = 5000`, `defaultIcon(.bluetooth) = "\u{f00af}"`,
  icon width 28, value width 36. Bluetooth block remains opt-in (not in `default_blocks`).
  The persistent service (agent/notifications) only runs when the config has a `.bluetooth`
  block.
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

### `src/bluetooth.zig` (persistent backend/service; new)

Bluetooth state, parsing, glyph mapping and the long-lived service live here (not in
`blocks.zig`) so they outlive the popup. `main` creates the service when the config has at
least one `.bluetooth` block and passes it to block refresh and the popup manager; the widget
holds a pointer to it. No service/agent/notifications run when no `.bluetooth` block is
configured.

- `Device`: fixed buffers for address (18), name (96), icon hint (32); `battery: ?u8`,
  `rssi: ?i32`, paired/bonded/trusted/connected bools; accessors `address()`, `name()`,
  `icon()`.
- `Snapshot`: `has_adapter`, `powered`, `discovering`, `discoverable`, adapter
  path/name/address, `devices: [24]Device`, `count`, `connected_count`.
- `parseBluetoothSnapshot(gpa, json_text)`: parse wrapper `data[0]` object; choose first
  `/org/bluez/hciN` with `org.bluez.Adapter1`; parse `Discoverable`; parse Device1 objects
  whose path starts with adapter path and contains `/dev_`; parse Battery1 Percentage (`y`
  variant); fallback name = Alias → Name → Address.
- `scanBluetooth(io, gpa)`: `std.process.run` `busctl --system --json=short call org.bluez /
  org.freedesktop.DBus.ObjectManager GetManagedObjects`, stdout limit 512 KB, timeout 1500 ms.
- `glyphForIcon(hint)`: fixed codepoint table (below) for the widget.
- `Service` with two background threads and mutex-protected shared state
  (`std.Io.Mutex.lockUncancelable(io)`/`unlock(io)`):
  - **Agent thread:** keeps a persistent `bluetoothctl --agent KeyboardDisplay` child alive
    (`.pipe` stdin/stdout/stderr), sends `default-agent`, restarts on exit with backoff.
    Sanitizes ANSI/`\r`/BEL/control output, detects prompt text/code and completion/error
    tokens, exposes prompt state (`none/confirm/pin/passkey/display/authorize`, code/text) and
    pair state/status (`idle/pairing/success/failed` + error line). Writes responses
    (`yes`/`no`/text), `scan off\npair <MAC>\n` for widget-initiated pairing, `cancel-pairing`;
    30 s timeout. Handles both widget-initiated and remote device-initiated prompts.
  - **Worker thread:** polls the snapshot every `refresh_interval_ms` (1 s); handles queued
    actions (`power`, `discoverable`, `connect`, `disconnect`, `trust`, `untrust`, `remove`)
    via short-lived `bluetoothctl` commands with timeouts (power/discoverable/trust/untrust/
    remove 5 s, connect 15 s, disconnect 8 s), capturing the first error line; manages the
    persistent scan child (`bluetoothctl --timeout 30 scan on`) with 20 s deadline and
    stop/kill; diffs connected devices against the previous snapshot after the initial
    baseline and runs transient `notify-send` notifications on connected/disconnected
    transitions when `notifications` is enabled (summary = device name; body = `Connected`,
    `Connected NN%` when `Battery1` is available, or `Disconnected`; captures `-p` id and
    replaces it via `-r` if battery appears/changes while connected; `--transient`, battery
    icon when connected with percentage else device `Icon` hint). Snapshot updates set a
    dirty flag so the bar/widget refresh immediately.
  - Widgets enqueue actions and read state through the service; closing the popup never waits
    for actions, scan or pairing. `deinit` stops scan, kills agent/scan children and joins
    threads.

### `src/blocks.zig`

- Bar block `refreshBluetooth(service)`: reads the service snapshot (no separate `busctl`
  process); hidden if `!has_adapter`; else sets the dynamic glyph and value = connected count
  only when >0; state `.idle`.
- Block refresh accepts the optional `*bluetooth.Service` (main passes it; blocks without
  Bluetooth ignore it).
- `appendBlocks`: handle empty value when `split`/icon-only (currently single block text needs
  `icon + value` / `icon` / `value` cases).

### `src/widgets/bluetooth.zig`

- UI-only native popup holding `*bluetooth.Service` and the config; no long-lived pairing
  agent, scan child, action jobs or notification state of its own. `View = { paired, detail,
  scan, pair_wait, pair_confirm, pair_input, pair_display, ask_forget }`.
- `tick(now_ms)` copies snapshot/prompt/status from the service under its mutex and redraws
  when changed; when the service has an active prompt (including remote-initiated pairing) the
  widget shows the prompt view. Pair input masks with `*`, caret accent; digits only max 32
  chars.
- Header: paired view title `Bluetooth · <adapter>` / `Bluetooth · Off` + `[Scan]`,
  `[Discoverable]` (active styling while on, disabled when powered off) and `[Off|Power On]`;
  scan `[‹ Back]` + title + `[Stop|Scan]`; detail/forget `[‹ Back]` + title; pair views title
  `Pairing <name>`. Adapter-off view shows `[Power On]` and "Bluetooth is powered off."
- Paired/scan list rows scrolled by wheel (`pointerAxis`); paired sorted connected first then
  case-insensitive name; scan unpaired sorted RSSI desc then name. Each row/action sends a
  command to the service; mutating action buttons are ignored while a service action is
  active, with the service status shown in the status line.
- Detail lines: glyph+name, `icon-hint · MAC`, `Status: Connected/Disconnected`, flags line
  with paired/bonded/trusted/battery, buttons at `rowsTop + 4*line_height + 20` (avoid
  overlapping flags; earlier prototype overlapped at `4*line_height+8`).
- Render buttons with `surface0` fill / `surface2` frame; hover `surface1` + accent frame +
  accent text; active styling for discoverable; disabled dim; pointer shape hand only when
  `hover != none`.
- `key(raw_key, text) -> KeyOutcome{changed, close}`: pair input handles Esc/Enter/Backspace/
  digits via `Display.keyText`; Enter submits to the service; Esc cancels pairing/back/close
  depending on view. `deinit` calls `service.requestScanStop()` and cancels an active pairing
  prompt
  when the popup closes so a remote prompt does not immediately re-open in a loop; it never
  joins action jobs (the service owns them).
- Tests (hermetic):
  - JSON fixture parsing adapter/Discoverable/devices/battery/RSSI.
  - Glyph mapping (`input-keyboard`, `input-gaming`, `audio-headset`, unknown).
  - Header (three buttons incl. discoverable)/row/detail/button hit testing with synthetic
    snapshot or geometry checks.
  - Pairing prompt detection (`Enter PIN code:`, `Confirm passkey 123456 (yes/no):`,
    `Authorize service ...`, `Enter passkey...`, `Accept pairing (yes/no):`) using pure parser
    helpers; no real Bluetooth.
  - Notification transition diff (baseline silent, connect/disconnect events, disabled) and
    body formatting (`Connected`, `Connected 98%`, `Disconnected`, no battery on disconnect).
  - Config parsing/bluetooth widget defaults (`notifications`, `button_width`, etc.).

### Wiring to existing files

- `src/main.zig`: creates/destroys `bluetooth.Service` when config has a `.bluetooth` block;
  passes it into `blocks.initStates`/refresh and `popup.Manager.init`; caps the poll timeout
  (250 ms) while the service is present so remote prompts open promptly; when
  `service.promptActive()` and the popup is not showing Bluetooth, opens the Bluetooth popup
  with `actions.fallbackPopupRequest(..., .bluetooth)` via `Manager.open`; tracks
  `service.revision()` to mark `.bluetooth` blocks due immediately; imports new modules in
  the test block.
- `src/popup/manager.zig`: imports `../widgets/bluetooth.zig` and `../bluetooth.zig`; adds
  `Kind.bluetooth`; `widgetSize` (fixed width), `measureWidget`, `Widget` union, `openPopup`
  init with service pointer, `closePopup` deinit, `draw` render, `currentCursorShape`,
  pointer press/motion/leave/axis, keyboard routing to `bt.key` (like Wi-Fi),
  `maxPollTimeoutMs` includes `.bluetooth` (100 ms), `tick` includes `.bluetooth`
  (`if (bt.tick(now_ms)) self.draw();`), public `open(req)` and `isKindActive(kind)`.
- `src/actions.zig`: `.bluetooth => .bluetooth` in popup kind mapping.
- `src/blocks.zig`: refresh signature accepts optional `*bluetooth.Service`; bar block reads
  the service snapshot and handles empty-value/single-icon text.
- `src/widgets/bluetooth.zig`: UI widget module; `src/bluetooth.zig`: service/backend module.
- Docs updated: README Bluetooth widget section + sample config, AGENTS layout/status,
  `doc/plan.md` D24/architecture, `doc/milestones.md` M12, CHANGELOG entry, and this plan.

## Known pitfalls / lessons from the reverted prototype

1. Manager `tick` switch originally lacked `.bluetooth` after wiring; popup stayed on "No
   Bluetooth adapter found" because the worker result was never joined. Keep the `.bluetooth`
   tick case so the widget syncs service snapshot/prompt state and redraws.
2. `std.posix.write` is unavailable in Zig 0.17; use `std.os.linux.write` (check signed result)
   or an `Io` writer.
3. Scan via short-lived `busctl StartDiscovery` does NOT persist; use persistent
   `bluetoothctl --timeout 30 scan on` child owned by the service and kill on cancel/Stop/20 s
   deadline.
4. Detail button row overlapped the flags line at `rowsTop + line_height*4 + 8`; use
   `rowsTop + line_height*4 + 20` (or compute from actual line metrics).
5. The persistent agent, scan child, action commands and notifications must live in the
   daemon-lifetime service, not in the popup widget; otherwise closing the popup kills the
   agent/tray replacement and joins can stall the bar. Widget `deinit` stops scan and cancels
   an active prompt, then returns immediately; service `deinit` kills children and joins its
   threads.
6. Closing the popup while a remote-initiated pairing prompt is active must cancel that
   pairing; otherwise the prompt auto-open logic reopens the popup immediately and loops.
7. `bluetoothctl` interactive output includes ANSI sequences and `\r`; sanitize before prompt
   matching. Keep a bounded output buffer (sliding tail if near full). Restart the persistent
   agent with backoff if it exits, and send `default-agent` so remote prompts route to us;
   while `blueman-applet` still runs it may compete for the default agent.
8. Notification diffs must start from an initial baseline (no notifications on startup or
   first snapshot); run `notify-send` off the UI thread with a short timeout and ignore
   failures. Never notify on every 1 s refresh. Match Blueman's format: summary is the device
   name, body is `Connected` / `Connected NN%` / `Disconnected` (battery only on connect),
   `--transient`; update via `-r` when battery arrives after the connect snapshot.
9. Discoverable state comes from `Adapter1.Discoverable` in the snapshot; BlueZ's
   `DiscoverableTimeout` can turn it off automatically, so the button must follow the
   snapshot rather than assume its action persists.
10. Current live system package may lag behind `main`; after implementing release a new version
    and update `/etc/nixos/modules/i3status-zig.nix` (version/rev/hash) + rebuild NixOS, and
    add the `.bluetooth` block/widget to `~/.config/i3status-zig/config.zon`. The service only
    runs when that block exists. `notify-send` is already provided by `libnotify` in the live
    NixOS config; no build dependency is added.
11. Build/test command on this machine: `nix develop --command zig build`,
    `nix develop --command zig build test --summary all`,
    `nix develop --command zig fmt --check src build.zig tools`,
    `nix develop --command zig test tools/zig_probe.zig`. Plain `zig build` can fail because
    `pkg-config`/dev `.pc` files may be missing after Nix GC.

## Acceptance checklist

- [x] Bar block hidden with no adapter; off/on/connected glyphs + connected count correct
  (unit tests + live connected state).
- [x] Paired list sorted connected-first then name; glyphs/battery/state/buttons; row→details
  (unit tests + live screenshot).
- [x] Detail view: Connect/Disconnect, Trust/Untrust, Forget/Remove confirmation; no overlap
  (unit tests + live screenshot).
- [x] Scan view: Start/Stop/20s timeout, RSSI list, Pair button, Back stops discovery
  (start/stop live-tested; RSSI list/order unit-tested; 20 s deadline implemented).
- [x] Discoverable toggle in paired header reflects/updates `Adapter1.Discoverable`, uses active
  styling while on, and is disabled/hidden when adapter is off (live-tested on/off).
- [ ] Pairing prompts: confirm/PIN/passkey/display/authorize parse with sanitized
  `bluetoothctl` output; confirm/input/cancel transitions; timeout/cancel cleanup. Parser and
  input/transitions are unit-tested; real-device prompt flow pending.
- [ ] Persistent agent registers as default; a pairing prompt initiated from another device
  auto-opens the Bluetooth popup prompt even when closed; closing/canceling cancels pairing;
  agent restarts if `bluetoothctl` exits. Persistent process/lifecycle verified live; remote
  prompt auto-open flow pending hardware.
- [ ] Desktop connect/disconnect notifications match Blueman format (device name summary;
  `Connected NN%`/`Connected`/`Disconnected` body; transient; battery icon when reported;
  replace update if battery arrives late), fire once per transition (no startup spam) and can
  be disabled via `bluetooth.notifications = false`. Body formatting/diff unit-tested; live
  connect/disconnect notification pending hardware.
- [x] Async service actions never block the bar loop; popup closes cleanly while actions,
  scan or pairing are active (service-thread architecture; live discoverable action and popup
  open/close verified).
- [x] Hermetic tests pass; live read-only test with current paired devices (bar snapshot,
  paired/detail views, discoverable toggle, scan start/stop).
- [ ] Live test with an unpaired device (pair, connect, disconnect, trust, untrust, forget)
  and connect/disconnect notification.
- [ ] Standalone live test with `blueman-applet` stopped (no competing tray/agent) passes the
  full pairing (both widget-initiated and device-initiated), discoverable, notification and
  device-management flow.
- [ ] Release/version sync + NixOS module/update instructions once live-tested, including
  disabling/removing `blueman-applet`.
