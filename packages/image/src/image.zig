// Home Image Processing Library
// Native support for common image formats with Sharp-like manipulation API

const std = @import("std");
const png = @import("formats/png.zig");
const bmp = @import("formats/bmp.zig");
const jpeg = @import("formats/jpeg.zig");
const gif = @import("formats/gif.zig");
const webp = @import("formats/webp.zig");
const avif = @import("formats/avif.zig");
const heic = @import("formats/heic.zig");
const jp2 = @import("formats/jp2.zig");
const tiff = @import("formats/tiff.zig");
const svg = @import("formats/svg.zig");
const ico = @import("formats/ico.zig");
const tga = @import("formats/tga.zig");
const ppm = @import("formats/ppm.zig");
const qoi = @import("formats/qoi.zig");
const hdr = @import("formats/hdr.zig");
const dds = @import("formats/dds.zig");
const psd = @import("formats/psd.zig");
const exr = @import("formats/exr.zig");
const jxl = @import("formats/jxl.zig");
const flif = @import("formats/flif.zig");
const raw = @import("formats/raw.zig");

// Metadata modules
const exif_metadata = @import("metadata/exif.zig");
const icc_metadata = @import("metadata/icc.zig");
const xmp_metadata = @import("metadata/xmp.zig");
const iptc_metadata = @import("metadata/iptc.zig");

// SIMD-optimized operations
const simd_ops = @import("simd.zig");

// Streaming and parallel processing
const streaming_ops = @import("streaming.zig");
const parallel_ops = @import("parallel.zig");

// Operations modules
const resize_ops = @import("ops/resize.zig");
const crop_ops = @import("ops/crop.zig");
const transform_ops = @import("ops/transform.zig");
const color_ops = @import("ops/color.zig");
const filter_ops = @import("ops/filter.zig");

// Drawing and effects modules
const draw_ops = @import("draw.zig");
const blend_ops = @import("blend.zig");
const compare_ops = @import("compare.zig");
const watermark_ops = @import("watermark.zig");
const dither_ops = @import("dither.zig");

// Advanced modules
const analysis_ops = @import("analysis.zig");
const filters_ops = @import("filters.zig");
const colorspace_ops = @import("colorspace.zig");
const compose_ops = @import("compose.zig");
const text_ops = @import("text.zig");
const utils_ops = @import("utils.zig");
const format_utils_ops = @import("format_utils.zig");

// New advanced modules
const gpu_ops = @import("gpu.zig");
const effects_ops = @import("effects.zig");
const selection_ops = @import("selection.zig");
const curves_ops = @import("curves.zig");
const raw_processing = @import("raw.zig");
const hdr_processing = @import("hdr.zig");
const history_ops = @import("history.zig");
const sprite_ops = @import("sprite.zig");

// Latest advanced modules
const vector_ops = @import("vector.zig");
const ocr_ops = @import("ocr.zig");
const barcode_ops = @import("barcode.zig");
const forensics_ops = @import("forensics.zig");
const steganography_ops = @import("steganography.zig");
const morphing_ops = @import("morphing.zig");
const panorama_ops = @import("panorama.zig");
const focus_stack_ops = @import("focus_stack.zig");
const color_blindness_ops = @import("color_blindness.zig");
const print_prep_ops = @import("print_prep.zig");

// ============================================================================
// Core Types
// ============================================================================

pub const PixelFormat = enum {
    rgba8, // 4 bytes per pixel (default)
    rgb8, // 3 bytes per pixel
    grayscale8, // 1 byte per pixel
    grayscale16, // 2 bytes per pixel
    rgba16, // 8 bytes per pixel
    rgb16, // 6 bytes per pixel
    indexed8, // 1 byte per pixel (palette-based)

    pub fn bytesPerPixel(self: PixelFormat) u8 {
        return switch (self) {
            .rgba8 => 4,
            .rgb8 => 3,
            .grayscale8 => 1,
            .grayscale16 => 2,
            .rgba16 => 8,
            .rgb16 => 6,
            .indexed8 => 1,
        };
    }

    pub fn hasAlpha(self: PixelFormat) bool {
        return switch (self) {
            .rgba8, .rgba16 => true,
            else => false,
        };
    }
};

pub const ImageFormat = enum {
    png,
    jpeg,
    webp,
    gif,
    bmp,
    tiff,
    avif,
    heic,
    jp2, // JPEG 2000
    svg,
    ico,
    tga,
    ppm,
    qoi,
    hdr,
    dds,
    psd,
    exr,
    jxl,
    flif,
    raw, // DNG, CR2, NEF, ARW
    unknown,

    pub fn fromExtension(ext: []const u8) ImageFormat {
        if (std.mem.eql(u8, ext, ".png")) return .png;
        if (std.mem.eql(u8, ext, ".jpg") or std.mem.eql(u8, ext, ".jpeg")) return .jpeg;
        if (std.mem.eql(u8, ext, ".webp")) return .webp;
        if (std.mem.eql(u8, ext, ".gif")) return .gif;
        if (std.mem.eql(u8, ext, ".bmp")) return .bmp;
        if (std.mem.eql(u8, ext, ".tiff") or std.mem.eql(u8, ext, ".tif")) return .tiff;
        if (std.mem.eql(u8, ext, ".avif")) return .avif;
        if (std.mem.eql(u8, ext, ".heic") or std.mem.eql(u8, ext, ".heif")) return .heic;
        if (std.mem.eql(u8, ext, ".jp2") or std.mem.eql(u8, ext, ".j2k") or std.mem.eql(u8, ext, ".jpx")) return .jp2;
        if (std.mem.eql(u8, ext, ".svg")) return .svg;
        if (std.mem.eql(u8, ext, ".ico") or std.mem.eql(u8, ext, ".cur")) return .ico;
        if (std.mem.eql(u8, ext, ".tga") or std.mem.eql(u8, ext, ".targa")) return .tga;
        if (std.mem.eql(u8, ext, ".ppm") or std.mem.eql(u8, ext, ".pgm") or std.mem.eql(u8, ext, ".pbm") or std.mem.eql(u8, ext, ".pnm")) return .ppm;
        if (std.mem.eql(u8, ext, ".qoi")) return .qoi;
        if (std.mem.eql(u8, ext, ".hdr") or std.mem.eql(u8, ext, ".rgbe")) return .hdr;
        if (std.mem.eql(u8, ext, ".dds")) return .dds;
        if (std.mem.eql(u8, ext, ".psd") or std.mem.eql(u8, ext, ".psb")) return .psd;
        if (std.mem.eql(u8, ext, ".exr")) return .exr;
        if (std.mem.eql(u8, ext, ".jxl")) return .jxl;
        if (std.mem.eql(u8, ext, ".flif")) return .flif;
        if (std.mem.eql(u8, ext, ".dng") or std.mem.eql(u8, ext, ".cr2") or std.mem.eql(u8, ext, ".nef") or std.mem.eql(u8, ext, ".arw") or std.mem.eql(u8, ext, ".raw")) return .raw;
        return .unknown;
    }

    pub fn fromMagicBytes(data: []const u8) ImageFormat {
        if (data.len < 2) return .unknown;

        // BMP: BM (check early since it's only 2 bytes)
        if (data[0] == 'B' and data[1] == 'M') {
            return .bmp;
        }

        // JPEG: FF D8 FF
        if (data.len >= 3 and data[0] == 0xFF and data[1] == 0xD8 and data[2] == 0xFF) {
            return .jpeg;
        }

        // GIF: GIF87a or GIF89a
        if (data.len >= 6 and data[0] == 'G' and data[1] == 'I' and data[2] == 'F') {
            return .gif;
        }

        // PNG: 89 50 4E 47 0D 0A 1A 0A
        if (data.len >= 8 and data[0] == 0x89 and data[1] == 'P' and data[2] == 'N' and data[3] == 'G') {
            return .png;
        }

        // WebP: RIFF....WEBP
        if (data.len >= 12 and data[0] == 'R' and data[1] == 'I' and data[2] == 'F' and data[3] == 'F' and data[8] == 'W' and data[9] == 'E' and data[10] == 'B' and data[11] == 'P') {
            return .webp;
        }

        // TIFF: II (little endian) or MM (big endian)
        if (data.len >= 4) {
            if ((data[0] == 'I' and data[1] == 'I' and data[2] == 42 and data[3] == 0) or
                (data[0] == 'M' and data[1] == 'M' and data[2] == 0 and data[3] == 42))
            {
                return .tiff;
            }
        }

        // JPEG 2000: 00 00 00 0C 6A 50 20 20 (JP2 signature box)
        if (data.len >= 12 and data[0] == 0x00 and data[1] == 0x00 and data[2] == 0x00 and data[3] == 0x0C and
            data[4] == 0x6A and data[5] == 0x50 and data[6] == 0x20 and data[7] == 0x20)
        {
            return .jp2;
        }

        // JPEG 2000 codestream: FF 4F FF 51
        if (data.len >= 4 and data[0] == 0xFF and data[1] == 0x4F and data[2] == 0xFF and data[3] == 0x51) {
            return .jp2;
        }

        // AVIF/HEIC: Check for ftyp box with appropriate brands
        if (data.len >= 12 and data[4] == 'f' and data[5] == 't' and data[6] == 'y' and data[7] == 'p') {
            // Check major brand
            if (std.mem.eql(u8, data[8..12], "avif") or std.mem.eql(u8, data[8..12], "avis")) {
                return .avif;
            }
            if (std.mem.eql(u8, data[8..12], "heic") or std.mem.eql(u8, data[8..12], "heix") or
                std.mem.eql(u8, data[8..12], "hevc") or std.mem.eql(u8, data[8..12], "hevx") or
                std.mem.eql(u8, data[8..12], "mif1"))
            {
                return .heic;
            }
        }

        // SVG: Check for <?xml or <svg
        if (data.len >= 5) {
            // Skip leading whitespace
            var i: usize = 0;
            while (i < data.len and i < 256 and std.ascii.isWhitespace(data[i])) {
                i += 1;
            }
            if (i + 5 <= data.len and std.mem.eql(u8, data[i..][0..5], "<?xml")) {
                return .svg;
            }
            if (i + 4 <= data.len and std.mem.eql(u8, data[i..][0..4], "<svg")) {
                return .svg;
            }
        }

        // ICO: 00 00 01 00 (icon) or 00 00 02 00 (cursor)
        if (data.len >= 4 and data[0] == 0 and data[1] == 0 and (data[2] == 1 or data[2] == 2) and data[3] == 0) {
            return .ico;
        }

        // QOI: qoif magic
        if (data.len >= 4 and data[0] == 'q' and data[1] == 'o' and data[2] == 'i' and data[3] == 'f') {
            return .qoi;
        }

        // DDS: DDS magic
        if (data.len >= 4 and data[0] == 'D' and data[1] == 'D' and data[2] == 'S' and data[3] == ' ') {
            return .dds;
        }

        // PSD: 8BPS magic
        if (data.len >= 4 and data[0] == '8' and data[1] == 'B' and data[2] == 'P' and data[3] == 'S') {
            return .psd;
        }

        // EXR: 76 2F 31 01
        if (data.len >= 4 and data[0] == 0x76 and data[1] == 0x2F and data[2] == 0x31 and data[3] == 0x01) {
            return .exr;
        }

        // HDR/RGBE: #?RADIANCE or #?RGBE
        if (data.len >= 10 and std.mem.eql(u8, data[0..10], "#?RADIANCE")) {
            return .hdr;
        }
        if (data.len >= 6 and std.mem.eql(u8, data[0..6], "#?RGBE")) {
            return .hdr;
        }

        // PPM/PGM/PBM: P1-P6
        if (data.len >= 2 and data[0] == 'P' and data[1] >= '1' and data[1] <= '7') {
            return .ppm;
        }

        // JXL: Container or naked codestream
        if (data.len >= 12 and data[0] == 0x00 and data[1] == 0x00 and data[2] == 0x00 and data[3] == 0x0C and
            data[4] == 0x4A and data[5] == 0x58 and data[6] == 0x4C and data[7] == 0x20)
        {
            return .jxl;
        }
        if (data.len >= 2 and data[0] == 0xFF and data[1] == 0x0A) {
            return .jxl;
        }

        // FLIF: FLIF magic
        if (data.len >= 4 and std.mem.eql(u8, data[0..4], "FLIF")) {
            return .flif;
        }

        // RAW camera formats (TIFF-based): II or MM marker with magic 42
        // But NOT regular TIFF - check for camera-specific markers
        if (data.len >= 10) {
            const is_le = data[0] == 'I' and data[1] == 'I';
            const is_be = data[0] == 'M' and data[1] == 'M';
            if (is_le or is_be) {
                // Check for CR2 (Canon)
                if (data[8] == 'C' and data[9] == 'R') {
                    return .raw;
                }
                // For DNG, NEF, ARW - need more sophisticated detection
                // These are detected by extension primarily
            }
        }

        // TGA: Complex - check for valid header structure (no magic, detect by header validity)
        // TGA has no magic bytes, so it's last resort and detected by file extension primarily

        return .unknown;
    }

    pub fn mimeType(self: ImageFormat) []const u8 {
        return switch (self) {
            .png => "image/png",
            .jpeg => "image/jpeg",
            .webp => "image/webp",
            .gif => "image/gif",
            .bmp => "image/bmp",
            .tiff => "image/tiff",
            .avif => "image/avif",
            .heic => "image/heic",
            .jp2 => "image/jp2",
            .svg => "image/svg+xml",
            .ico => "image/x-icon",
            .tga => "image/x-tga",
            .ppm => "image/x-portable-anymap",
            .qoi => "image/qoi",
            .hdr => "image/vnd.radiance",
            .dds => "image/vnd.ms-dds",
            .psd => "image/vnd.adobe.photoshop",
            .exr => "image/x-exr",
            .jxl => "image/jxl",
            .flif => "image/flif",
            .raw => "image/x-dcraw",
            .unknown => "application/octet-stream",
        };
    }
};

pub const Color16 = struct { r: u16, g: u16, b: u16, a: u16 = 65535 };
pub const Color = struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8 = 255,

    pub const BLACK = Color{ .r = 0, .g = 0, .b = 0, .a = 255 };
    pub const WHITE = Color{ .r = 255, .g = 255, .b = 255, .a = 255 };
    pub const RED = Color{ .r = 255, .g = 0, .b = 0, .a = 255 };
    pub const GREEN = Color{ .r = 0, .g = 255, .b = 0, .a = 255 };
    pub const BLUE = Color{ .r = 0, .g = 0, .b = 255, .a = 255 };
    pub const TRANSPARENT = Color{ .r = 0, .g = 0, .b = 0, .a = 0 };

    pub fn fromRgba(r: u8, g: u8, b: u8, a: u8) Color {
        return .{ .r = r, .g = g, .b = b, .a = a };
    }

    pub fn fromRgb(r: u8, g: u8, b: u8) Color {
        return .{ .r = r, .g = g, .b = b, .a = 255 };
    }

    pub fn fromHex(hex: u32) Color {
        return .{
            .r = @truncate((hex >> 24) & 0xFF),
            .g = @truncate((hex >> 16) & 0xFF),
            .b = @truncate((hex >> 8) & 0xFF),
            .a = @truncate(hex & 0xFF),
        };
    }

    pub fn toGrayscale(self: Color) u8 {
        // ITU-R BT.601 luma coefficients
        const r: u32 = self.r;
        const g: u32 = self.g;
        const b: u32 = self.b;
        return @truncate((r * 299 + g * 587 + b * 114) / 1000);
    }

    pub fn blend(self: Color, other: Color) Color {
        // Alpha blending: result = src * src_alpha + dst * (1 - src_alpha)
        const src_a: u32 = other.a;
        const dst_a: u32 = 255 - src_a;

        return .{
            .r = @truncate((self.r * dst_a + other.r * src_a) / 255),
            .g = @truncate((self.g * dst_a + other.g * src_a) / 255),
            .b = @truncate((self.b * dst_a + other.b * src_a) / 255),
            .a = @truncate(@max(self.a, other.a)),
        };
    }
};

// ============================================================================
// Image Structure
// ============================================================================

pub const Image = struct {
    width: u32,
    height: u32,
    format: PixelFormat,
    pixels: []u8,
    palette: ?[]Color, // For indexed images
    allocator: std.mem.Allocator,

    // Animation data (for GIF, WebP, APNG)
    frames: ?[]Frame = null,
    loop_count: u32 = 0, // 0 = infinite

    const Self = @This();

    pub const Frame = struct {
        /// null retains the legacy full-canvas size. Explicit dimensions describe
        /// a tightly packed frame rectangle at x_offset/y_offset.
        width: ?u32 = null,
        height: ?u32 = null,
        pixels: []u8,
        delay_ms: u32,
        x_offset: u32 = 0,
        y_offset: u32 = 0,
        dispose_op: DisposeOp = .none,
        blend_op: BlendOp = .source,
    };

    pub const DisposeOp = enum {
        none,
        background,
        previous,
    };

    pub const BlendOp = enum {
        source,
        over,
    };

    // ========================================================================
    // Construction & Destruction
    // ========================================================================

    /// Default safety ceilings to prevent header-only OOM bombs on untrusted images.
    pub const DEFAULT_MAX_PIXELS: usize = 64 * 1024 * 1024; // 64 megapixels
    pub const DEFAULT_MAX_BYTES: usize = 256 * 1024 * 1024; // 256 MiB

    pub fn init(allocator: std.mem.Allocator, width: u32, height: u32, format: PixelFormat) !Self {
        return initWithLimits(allocator, width, height, format, DEFAULT_MAX_PIXELS, DEFAULT_MAX_BYTES);
    }

    pub fn initWithLimits(
        allocator: std.mem.Allocator,
        width: u32,
        height: u32,
        format: PixelFormat,
        max_pixels: usize,
        max_bytes: usize,
    ) !Self {
        const pixel_count = std.math.mul(usize, width, height) catch return error.ImageTooLarge;
        if (pixel_count > max_pixels) return error.ImageTooLarge;
        const size = std.math.mul(usize, pixel_count, format.bytesPerPixel()) catch return error.ImageTooLarge;
        if (size > max_bytes) return error.ImageTooLarge;
        const pixels = try allocator.alloc(u8, size);
        @memset(pixels, 0);

        return Self{
            .width = width,
            .height = height,
            .format = format,
            .pixels = pixels,
            .palette = null,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Self) void {
        self.allocator.free(self.pixels);
        if (self.palette) |pal| {
            self.allocator.free(pal);
        }
        if (self.frames) |frames| {
            for (frames) |frame| {
                self.allocator.free(frame.pixels);
            }
            self.allocator.free(frames);
        }
    }

    pub fn clone(self: *const Self) !Self {
        var result = self.*;
        result.pixels = try self.allocator.dupe(u8, self.pixels);
        errdefer self.allocator.free(result.pixels);
        result.palette = if (self.palette) |p| try self.allocator.dupe(Color, p) else null;
        errdefer if (result.palette) |p| self.allocator.free(p);
        result.frames = null;
        if (self.frames) |frames| {
            const copy = try self.allocator.alloc(Frame, frames.len);
            errdefer self.allocator.free(copy);
            var done: usize = 0;
            errdefer for (copy[0..done]) |frame| self.allocator.free(frame.pixels);
            for (frames, copy) |frame, *target| {
                target.* = frame;
                target.pixels = try self.allocator.dupe(u8, frame.pixels);
                done += 1;
            }
            result.frames = copy;
        }
        return result;
    }

    // ========================================================================
    // Loading & Saving
    // ========================================================================

    pub fn load(allocator: std.mem.Allocator, path: []const u8) !Self {
        return loadWithIo(allocator, std.Io.Threaded.global_single_threaded.io(), path);
    }

    pub fn loadWithIo(allocator: std.mem.Allocator, io_context: std.Io, path: []const u8) !Self {
        const data = try std.Io.Dir.cwd().readFileAlloc(
            io_context,
            path,
            allocator,
            .limited(1024 * 1024 * 256),
        );
        defer allocator.free(data);

        return loadFromMemory(allocator, data);
    }

    pub fn loadFromMemory(allocator: std.mem.Allocator, data: []const u8) !Self {
        const format = ImageFormat.fromMagicBytes(data);

        return switch (format) {
            .png => png.decode(allocator, data),
            .jpeg => jpeg.decode(allocator, data),
            .bmp => bmp.decode(allocator, data),
            .gif => gif.decode(allocator, data),
            .webp => webp.decode(allocator, data),
            .avif => avif.decode(allocator, data),
            .heic => heic.decode(allocator, data),
            .jp2 => jp2.decode(allocator, data),
            .tiff => tiff.decode(allocator, data),
            .svg => svg.decode(allocator, data),
            .ico => ico.decode(allocator, data),
            .tga => tga.decode(allocator, data),
            .ppm => ppm.decode(allocator, data),
            .qoi => qoi.decode(allocator, data),
            .hdr => hdr.decode(allocator, data),
            .dds => dds.decode(allocator, data),
            .psd => psd.decode(allocator, data),
            .exr => exr.decode(allocator, data),
            .jxl => jxl.decode(allocator, data),
            .flif => flif.decode(allocator, data),
            .raw => raw.decode(allocator, data),
            else => error.UnsupportedFormat,
        };
    }

    pub fn save(self: *const Self, path: []const u8) !void {
        return self.saveWithIo(std.Io.Threaded.global_single_threaded.io(), path);
    }

    pub fn saveWithIo(self: *const Self, io_context: std.Io, path: []const u8) !void {
        // Determine format from extension
        const ext = std.fs.path.extension(path);
        const format = ImageFormat.fromExtension(ext);

        try self.saveAsWithIo(io_context, path, format);
    }

    pub fn saveAs(self: *const Self, path: []const u8, format: ImageFormat) !void {
        return self.saveAsWithIo(std.Io.Threaded.global_single_threaded.io(), path, format);
    }

    pub fn saveAsWithIo(self: *const Self, io_context: std.Io, path: []const u8, format: ImageFormat) !void {
        const data = try self.encode(format);
        defer self.allocator.free(data);

        const file = try std.Io.Dir.cwd().createFile(io_context, path, .{});
        defer file.close(io_context);
        try file.writeStreamingAll(io_context, data);
    }

    pub fn encode(self: *const Self, format: ImageFormat) ![]u8 {
        return switch (format) {
            .png => png.encode(self.allocator, self),
            .jpeg => jpeg.encode(self.allocator, self),
            .bmp => bmp.encode(self.allocator, self),
            .gif => gif.encode(self.allocator, self),
            .webp => webp.encode(self.allocator, self),
            .avif => avif.encode(self.allocator, self),
            .heic => heic.encode(self.allocator, self),
            .jp2 => jp2.encode(self.allocator, self),
            .tiff => tiff.encode(self.allocator, self),
            .svg => svg.encode(self.allocator, self),
            .ico => ico.encode(self.allocator, self),
            .tga => tga.encode(self.allocator, self),
            .ppm => ppm.encodePPM(self.allocator, self),
            .qoi => qoi.encode(self.allocator, self),
            .hdr => hdr.encode(self.allocator, self),
            .dds => dds.encode(self.allocator, self),
            .psd => psd.encode(self.allocator, self),
            .exr => exr.encode(self.allocator, self),
            .jxl => jxl.encode(self.allocator, self),
            .flif => flif.encode(self.allocator, self),
            .raw => raw.encode(self.allocator, self),
            else => error.UnsupportedFormat,
        };
    }

    // ========================================================================
    // Pixel Access
    // ========================================================================

    pub fn getPixel(self: *const Self, x: u32, y: u32) ?Color {
        if (x >= self.width or y >= self.height) return null;

        const bpp = self.format.bytesPerPixel();
        const idx = (@as(usize, y) * @as(usize, self.width) + @as(usize, x)) * bpp;

        return switch (self.format) {
            .rgba8 => Color{
                .r = self.pixels[idx],
                .g = self.pixels[idx + 1],
                .b = self.pixels[idx + 2],
                .a = self.pixels[idx + 3],
            },
            .rgb8 => Color{
                .r = self.pixels[idx],
                .g = self.pixels[idx + 1],
                .b = self.pixels[idx + 2],
                .a = 255,
            },
            .grayscale8 => Color{
                .r = self.pixels[idx],
                .g = self.pixels[idx],
                .b = self.pixels[idx],
                .a = 255,
            },
            .indexed8 => {
                if (self.palette) |pal| {
                    const index = self.pixels[idx];
                    if (index < pal.len) {
                        return pal[index];
                    }
                }
                return null;
            },
            .rgb16, .rgba16, .grayscale16 => if (self.getPixel16(x, y)) |value| .{ .r = @intCast(value.r >> 8), .g = @intCast(value.g >> 8), .b = @intCast(value.b >> 8), .a = @intCast(value.a >> 8) } else null,
        };
    }

    pub fn setPixel(self: *Self, x: u32, y: u32, color: Color) void {
        if (x >= self.width or y >= self.height) return;

        const bpp = self.format.bytesPerPixel();
        const idx = (@as(usize, y) * @as(usize, self.width) + @as(usize, x)) * bpp;

        switch (self.format) {
            .rgba8 => {
                self.pixels[idx] = color.r;
                self.pixels[idx + 1] = color.g;
                self.pixels[idx + 2] = color.b;
                self.pixels[idx + 3] = color.a;
            },
            .rgb8 => {
                self.pixels[idx] = color.r;
                self.pixels[idx + 1] = color.g;
                self.pixels[idx + 2] = color.b;
            },
            .grayscale8 => {
                self.pixels[idx] = color.toGrayscale();
            },
            .grayscale16 => std.mem.writeInt(u16, self.pixels[idx..][0..2], @as(u16, color.toGrayscale()) * 257, .little),
            .rgb16, .rgba16 => self.setPixel16(x, y, .{ .r = @as(u16, color.r) * 257, .g = @as(u16, color.g) * 257, .b = @as(u16, color.b) * 257, .a = @as(u16, color.a) * 257 }),
            .indexed8 => {},
        }
    }
    pub fn getPixel16(self: *const Self, x: u32, y: u32) ?Color16 {
        if (x >= self.width or y >= self.height) return null;
        if (self.format != .rgb16 and self.format != .rgba16 and self.format != .grayscale16) {
            const value = self.getPixel(x, y) orelse return null;
            return .{ .r = @as(u16, value.r) * 257, .g = @as(u16, value.g) * 257, .b = @as(u16, value.b) * 257, .a = @as(u16, value.a) * 257 };
        }
        const view = @import("formats/raster_encoder.zig").fromImage(self) catch return null;
        const value = view.sample16(x, y);
        return .{ .r = value[0], .g = value[1], .b = value[2], .a = value[3] };
    }
    pub fn setPixel16(self: *Self, x: u32, y: u32, color: Color16) void {
        if (x >= self.width or y >= self.height) return;
        if (self.format != .rgb16 and self.format != .rgba16 and self.format != .grayscale16) {
            self.setPixel(x, y, .{ .r = @intCast(color.r >> 8), .g = @intCast(color.g >> 8), .b = @intCast(color.b >> 8), .a = @intCast(color.a >> 8) });
            return;
        }
        const view = @import("formats/raster_encoder.zig").fromImage(self) catch return;
        const at = @as(usize, y) * view.stride + @as(usize, x) * view.format.channels() * 2;
        if (view.format == .gray) {
            std.mem.writeInt(u16, self.pixels[at..][0..2], @intCast((@as(u32, color.r) * 299 + @as(u32, color.g) * 587 + @as(u32, color.b) * 114) / 1000), .little);
        } else {
            for ([_]u16{ color.r, color.g, color.b, color.a }, 0..) |value, ch| {
                if (ch < view.format.channels()) std.mem.writeInt(u16, self.pixels[at + ch * 2 ..][0..2], value, .little);
            }
        }
    }

    // ========================================================================
    // Format Conversion
    // ========================================================================

    fn checkedView(self: *const Self, pixels: []const u8, width: u32, height: u32) !@import("formats/pixel_view.zig").View {
        var source = self.*;
        source.width = width;
        source.height = height;
        source.pixels = @constCast(pixels);
        if (self.format != .indexed8) return @import("formats/raster_encoder.zig").fromImage(&source);
        const indexed = @import("formats/indexed_raster.zig");
        const view = try indexed.indexedView(pixels, width, height);
        try indexed.validateIndices(self, view);
        return view;
    }
    fn convertedPixels(self: *const Self, pixels: []const u8, width: u32, height: u32, target: PixelFormat) ![]u8 {
        const sample = @import("formats/pixel_view.zig");
        const source_view = try self.checkedView(pixels, width, height);
        const expanded = if (self.format == .indexed8) try @import("formats/indexed_raster.zig").expandIndices(self.allocator, self, source_view) else null;
        defer if (expanded) |view| self.allocator.free(view.data);
        const format: sample.Format = switch (target) {
            .rgb8, .rgb16 => .rgb,
            .rgba8, .rgba16 => .rgba,
            .grayscale8, .grayscale16 => .gray,
            .indexed8 => return error.UnsupportedFormat,
        };
        const bits: u8 = switch (target) {
            .rgb16, .rgba16, .grayscale16 => 16,
            else => 8,
        };
        const owned = try sample.Owned.copy(self.allocator, expanded orelse source_view, format, bits, .little);
        return @constCast(owned.view.data);
    }
    /// Transactional conversion, including frame rectangles. RGB/gray/RGBA8/16
    /// preserve source precision; indexed sources require a checked palette.
    /// Indexed destination quantization must be requested through a codec.
    pub fn toFormat(self: *Self, new_format: PixelFormat) !void {
        if (self.format == new_format) return;
        if (new_format == .indexed8) return error.UnsupportedFormat;
        // Validate every source before creating any replacement owner.
        _ = try self.checkedView(self.pixels, self.width, self.height);
        if (self.frames) |frames| for (frames) |frame| {
            _ = try self.checkedView(frame.pixels, frame.width orelse self.width, frame.height orelse self.height);
        };
        var result = self.*;
        result.format = new_format;
        result.pixels = try self.convertedPixels(self.pixels, self.width, self.height, new_format);
        errdefer self.allocator.free(result.pixels);
        result.palette = null;
        result.frames = null;
        if (self.frames) |frames| {
            const copy = try self.allocator.alloc(Frame, frames.len);
            errdefer self.allocator.free(copy);
            var done: usize = 0;
            errdefer for (copy[0..done]) |frame| self.allocator.free(frame.pixels);
            for (frames, copy) |frame, *out| {
                out.* = frame;
                out.pixels = try self.convertedPixels(frame.pixels, frame.width orelse self.width, frame.height orelse self.height, new_format);
                done += 1;
            }
            result.frames = copy;
        }
        self.deinit();
        self.* = result;
    }

    // ========================================================================
    // Image Information
    // ========================================================================

    pub fn byteSize(self: *const Self) usize {
        return self.pixels.len;
    }

    pub fn dimensions(self: *const Self) struct { width: u32, height: u32 } {
        return .{ .width = self.width, .height = self.height };
    }

    pub fn isAnimated(self: *const Self) bool {
        return self.frames != null and self.frames.?.len > 1;
    }

    pub fn frameCount(self: *const Self) usize {
        if (self.frames) |frames| {
            return frames.len;
        }
        return 1;
    }

    // ========================================================================
    // SIMD-Optimized Operations
    // ========================================================================

    /// Convert RGBA to BGRA in-place (useful for Windows/DirectX)
    pub fn toBgra(self: *Self) void {
        if (self.format != .rgba8) return;
        simd_ops.rgbaToBgra(self.pixels);
    }

    /// Convert to grayscale (RGBA format with R=G=B)
    pub fn toGrayscale(self: *Self) !void {
        if (self.format != .rgba8) return;

        const num_pixels = @as(usize, self.width) * @as(usize, self.height);
        const gray_temp = try self.allocator.alloc(u8, num_pixels);
        defer self.allocator.free(gray_temp);

        simd_ops.rgbaToGrayscale(self.pixels, gray_temp);

        // Write back as grayscale RGBA
        for (0..num_pixels) |i| {
            const g = gray_temp[i];
            self.pixels[i * 4 + 0] = g;
            self.pixels[i * 4 + 1] = g;
            self.pixels[i * 4 + 2] = g;
            // Alpha unchanged
        }
    }

    /// Adjust brightness (-255 to 255)
    pub fn adjustBrightness(self: *Self, adjustment: i16) void {
        if (self.format != .rgba8) return;
        simd_ops.adjustBrightness(self.pixels, adjustment);
    }

    /// Adjust contrast (0.0 = gray, 1.0 = unchanged, 2.0 = double)
    pub fn adjustContrast(self: *Self, factor: f32) void {
        if (self.format != .rgba8) return;
        simd_ops.adjustContrast(self.pixels, factor);
    }

    /// Apply gamma correction
    pub fn adjustGamma(self: *Self, gamma: f32) void {
        if (self.format != .rgba8) return;
        simd_ops.adjustGamma(self.pixels, gamma);
    }

    /// Invert colors
    pub fn invert(self: *Self) void {
        if (self.format != .rgba8) return;
        simd_ops.invertColors(self.pixels);
    }

    /// Premultiply alpha
    pub fn premultiplyAlpha(self: *Self) void {
        if (self.format != .rgba8) return;
        simd_ops.premultiplyAlpha(self.pixels);
    }

    /// Unpremultiply alpha
    pub fn unpremultiplyAlpha(self: *Self) void {
        if (self.format != .rgba8) return;
        simd_ops.unpremultiplyAlpha(self.pixels);
    }

    /// Apply 3x3 convolution kernel (blur, sharpen, edge detect, etc.)
    pub fn convolve(self: *Self, kernel: simd_ops.Kernel3x3) !void {
        if (self.format != .rgba8) return;
        if (self.width < 3 or self.height < 3) return;

        const temp = try self.allocator.alloc(u8, self.pixels.len);
        defer self.allocator.free(temp);

        @memcpy(temp, self.pixels);
        simd_ops.convolve3x3(temp, self.pixels, self.width, self.height, kernel);
    }

    /// Apply Gaussian blur
    pub fn blur(self: *Self) !void {
        return self.convolve(simd_ops.kernels.gaussian_blur);
    }

    /// Apply sharpening
    pub fn sharpen(self: *Self) !void {
        return self.convolve(simd_ops.kernels.sharpen);
    }

    /// Apply edge detection
    pub fn edgeDetect(self: *Self) !void {
        return self.convolve(simd_ops.kernels.edge_detect);
    }

    /// Apply emboss effect
    pub fn emboss(self: *Self) !void {
        return self.convolve(simd_ops.kernels.emboss);
    }

    /// Transactional native-precision resize. Invalid/animated input explicitly
    /// rejects; failures retain all original owners.
    pub fn resizeNearest(self: *Self, new_width: u32, new_height: u32) !void {
        const result = try resize_ops.resize(self, new_width, new_height, .nearest);
        self.deinit();
        self.* = result;
    }
    pub fn resizeBilinear(self: *Self, new_width: u32, new_height: u32) !void {
        const result = try resize_ops.resize(self, new_width, new_height, .bilinear);
        self.deinit();
        self.* = result;
    }

    /// Apply histogram equalization for contrast enhancement
    pub fn equalizeHistogram(self: *Self) void {
        if (self.format != .rgba8) return;
        simd_ops.equalizeHistogram(self.pixels);
    }

    /// Get color histogram
    pub fn histogram(self: *const Self) struct { r: [256]u32, g: [256]u32, b: [256]u32 } {
        if (self.format != .rgba8) {
            return .{ .r = @splat(0), .g = @splat(0), .b = @splat(0) };
        }
        return simd_ops.computeHistogram(self.pixels);
    }

    /// Fill a rectangular region with a color
    pub fn fillRect(self: *Self, x: u32, y: u32, w: u32, h: u32, color: Color) void {
        if (self.format != .rgba8) return;
        if (x >= self.width or y >= self.height) return;

        const actual_w = @min(w, self.width - x);
        const actual_h = @min(h, self.height - y);
        const stride = self.width * 4;

        simd_ops.fillRect(self.pixels, stride, x, y, actual_w, actual_h, .{ color.r, color.g, color.b, color.a });
    }

    /// Copy a region from another image
    pub fn copyFrom(self: *Self, src: *const Self, src_x: u32, src_y: u32, dst_x: u32, dst_y: u32, w: u32, h: u32) void {
        if (self.format != .rgba8 or src.format != .rgba8) return;
        if (src_x >= src.width or src_y >= src.height) return;
        if (dst_x >= self.width or dst_y >= self.height) return;

        const actual_w = @min(w, @min(src.width - src_x, self.width - dst_x));
        const actual_h = @min(h, @min(src.height - src_y, self.height - dst_y));

        simd_ops.copyRect(
            src.pixels,
            src.width * 4,
            src_x,
            src_y,
            self.pixels,
            self.width * 4,
            dst_x,
            dst_y,
            actual_w,
            actual_h,
        );
    }
};

// ============================================================================
// Errors
// ============================================================================

pub const ImageError = error{
    InvalidFormat,
    UnsupportedFormat,
    CorruptData,
    OutOfMemory,
    InvalidDimensions,
    DecompressionFailed,
    CompressionFailed,
    InvalidColorType,
    InvalidBitDepth,
    InvalidHeader,
    TruncatedData,
};

// ============================================================================
// Re-exports
// ============================================================================

pub const Png = png;
pub const ApngEncoder = png.AnimationEncoder;
pub const ApngCompositor = @import("apng_compositor.zig");
pub const PixelComposite = @import("formats/pixel_composite.zig");
pub const Jpeg = jpeg;
pub const Bmp = bmp;
pub const Gif = gif;
pub const Webp = webp;
pub const Avif = avif;
pub const Heic = heic;
pub const Jp2 = jp2;
pub const Tiff = tiff;
pub const Svg = svg;
pub const Ico = ico;
pub const Tga = tga;
pub const Ppm = ppm;
pub const Qoi = qoi;
pub const Hdr = hdr;
pub const Dds = dds;
pub const Psd = psd;
pub const Exr = exr;
pub const Jxl = jxl;
pub const Flif = flif;
pub const Raw = raw;

// Metadata exports
pub const Exif = exif_metadata;
pub const Tuning = @import("metadata/tuning.zig");
pub const Icc = icc_metadata;
pub const IccEmbedding = @import("metadata_embed.zig");
pub const MetadataEmbedding = @import("metadata_embed.zig");
pub const Xmp = xmp_metadata;
pub const Iptc = iptc_metadata;

// SIMD operations exports
pub const Simd = simd_ops;

// Streaming and parallel processing exports
pub const Streaming = streaming_ops;
pub const Parallel = parallel_ops;

// Re-export common streaming types
pub const Tile = streaming_ops.Tile;
pub const TileIterator = streaming_ops.TileIterator;
pub const Scanline = streaming_ops.Scanline;
pub const ScanlineIterator = streaming_ops.ScanlineIterator;
pub const StreamingReader = streaming_ops.StreamingReader;
pub const StreamingWriter = streaming_ops.StreamingWriter;
pub const MappedImage = streaming_ops.MappedImage;
pub const ProgressiveLoader = streaming_ops.ProgressiveLoader;

// Operations exports
pub const Resize = resize_ops;
pub const Crop = crop_ops;
pub const Transform = transform_ops;
pub const ColorOps = color_ops;
pub const Filter = filter_ops;

// Re-export common types from ops modules
pub const ResizeAlgorithm = resize_ops.ResizeAlgorithm;
pub const FitMode = resize_ops.FitMode;
pub const Region = crop_ops.Region;
pub const ExtendOptions = crop_ops.ExtendOptions;
pub const TrimOptions = crop_ops.TrimOptions;
pub const CropBlendMode = crop_ops.BlendMode;
pub const RotateMode = transform_ops.RotateMode;
pub const AffineMatrix = transform_ops.AffineMatrix;
pub const HSL = color_ops.HSL;
pub const HSV = color_ops.HSV;
pub const Kernel = filter_ops.Kernel;

// Drawing and effects exports
pub const Draw = draw_ops;
pub const Blend = blend_ops;
pub const Compare = compare_ops;
pub const Watermark = watermark_ops;
pub const Dither = dither_ops;

// Re-export common types from drawing/effects modules
pub const BlendMode = blend_ops.BlendMode;
pub const PorterDuff = blend_ops.PorterDuff;
pub const WatermarkPosition = watermark_ops.Position;
pub const WatermarkConfig = watermark_ops.WatermarkConfig;
pub const TextWatermarkConfig = watermark_ops.TextWatermarkConfig;
pub const DitherAlgorithm = dither_ops.Algorithm;
pub const DitherConfig = dither_ops.DitherConfig;
pub const Palettes = dither_ops.Palettes;

// Advanced module exports
pub const Analysis = analysis_ops;
pub const Filters = filters_ops;
pub const ColorSpace = colorspace_ops;
pub const Compose = compose_ops;
pub const Text = text_ops;
pub const Utils = utils_ops;
pub const FormatUtils = format_utils_ops;

// Re-export common types from analysis module
pub const ImageStats = analysis_ops.ImageStats;
pub const ChannelStats = analysis_ops.ChannelStats;
pub const DominantColor = analysis_ops.DominantColor;
pub const ColorCluster = analysis_ops.ColorCluster;
pub const BlurResult = analysis_ops.BlurResult;
pub const Feature = analysis_ops.Feature;
pub const BoundingBox = analysis_ops.BoundingBox;

// Re-export common types from filters module
pub const StructuringElement = filters_ops.StructuringElement;
pub const UnsharpMaskParams = filters_ops.UnsharpMaskParams;
pub const VignetteParams = filters_ops.VignetteParams;
pub const LensDistortionParams = filters_ops.LensDistortionParams;
pub const ChromaticAberrationParams = filters_ops.ChromaticAberrationParams;

// Re-export common types from colorspace module
pub const ColorSpaceType = colorspace_ops.ColorSpace;
pub const CMYK = colorspace_ops.CMYK;
pub const XYZ = colorspace_ops.XYZ;
pub const LAB = colorspace_ops.LAB;
pub const LCH = colorspace_ops.LCH;
pub const LUT3D = colorspace_ops.LUT3D;
pub const LUT1D = colorspace_ops.LUT1D;
pub const ColorGrade = colorspace_ops.ColorGrade;

// Re-export common types from compose module
pub const Layer = compose_ops.Layer;
pub const Mask = compose_ops.Mask;
pub const Composition = compose_ops.Composition;
pub const ClippingPath = compose_ops.ClippingPath;
pub const SmartObject = compose_ops.SmartObject;
pub const AdjustmentLayer = compose_ops.AdjustmentLayer;
pub const Shapes = compose_ops.Shapes;

// Re-export common types from text module
pub const Font = text_ops.Font;
pub const TextOptions = text_ops.TextOptions;
pub const TextAlign = text_ops.TextAlign;
pub const TextMetrics = text_ops.TextMetrics;

// Re-export common types from utils module
pub const DiffMode = utils_ops.DiffMode;
pub const DiffOptions = utils_ops.DiffOptions;
pub const BatchOperation = utils_ops.BatchOperation;
pub const BatchOptions = utils_ops.BatchOptions;
pub const BatchResult = utils_ops.BatchResult;
pub const ImagePool = utils_ops.ImagePool;
pub const PooledImage = utils_ops.PooledImage;
pub const ProgressCallback = utils_ops.ProgressCallback;
pub const OperationContext = utils_ops.OperationContext;

// Re-export common types from format_utils module
pub const Orientation = format_utils_ops.Orientation;
pub const AnimationTimeline = format_utils_ops.AnimationTimeline;
pub const AnimationFrame = format_utils_ops.AnimationFrame;
pub const MultiPageDocument = format_utils_ops.MultiPageDocument;
pub const ICCConversionOptions = format_utils_ops.ICCConversionOptions;
pub const RenderingIntent = format_utils_ops.RenderingIntent;

// New advanced module exports
pub const GPU = gpu_ops;
pub const Effects = effects_ops;
pub const Selection = selection_ops;
pub const Curves = curves_ops;
pub const RawProcessing = raw_processing;
pub const HDR = hdr_processing;
pub const History = history_ops;
pub const Sprite = sprite_ops;

// Re-export common types from GPU module
pub const GPUBackend = gpu_ops.Backend;
pub const GPUContext = gpu_ops.GPUContext;
pub const GPUBuffer = gpu_ops.GPUBuffer;
pub const GPUImage = gpu_ops.GPUImage;
pub const ComputeKernel = gpu_ops.ComputeKernel;
pub const GPUOps = gpu_ops.GPUOps;
pub const HardwareDecode = gpu_ops.HardwareDecode;

// Re-export common types from Effects module
pub const NoiseType = effects_ops.NoiseType;
pub const NoiseOptions = effects_ops.NoiseOptions;
pub const GradientType = effects_ops.GradientType;
pub const GradientStop = effects_ops.GradientStop;
pub const GradientOptions = effects_ops.GradientOptions;
pub const PatternType = effects_ops.PatternType;
pub const PatternOptions = effects_ops.PatternOptions;
pub const ShadowOptions = effects_ops.ShadowOptions;
pub const GlowOptions = effects_ops.GlowOptions;
pub const BevelType = effects_ops.BevelType;
pub const BevelOptions = effects_ops.BevelOptions;
pub const PerspectiveCorners = effects_ops.PerspectiveCorners;
pub const Transform3D = effects_ops.Transform3D;
pub const StrokeOptions = effects_ops.StrokeOptions;

// Re-export common types from Selection module
pub const SelectionMask = selection_ops.Selection;
pub const SelectionOp = selection_ops.SelectionOp;
pub const MagicWandOptions = selection_ops.MagicWandOptions;
pub const ColorRangeOptions = selection_ops.ColorRangeOptions;
pub const LassoPoint = selection_ops.LassoPoint;

// Re-export common types from Curves module
pub const Histogram = curves_ops.Histogram;
pub const Curve = curves_ops.Curve;
pub const CurvePoint = curves_ops.CurvePoint;
pub const CurvePreset = curves_ops.CurvePreset;
pub const CurvesAdjustment = curves_ops.CurvesAdjustment;
pub const LevelsAdjustment = curves_ops.LevelsAdjustment;
pub const ChannelMixer = curves_ops.ChannelMixer;
pub const ChannelMixerPreset = curves_ops.ChannelMixerPreset;
pub const SelectiveColor = curves_ops.SelectiveColor;
pub const ColorBalance = curves_ops.ColorBalance;
pub const HueSaturation = curves_ops.HueSaturation;
pub const ExposureAdjustment = curves_ops.ExposureAdjustment;

// Re-export common types from RAW processing module
pub const BayerPattern = raw_processing.BayerPattern;
pub const RawImage = raw_processing.RawImage;
pub const DemosaicAlgorithm = raw_processing.DemosaicAlgorithm;
pub const WhiteBalanceMethod = raw_processing.WhiteBalanceMethod;
pub const HighlightRecoveryMethod = raw_processing.HighlightRecoveryMethod;
pub const RawNoiseReductionOptions = raw_processing.RawNoiseReductionOptions;

// Re-export common types from HDR module
pub const HDRImage = hdr_processing.HDRImage;
pub const ToneMapOperator = hdr_processing.ToneMapOperator;
pub const ToneMapOptions = hdr_processing.ToneMapOptions;
pub const BracketedImage = hdr_processing.BracketedImage;
pub const HDRMergeMethod = hdr_processing.HDRMergeMethod;
pub const HDRToSDROptions = hdr_processing.HDRToSDROptions;

// Re-export common types from History module
pub const HistoryState = history_ops.HistoryState;
pub const HistoryManager = history_ops.HistoryManager;
pub const Snapshot = history_ops.Snapshot;
pub const SnapshotManager = history_ops.SnapshotManager;
pub const EditOperation = history_ops.EditOperation;
pub const EditStack = history_ops.EditStack;

// Re-export common types from Sprite module
pub const SpriteData = sprite_ops.Sprite;
pub const AtlasOptions = sprite_ops.AtlasOptions;
pub const PackingAlgorithm = sprite_ops.PackingAlgorithm;
pub const AtlasRect = sprite_ops.AtlasRect;
pub const TextureAtlas = sprite_ops.TextureAtlas;
pub const NineSlice = sprite_ops.NineSlice;
pub const SpriteAnimation = sprite_ops.SpriteAnimation;

// Latest advanced module exports
pub const Vector = vector_ops;
pub const OCR = ocr_ops;
pub const Barcode = barcode_ops;
pub const Forensics = forensics_ops;
pub const Steganography = steganography_ops;
pub const Morphing = morphing_ops;
pub const Panorama = panorama_ops;
pub const FocusStack = focus_stack_ops;
pub const ColorBlindness = color_blindness_ops;
pub const PrintPrep = print_prep_ops;

// Re-export common types from Vector module
pub const Point2D = vector_ops.Point;
pub const BezierCurve = vector_ops.BezierCurve;
pub const Path = vector_ops.Path;
pub const StrokeStyle = vector_ops.StrokeStyle;
pub const FillStyle = vector_ops.FillStyle;
pub const LineCap = vector_ops.LineCap;
pub const LineJoin = vector_ops.LineJoin;
pub const VectorGradient = vector_ops.Gradient;

// Re-export common types from OCR module
pub const TextRegion = ocr_ops.TextRegion;
pub const TextDetectionOptions = ocr_ops.TextDetectionOptions;
pub const Line = ocr_ops.Line;

// Re-export common types from Barcode module
pub const QRCode = barcode_ops.QRCode;
pub const ErrorCorrection = barcode_ops.ErrorCorrection;
pub const BarcodeType = barcode_ops.BarcodeType;

// Re-export common types from Forensics module
pub const ELAResult = forensics_ops.ELAResult;
pub const ELAOptions = forensics_ops.ELAOptions;
pub const SuspiciousRegion = forensics_ops.SuspiciousRegion;
pub const CopyMoveResult = forensics_ops.CopyMoveResult;
pub const CopyMoveOptions = forensics_ops.CopyMoveOptions;
pub const MatchedRegion = forensics_ops.MatchedRegion;
pub const JPEGArtifactResult = forensics_ops.JPEGArtifactResult;
pub const BlockArtifact = forensics_ops.BlockArtifact;

// Re-export common types from Steganography module
pub const LSBOptions = steganography_ops.LSBOptions;
pub const WatermarkResult = steganography_ops.WatermarkResult;
pub const WatermarkLocation = steganography_ops.WatermarkLocation;
pub const WatermarkDetectionOptions = steganography_ops.WatermarkDetectionOptions;
pub const EmbeddingStrength = steganography_ops.EmbeddingStrength;

// Re-export common types from Morphing module
pub const Point2DMorph = morphing_ops.Point2D;
pub const ControlPoint = morphing_ops.ControlPoint;
pub const WarpMesh = morphing_ops.WarpMesh;
pub const WarpOptions = morphing_ops.WarpOptions;
pub const MorphOptions = morphing_ops.MorphOptions;
pub const MorphSequence = morphing_ops.MorphSequence;
pub const RBFWarp = morphing_ops.RBFWarp;

// Re-export common types from Panorama module
pub const PanoramaFeature = panorama_ops.Feature;
pub const FeatureMatch = panorama_ops.FeatureMatch;
pub const FeatureDetectionOptions = panorama_ops.FeatureDetectionOptions;
pub const Homography = panorama_ops.Homography;
pub const RANSACOptions = panorama_ops.RANSACOptions;
pub const StitchOptions = panorama_ops.StitchOptions;
pub const PanoramaResult = panorama_ops.PanoramaResult;

// Re-export common types from FocusStack module
pub const FocusStackOptions = focus_stack_ops.FocusStackOptions;
pub const FocusStackResult = focus_stack_ops.FocusStackResult;
pub const FocusQuality = focus_stack_ops.FocusQuality;

// Re-export common types from ColorBlindness module
pub const ColorBlindnessType = color_blindness_ops.ColorBlindnessType;
pub const SimulationOptions = color_blindness_ops.SimulationOptions;
pub const AccessibilityReport = color_blindness_ops.AccessibilityReport;
pub const ColorPair = color_blindness_ops.ColorPair;
pub const SimulationSet = color_blindness_ops.SimulationSet;

// Re-export common types from PrintPrep module
pub const CMYKColor = print_prep_ops.CMYK;
pub const SeparationPlates = print_prep_ops.SeparationPlates;
pub const SeparationOptions = print_prep_ops.SeparationOptions;
pub const PrintMarks = print_prep_ops.PrintMarks;
pub const PrintDimensions = print_prep_ops.PrintDimensions;
pub const PrintReadyImage = print_prep_ops.PrintReadyImage;
pub const Resolution = print_prep_ops.Resolution;
pub const ResolutionCheck = print_prep_ops.ResolutionCheck;
pub const TrappingOptions = print_prep_ops.TrappingOptions;

// ============================================================================
// Tests
// ============================================================================

test {
    std.testing.refAllDecls(panorama_ops);
}

test "Image creation" {
    var img = try Image.init(std.testing.allocator, 100, 100, .rgba8);
    defer img.deinit();

    try std.testing.expectEqual(@as(u32, 100), img.width);
    try std.testing.expectEqual(@as(u32, 100), img.height);
    try std.testing.expectEqual(PixelFormat.rgba8, img.format);
}

test "Pixel get/set" {
    var img = try Image.init(std.testing.allocator, 10, 10, .rgba8);
    defer img.deinit();

    img.setPixel(5, 5, Color.RED);
    const pixel = img.getPixel(5, 5);

    try std.testing.expect(pixel != null);
    try std.testing.expectEqual(@as(u8, 255), pixel.?.r);
    try std.testing.expectEqual(@as(u8, 0), pixel.?.g);
    try std.testing.expectEqual(@as(u8, 0), pixel.?.b);
}

test "Color grayscale conversion" {
    const red = Color.RED;
    const gray = red.toGrayscale();
    // Red has luma ~76 (299/1000 * 255)
    try std.testing.expect(gray > 70 and gray < 80);
}

test "Format detection from magic bytes" {
    const png_magic = [_]u8{ 0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A };
    try std.testing.expectEqual(ImageFormat.png, ImageFormat.fromMagicBytes(&png_magic));

    const jpeg_magic = [_]u8{ 0xFF, 0xD8, 0xFF, 0xE0 };
    try std.testing.expectEqual(ImageFormat.jpeg, ImageFormat.fromMagicBytes(&jpeg_magic));

    const bmp_magic = [_]u8{ 'B', 'M', 0, 0 };
    try std.testing.expectEqual(ImageFormat.bmp, ImageFormat.fromMagicBytes(&bmp_magic));
}

test "Image file APIs use caller-provided I/O" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    const path = try std.fs.path.join(allocator, &.{ root, "roundtrip.qoi" });
    defer allocator.free(path);

    var source = try Image.init(allocator, 2, 1, .rgba8);
    defer source.deinit();
    source.setPixel(0, 0, Color.RED);
    source.setPixel(1, 0, Color.BLUE);
    try source.saveAsWithIo(std.testing.io, path, .qoi);

    var decoded = try Image.loadWithIo(allocator, std.testing.io, path);
    defer decoded.deinit();
    try std.testing.expectEqual(source.width, decoded.width);
    try std.testing.expectEqual(source.height, decoded.height);
    try std.testing.expectEqualSlices(u8, source.pixels, decoded.pixels);

    try std.testing.expectError(
        error.ImageTooLarge,
        Image.init(allocator, std.math.maxInt(u32), std.math.maxInt(u32), .rgba8),
    );
}

/// Checked borrowed straight-alpha RGBA8 rows and compact copying.
pub const RgbaView = @import("ops/rgba_view.zig").View;

/// Checked integer display fitting and independent image/overlay UV maps.
pub const ViewportPlan = @import("ops/viewport.zig").Plan;

/// Checked RGB/BGR16 word views with explicit endianness and RGB8 reduction.
pub const Rgb16View = @import("ops/rgb16_view.zig").View;

test "public RGB16 view retains words and explicitly reduces high bytes" {
    const bytes = [_]u8{ 0x34, 0x12, 1, 0x80, 0xff, 0xfe };
    const view = try Rgb16View.init(&bytes, 1, 1, 6, .rgb, .little);
    try std.testing.expectEqual([3]u16{ 0x1234, 0x8001, 0xfeff }, view.sample(0, 0));
    var rgb: [3]u8 = undefined;
    try view.toRgb8(&rgb, 3);
    try std.testing.expectEqualSlices(u8, &.{ 0x12, 0x80, 0xfe }, &rgb);
}
/// Checked borrowed Bayer/mono CSI-2 and driver-standard PiSP COMP1 sensor data.
pub const SensorRaw = @import("ops/sensor_raw.zig");
pub const GifEncoder = @import("formats/gif_encoder.zig");
pub const PixelView = @import("formats/pixel_view.zig");
pub const PixelResample = @import("formats/pixel_resample.zig");

test "image resizing exposes the checked shared native precision resampler" {
    var source = try Image.init(std.testing.allocator, 2, 1, .grayscale16);
    defer source.deinit();
    source.setPixel16(0, 0, .{ .r = 12345, .g = 12345, .b = 12345 });
    source.setPixel16(1, 0, .{ .r = 54321, .g = 54321, .b = 54321 });
    var resized = try Resize.resize(&source, 1, 1, .bilinear);
    defer resized.deinit();
    try std.testing.expectEqual(@as(u16, 33333), resized.getPixel16(0, 0).?.r);
    try std.testing.expectEqual(@as(u32, 2), source.width);
}
test "public sensor raw view exposes owned output without sample scaling" {
    const bytes = [_]u8{ 1, 2, 255 };
    const view = try SensorRaw.View.init(&bytes, 3, 1, 3, try SensorRaw.Format.parse("R8"));
    var out: [6]u8 = undefined;
    try view.copy16(&out, 6);
    try std.testing.expectEqualSlices(u8, &.{ 1, 0, 2, 0, 255, 0 }, &out);
}

test "image conversion retains sixteen-bit samples alpha and frame controls and clone has independent owners" {
    const a = std.testing.allocator;
    var img = try Image.init(a, 2, 1, .rgba16);
    defer img.deinit();
    img.setPixel16(0, 0, .{ .r = 0x1234, .g = 0x8001, .b = 0xfedc, .a = 0x4567 });
    img.setPixel(1, 0, Color.GREEN);
    try std.testing.expectEqual(Color16{ .r = 0x1234, .g = 0x8001, .b = 0xfedc, .a = 0x4567 }, img.getPixel16(0, 0).?);
    try std.testing.expectEqual(Color{ .r = 0x12, .g = 0x80, .b = 0xfe, .a = 0x45 }, img.getPixel(0, 0).?);
    const frames = try a.alloc(Image.Frame, 1);
    frames[0] = .{ .pixels = &.{}, .width = 1, .height = 1, .x_offset = 1, .delay_ms = 70, .dispose_op = .previous, .blend_op = .over };
    img.frames = frames;
    frames[0].pixels = try a.dupe(u8, img.pixels[0..8]);
    img.loop_count = 3;
    var copy = try img.clone();
    defer copy.deinit();
    try std.testing.expectEqual(@as(u32, 3), copy.loop_count);
    try std.testing.expect(copy.pixels.ptr != img.pixels.ptr);
    try std.testing.expect(copy.frames.?.ptr != frames.ptr);
    try std.testing.expect(copy.frames.?[0].pixels.ptr != frames[0].pixels.ptr);
    try copy.toFormat(.rgb16);
    try std.testing.expectEqualSlices(u8, img.pixels[0..6], copy.pixels[0..6]);
    try std.testing.expectEqualSlices(u8, img.pixels[0..6], copy.frames.?[0].pixels);
    try std.testing.expectEqual(@as(u32, 70), copy.frames.?[0].delay_ms);
    try std.testing.expectEqual(Image.DisposeOp.previous, copy.frames.?[0].dispose_op);
    try std.testing.expectEqual(Image.BlendOp.over, copy.frames.?[0].blend_op);
    try copy.toFormat(.rgba8);
    try std.testing.expectEqualSlices(u8, &.{ 0x12, 0x80, 0xfe, 255, 0, 255, 0, 255 }, copy.pixels);
    try std.testing.expectEqualSlices(u8, &.{ 0x12, 0x80, 0xfe, 255 }, copy.frames.?[0].pixels);
    try std.testing.expectEqual(@as(usize, 8), img.frames.?[0].pixels.len);
}
fn cloneConversionFailures(a: std.mem.Allocator) !void {
    var img = try Image.init(a, 2, 1, .indexed8);
    defer img.deinit();
    img.palette = try a.dupe(Color, &.{ Color.RED, .{ .r = 2, .g = 3, .b = 4, .a = 128 } });
    img.pixels[1] = 1;
    const frames = try a.alloc(Image.Frame, 1);
    frames[0] = .{ .pixels = &.{}, .delay_ms = 10 };
    img.frames = frames;
    frames[0].pixels = try a.dupe(u8, &.{ 1, 0 });
    var copy = try img.clone();
    defer copy.deinit();
    const previous = copy.pixels.ptr;
    const palette = copy.palette.?.ptr;
    const frame = copy.frames.?[0].pixels.ptr;
    copy.toFormat(.rgba16) catch |err| {
        try std.testing.expect(copy.pixels.ptr == previous and copy.palette.?.ptr == palette and copy.frames.?[0].pixels.ptr == frame);
        try std.testing.expectEqual(PixelFormat.indexed8, copy.format);
        try std.testing.expectEqualSlices(u8, &.{ 0, 1 }, copy.pixels);
        return err;
    };
    try std.testing.expect(copy.palette == null);
    try std.testing.expectEqualSlices(u8, &.{ 255, 255, 0, 0, 0, 0, 255, 255, 2, 2, 3, 3, 4, 4, 128, 128 }, copy.pixels);
}
test "image clone and multi-frame indexed conversion unwind all allocations without replacing partial owners" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, cloneConversionFailures, .{});
}
test "image conversion validates every frame before allocating and rejects unsupported destinations" {
    const a = std.testing.allocator;
    var img = try Image.init(a, 1, 1, .rgb8);
    defer img.deinit();
    const address = img.pixels.ptr;
    try std.testing.expectError(error.UnsupportedFormat, img.toFormat(.indexed8));
    const frames = try a.alloc(Image.Frame, 1);
    frames[0] = .{ .pixels = &.{}, .delay_ms = 10 };
    img.frames = frames;
    img.allocator = std.testing.failing_allocator;
    try std.testing.expectError(error.BufferTooSmall, img.toFormat(.rgb16));
    img.allocator = a;
    try std.testing.expect(img.pixels.ptr == address);
    try std.testing.expectEqual(PixelFormat.rgb8, img.format);
}
