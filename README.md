# i3status-zig

A minimal [i3bar JSON protocol](https://swaywm.org) status generator for **swaybar**, written
in pure Zig with no C dependencies. It is the successor to the i3status-rust setup on this
NixOS + sway machine and is built to fix the gaps that i3status-rust never solved natively:

* fixed-width blocks (`min_width` + `align`) so values changing (mute, CPU 100%) never shift
  the bar;
* native click geometry (`x`, `relative_x`, `width`, `height`, …) for anchored popups such as
  the calendar;
* a built-in keyboard-layout block that derives the short layout code (PT/US) from sway's
  `xkb_layout` and active layout index, with no manual mapping table;
* no proxy wrapper script — swaybar talks to i3status-zig directly.

The exact centre-of-bar clock request is a swaybar limitation (swaybar right-aligns the whole
status line) and is out of scope.

## Status

M0 scaffold only. See [doc/plan.md](doc/plan.md), [doc/milestones.md](doc/milestones.md),
[doc/protocols.md](doc/protocols.md) and the [handover notes](doc/handover.md).

## Build

Requires Zig 0.17.1.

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

## License

MIT — see [LICENSE](LICENSE).
