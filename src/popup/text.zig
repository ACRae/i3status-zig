//! Runtime Pango/Cairo text rendering for the native popup widgets.
//!
//! Uses the same font options as swaybar (SUBPIXEL RGB antialias, Pango
//! fractional glyph positions, single-paragraph layout) so widget text matches
//! the bar's font rendering. Requires system Pango/Cairo (C libraries).

const std = @import("std");

pub const Rgb = struct {
    r: u8,
    g: u8,
    b: u8,
};

pub const Rgba = struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8 = 255,
};

const cairo_t = opaque {};
const cairo_surface_t = opaque {};
const cairo_font_options_t = opaque {};
const pango_layout_t = opaque {};
const pango_context_t = opaque {};
const pango_font_description_t = opaque {};
const g_object = opaque {};

const CAIRO_FORMAT_RGB24: c_int = 1;
const CAIRO_OPERATOR_SOURCE: c_int = 1;
const CAIRO_OPERATOR_OVER: c_int = 2;
const CAIRO_ANTIALIAS_NONE: c_int = 1;
const CAIRO_ANTIALIAS_SUBPIXEL: c_int = 3;
const CAIRO_ANTIALIAS_BEST: c_int = 6;
const CAIRO_SUBPIXEL_ORDER_RGB: c_int = 1;

extern "c" fn cairo_image_surface_create_for_data(
    data: [*]u8,
    format: c_int,
    width: c_int,
    height: c_int,
    stride: c_int,
) ?*cairo_surface_t;
extern "c" fn cairo_surface_flush(surface: *cairo_surface_t) void;
extern "c" fn cairo_surface_mark_dirty(surface: *cairo_surface_t) void;
extern "c" fn cairo_surface_destroy(surface: *cairo_surface_t) void;
extern "c" fn cairo_create(surface: *cairo_surface_t) ?*cairo_t;
extern "c" fn cairo_destroy(cr: *cairo_t) void;
extern "c" fn cairo_save(cr: *cairo_t) void;
extern "c" fn cairo_restore(cr: *cairo_t) void;
extern "c" fn cairo_set_source_rgb(cr: *cairo_t, r: f64, g: f64, b: f64) void;
extern "c" fn cairo_set_source_rgba(cr: *cairo_t, r: f64, g: f64, b: f64, a: f64) void;
extern "c" fn cairo_set_operator(cr: *cairo_t, operator: c_int) void;
extern "c" fn cairo_set_antialias(cr: *cairo_t, antialias: c_int) void;
extern "c" fn cairo_rectangle(cr: *cairo_t, x: f64, y: f64, width: f64, height: f64) void;
extern "c" fn cairo_fill(cr: *cairo_t) void;
extern "c" fn cairo_paint(cr: *cairo_t) void;
extern "c" fn cairo_move_to(cr: *cairo_t, x: f64, y: f64) void;
extern "c" fn cairo_font_options_create() ?*cairo_font_options_t;
extern "c" fn cairo_font_options_destroy(options: *cairo_font_options_t) void;
extern "c" fn cairo_font_options_set_antialias(options: *cairo_font_options_t, antialias: c_int) void;
extern "c" fn cairo_font_options_set_subpixel_order(options: *cairo_font_options_t, order: c_int) void;
extern "c" fn cairo_set_font_options(cr: *cairo_t, options: *const cairo_font_options_t) void;

extern "c" fn pango_font_description_from_string(str: [*:0]const u8) ?*pango_font_description_t;
extern "c" fn pango_font_description_free(desc: *pango_font_description_t) void;
extern "c" fn pango_layout_set_font_description(layout: *pango_layout_t, desc: *const pango_font_description_t) void;
extern "c" fn pango_layout_set_text(layout: *pango_layout_t, text: [*]const u8, length: c_int) void;
extern "c" fn pango_layout_get_pixel_size(layout: *pango_layout_t, width: *c_int, height: *c_int) void;
extern "c" fn pango_layout_get_context(layout: *pango_layout_t) ?*pango_context_t;
extern "c" fn pango_context_set_round_glyph_positions(context: *pango_context_t, round: c_int) void;
extern "c" fn pango_layout_set_single_paragraph_mode(layout: *pango_layout_t, setting: c_int) void;
extern "c" fn pango_cairo_create_layout(cr: *cairo_t) ?*pango_layout_t;
extern "c" fn pango_cairo_update_layout(cr: *cairo_t, layout: *pango_layout_t) void;
extern "c" fn pango_cairo_show_layout(cr: *cairo_t, layout: *pango_layout_t) void;
extern "c" fn pango_cairo_context_set_font_options(context: *pango_context_t, options: *const cairo_font_options_t) void;
extern "c" fn g_object_unref(object: *g_object) void;

pub const TextExtents = struct { width: i32, height: i32 };

pub const Context = struct {
    surface: *cairo_surface_t,
    cr: *cairo_t,
    font_options: *cairo_font_options_t,
    font_desc: *pango_font_description_t,
    width: i32,
    height: i32,

    pub fn init(pixels: [*]u8, width: i32, height: i32, stride: i32, allocator: std.mem.Allocator, font: []const u8) !Context {
        const surface = cairo_image_surface_create_for_data(pixels, CAIRO_FORMAT_RGB24, width, height, stride) orelse return error.CairoFailed;
        errdefer cairo_surface_destroy(surface);
        cairo_surface_mark_dirty(surface);

        const cr = cairo_create(surface) orelse return error.CairoFailed;
        errdefer cairo_destroy(cr);

        const font_options = cairo_font_options_create() orelse return error.CairoFailed;
        errdefer cairo_font_options_destroy(font_options);
        // Same choices as swaybar's textaa_sharp for opaque backgrounds.
        cairo_font_options_set_antialias(font_options, CAIRO_ANTIALIAS_SUBPIXEL);
        cairo_font_options_set_subpixel_order(font_options, CAIRO_SUBPIXEL_ORDER_RGB);
        cairo_set_font_options(cr, font_options);
        cairo_set_antialias(cr, CAIRO_ANTIALIAS_BEST);

        const font_z = try allocator.dupeSentinel(u8, font, 0);
        defer allocator.free(font_z);
        const font_desc = pango_font_description_from_string(font_z) orelse return error.PangoFailed;
        errdefer pango_font_description_free(font_desc);

        return .{
            .surface = surface,
            .cr = cr,
            .font_options = font_options,
            .font_desc = font_desc,
            .width = width,
            .height = height,
        };
    }

    pub fn deinit(self: *Context) void {
        cairo_surface_flush(self.surface);
        pango_font_description_free(self.font_desc);
        cairo_font_options_destroy(self.font_options);
        cairo_destroy(self.cr);
        cairo_surface_destroy(self.surface);
    }

    fn setColor(self: *Context, color: Rgb) void {
        cairo_set_source_rgb(
            self.cr,
            @as(f64, @floatFromInt(color.r)) / 255.0,
            @as(f64, @floatFromInt(color.g)) / 255.0,
            @as(f64, @floatFromInt(color.b)) / 255.0,
        );
    }

    fn setColorRgba(self: *Context, color: Rgba) void {
        cairo_set_source_rgba(
            self.cr,
            @as(f64, @floatFromInt(color.r)) / 255.0,
            @as(f64, @floatFromInt(color.g)) / 255.0,
            @as(f64, @floatFromInt(color.b)) / 255.0,
            @as(f64, @floatFromInt(color.a)) / 255.0,
        );
    }

    pub fn fill(self: *Context, color: Rgb) void {
        cairo_save(self.cr);
        cairo_set_operator(self.cr, CAIRO_OPERATOR_SOURCE);
        self.setColor(color);
        cairo_paint(self.cr);
        cairo_restore(self.cr);
    }

    pub fn fillRect(self: *Context, x: i32, y: i32, w: i32, h: i32, color: Rgb) void {
        self.fillRectRgba(x, y, w, h, .{ .r = color.r, .g = color.g, .b = color.b });
    }

    pub fn fillRectRgba(self: *Context, x: i32, y: i32, w: i32, h: i32, color: Rgba) void {
        if (w <= 0 or h <= 0 or color.a == 0) return;
        cairo_save(self.cr);
        cairo_set_operator(self.cr, if (color.a == 255) CAIRO_OPERATOR_SOURCE else CAIRO_OPERATOR_OVER);
        self.setColorRgba(color);
        cairo_set_antialias(self.cr, CAIRO_ANTIALIAS_NONE);
        cairo_rectangle(self.cr, @floatFromInt(x), @floatFromInt(y), @floatFromInt(w), @floatFromInt(h));
        cairo_fill(self.cr);
        cairo_restore(self.cr);
    }

    pub fn measureText(self: *Context, text: []const u8) TextExtents {
        const layout = self.makeLayout(text) catch return .{ .width = 0, .height = 0 };
        defer g_object_unref(@ptrCast(layout));
        var w: c_int = 0;
        var h: c_int = 0;
        pango_layout_get_pixel_size(layout, &w, &h);
        return .{ .width = w, .height = h };
    }

    fn makeLayout(self: *Context, text: []const u8) !*pango_layout_t {
        const layout = pango_cairo_create_layout(self.cr) orelse return error.PangoFailed;
        const ctx = pango_layout_get_context(layout) orelse {
            g_object_unref(@ptrCast(layout));
            return error.PangoFailed;
        };
        pango_context_set_round_glyph_positions(ctx, 0);
        pango_cairo_context_set_font_options(ctx, self.font_options);
        pango_layout_set_single_paragraph_mode(layout, 1);
        pango_layout_set_font_description(layout, self.font_desc);
        pango_layout_set_text(layout, text.ptr, @intCast(text.len));
        pango_cairo_update_layout(self.cr, layout);
        return layout;
    }

    pub fn drawText(self: *Context, x: f64, y: f64, text: []const u8, color: Rgb) void {
        self.drawTextRgba(x, y, text, .{ .r = color.r, .g = color.g, .b = color.b });
    }

    pub fn drawTextRgba(self: *Context, x: f64, y: f64, text: []const u8, color: Rgba) void {
        const layout = self.makeLayout(text) catch return;
        defer g_object_unref(@ptrCast(layout));
        cairo_save(self.cr);
        cairo_set_operator(self.cr, CAIRO_OPERATOR_OVER);
        self.setColorRgba(color);
        cairo_move_to(self.cr, x, y);
        pango_cairo_show_layout(self.cr, layout);
        cairo_restore(self.cr);
    }

    pub fn drawTextCentered(self: *Context, center_x: f64, y: f64, text: []const u8, color: Rgb) void {
        const layout = self.makeLayout(text) catch return;
        defer g_object_unref(@ptrCast(layout));
        var w: c_int = 0;
        var h: c_int = 0;
        pango_layout_get_pixel_size(layout, &w, &h);
        const x = center_x - @as(f64, @floatFromInt(w)) / 2.0;
        cairo_save(self.cr);
        cairo_set_operator(self.cr, CAIRO_OPERATOR_OVER);
        self.setColor(color);
        cairo_move_to(self.cr, x, y);
        pango_cairo_show_layout(self.cr, layout);
        cairo_restore(self.cr);
    }
};
