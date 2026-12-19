//! Minimal xkbcommon wrapper for translating Wayland key events using the
//! compositor-provided keymap (respects the active layout/group and modifiers).

const std = @import("std");

const Context = opaque {};
const Keymap = opaque {};
const State = opaque {};

extern "c" fn xkb_context_new(flags: c_int) ?*Context;
extern "c" fn xkb_context_unref(context: *Context) void;
extern "c" fn xkb_keymap_new_from_string(context: *Context, string: [*:0]const u8, format: c_int, flags: c_int) ?*Keymap;
extern "c" fn xkb_keymap_unref(keymap: *Keymap) void;
extern "c" fn xkb_state_new(keymap: *Keymap) ?*State;
extern "c" fn xkb_state_unref(state: *State) void;
extern "c" fn xkb_state_update_mask(
    state: *State,
    depressed: u32,
    latched: u32,
    locked: u32,
    depressed_layout: u32,
    latched_layout: u32,
    locked_layout: u32,
) c_int;
extern "c" fn xkb_state_key_get_utf8(state: *State, keycode: u32, buffer: [*]u8, size: usize) c_int;

const keymap_format_text_v1: c_int = 1;

pub const Keyboard = struct {
    context: ?*Context = null,
    keymap: ?*Keymap = null,
    state: ?*State = null,

    pub fn deinit(self: *Keyboard) void {
        if (self.state) |s| xkb_state_unref(s);
        if (self.keymap) |k| xkb_keymap_unref(k);
        if (self.context) |c| xkb_context_unref(c);
        self.* = .{};
    }

    pub fn loadKeymap(self: *Keyboard, text: [:0]const u8) void {
        if (self.context == null) self.context = xkb_context_new(0);
        const ctx = self.context orelse return;
        if (self.state) |s| {
            xkb_state_unref(s);
            self.state = null;
        }
        if (self.keymap) |k| {
            xkb_keymap_unref(k);
            self.keymap = null;
        }
        const km = xkb_keymap_new_from_string(ctx, text.ptr, keymap_format_text_v1, 0) orelse return;
        const st = xkb_state_new(km) orelse {
            xkb_keymap_unref(km);
            return;
        };
        self.keymap = km;
        self.state = st;
    }

    pub fn updateModifiers(self: *Keyboard, depressed: u32, latched: u32, locked: u32, group: u32) void {
        const st = self.state orelse return;
        _ = xkb_state_update_mask(st, depressed, latched, locked, 0, 0, group);
    }

    /// Translates an evdev Wayland key code into UTF-8 text. Returns an empty
    /// slice for non-text keys.
    pub fn keyText(self: *Keyboard, evdev_keycode: u32, buf: *[16]u8) []const u8 {
        const st = self.state orelse return "";
        // xkbcommon keycodes are evdev keycodes + 8.
        const n = xkb_state_key_get_utf8(st, evdev_keycode + 8, buf, buf.len);
        if (n <= 0) return "";
        const len: usize = @intCast(n);
        if (len > buf.len) return buf[0..buf.len];
        return buf[0..len];
    }
};
