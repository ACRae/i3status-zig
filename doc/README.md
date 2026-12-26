# i3status-zig documentation

Start with [../AGENTS.md](../AGENTS.md) for the working rules, commands and caveats.

* [handover.md](handover.md) — what the previous i3status-rust setup did, the five missing
  features, legacy scripts/config, what i3status-zig replaces and settled decisions.
* [plan.md](plan.md) — goals, environment survey, decisions, architecture and risks.
* [bluetooth-plan.md](bluetooth-plan.md) — full design and handover plan for the planned native
  Bluetooth widget (not implemented as of v0.1.7).
* [milestones.md](milestones.md) — roadmap M0–M10, deliverables and acceptance checks.
* [protocols.md](protocols.md) — verified swaybar 1.12 i3bar protocol facts, click events,
  `min_width`/`align`, sway IPC and the gsimplecal anchoring recipe.
* [zig-0.17.md](zig-0.17.md) — verified Zig 0.17 patterns and traps, with sources and a
  hermetic probe ([../tools/zig_probe.zig](../tools/zig_probe.zig)).
