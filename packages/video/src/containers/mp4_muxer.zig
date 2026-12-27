// Home Video Library - MP4 Muxer
// Write MP4/MOV files (ISO Base Media File Format)

const std = @import("std");
const types = @import("../core/types.zig");
const frame = @import("../core/frame.zig");
const err = @import("../core/error.zig");
const target = @import("../io/target.zig");
const mp4 = @import("mp4.zig");

pub const VideoError = err.VideoError;
pub const VideoFrame = frame.VideoFrame;
pub const AudioFrame = frame.AudioFrame;
pub const Target = target.Target;
pub const BufferTarget = target.BufferTarget;
pub const BoxType = mp4.BoxType;

// ============================================================================
// Sample Entry for muxing
// ============================================================================

pub const Sample = struct {
    data: []const u8,
    duration: u32, // In timescale units
    pts: i64, // Presentation timestamp
    dts: i64, // Decode timestamp
    is_keyframe: bool,
    composition_offset: i32, // PTS - DTS
};

// ============================================================================
// Track Configuration
// ============================================================================

pub const VideoTrackConfig = struct {
    width: u16,
    height: u16,
    codec: types.VideoCodec,
    timescale: u32 = 90000, // Default video timescale
    codec_config: ?[]const u8 = null, // avcC, hvcC, etc.
};

pub const AudioTrackConfig = struct {
    sample_rate: u32,
    channels: u8,
    bits_per_sample: u16 = 16,
    codec: types.AudioCodec,
    timescale: u32 = 0, // 0 = use sample_rate
    codec_config: ?[]const u8 = null, // esds, dOps, etc.
};

const TrackConfig = union(enum) {
    video: VideoTrackConfig,
    audio: AudioTrackConfig,

    pub fn timescale(self: TrackConfig) u32 {
        return switch (self) {
            .video => |video| video.timescale,
            .audio => |audio| if (audio.timescale != 0) audio.timescale else audio.sample_rate,
        };
    }
};

// ============================================================================
// MP4 Muxer
// ============================================================================

pub const Mp4Muxer = struct {
    allocator: std.mem.Allocator,
    buffer: std.ArrayList(u8),

    // Track data
    tracks: std.ArrayList(TrackData),

    // Configuration
    brand: [4]u8 = "isom".*,
    minor_version: u32 = 512,
    compatible_brands: std.ArrayList([4]u8),

    // State
    mdat_start: usize = 0,
    mdat_size: u64 = 0,

    const Self = @This();

    const TrackData = struct {
        config: TrackConfig,
        samples: std.ArrayList(SampleInfo),
        chunk_offsets: std.ArrayList(u64),
        chunk_sample_counts: std.ArrayList(u32),
        current_chunk_samples: u32,
        current_chunk_offset: u64,
        duration: u64,

        const SampleInfo = struct {
            size: u32,
            duration: u32,
            composition_offset: i32,
            is_keyframe: bool,
        };
    };

    pub fn init(allocator: std.mem.Allocator) Self {
        return Self{
            .allocator = allocator,
            .buffer = .empty,
            .tracks = .empty,
            .compatible_brands = .empty,
        };
    }

    pub fn deinit(self: *Self) void {
        self.buffer.deinit(self.allocator);
        for (self.tracks.items) |*track| {
            track.samples.deinit(self.allocator);
            track.chunk_offsets.deinit(self.allocator);
            track.chunk_sample_counts.deinit(self.allocator);
        }
        self.tracks.deinit(self.allocator);
        self.compatible_brands.deinit(self.allocator);
    }

    /// Add a video track
    pub fn addVideoTrack(self: *Self, config: VideoTrackConfig) !u32 {
        if (config.timescale == 0) return VideoError.InvalidConfiguration;
        const track_id: u32 = @intCast(self.tracks.items.len + 1);

        try self.tracks.append(self.allocator, .{
            .config = .{ .video = config },
            .samples = .empty,
            .chunk_offsets = .empty,
            .chunk_sample_counts = .empty,
            .current_chunk_samples = 0,
            .current_chunk_offset = 0,
            .duration = 0,
        });

        return track_id;
    }

    /// Add an audio track
    pub fn addAudioTrack(self: *Self, config: AudioTrackConfig) !u32 {
        if (config.sample_rate == 0) return VideoError.InvalidConfiguration;
        const track_id: u32 = @intCast(self.tracks.items.len + 1);

        try self.tracks.append(self.allocator, .{
            .config = .{ .audio = config },
            .samples = .empty,
            .chunk_offsets = .empty,
            .chunk_sample_counts = .empty,
            .current_chunk_samples = 0,
            .current_chunk_offset = 0,
            .duration = 0,
        });

        return track_id;
    }

    /// Write a sample to a track
    pub fn writeSample(self: *Self, track_id: u32, sample: Sample) !void {
        if (track_id == 0 or track_id > self.tracks.items.len) {
            return VideoError.InvalidStreamIndex;
        }

        var track = &self.tracks.items[track_id - 1];

        // Start new chunk if needed (every 10 samples or on keyframe)
        if (track.current_chunk_samples == 0 or
            (sample.is_keyframe and track.current_chunk_samples > 0) or
            track.current_chunk_samples >= 10)
        {
            if (track.current_chunk_samples > 0) {
                try track.chunk_offsets.ensureUnusedCapacity(self.allocator, 1);
                try track.chunk_sample_counts.ensureUnusedCapacity(self.allocator, 1);
                track.chunk_offsets.appendAssumeCapacity(track.current_chunk_offset);
                track.chunk_sample_counts.appendAssumeCapacity(track.current_chunk_samples);
            }
            track.current_chunk_offset = self.mdat_start + 8 + self.mdat_size;
            track.current_chunk_samples = 0;
        }

        // Add sample info
        try track.samples.append(self.allocator, .{
            .size = @intCast(sample.data.len),
            .duration = sample.duration,
            .composition_offset = sample.composition_offset,
            .is_keyframe = sample.is_keyframe,
        });

        // Write sample data to mdat
        try self.buffer.appendSlice(self.allocator, sample.data);
        self.mdat_size += sample.data.len;
        track.current_chunk_samples += 1;
        track.duration += sample.duration;
    }

    /// Finalize and get MP4 data
    pub fn finalize(self: *Self) ![]u8 {
        try self.finalizeChunks();

        // Build the complete file
        var output: std.ArrayList(u8) = .empty;
        errdefer output.deinit(self.allocator);

        // Calculate moov size first (needed for mdat offset fixup)
        const ftyp_size = self.calculateFtypSize();

        // Write ftyp
        try self.writeFtyp(&output);

        // Write mdat header with placeholder size
        try writeU32Be(&output, self.allocator, 1); // Extended size marker
        try output.appendSlice(self.allocator, "mdat");
        try writeU64Be(&output, self.allocator, self.mdat_size + 16); // 16 = header size

        // Chunk offsets already include the standard 8-byte mdat header. This
        // file uses an extended 16-byte header, so add ftyp plus the extra 8.
        self.adjustChunkOffsets(ftyp_size + 8);

        // Write mdat content
        try output.appendSlice(self.allocator, self.buffer.items);

        // Write moov
        try self.writeMoov(&output);

        return output.toOwnedSlice(self.allocator);
    }

    fn finalizeChunks(self: *Self) !void {
        for (self.tracks.items) |*track| {
            if (track.current_chunk_samples > 0) {
                try track.chunk_offsets.ensureUnusedCapacity(self.allocator, 1);
                try track.chunk_sample_counts.ensureUnusedCapacity(self.allocator, 1);
                track.chunk_offsets.appendAssumeCapacity(track.current_chunk_offset);
                track.chunk_sample_counts.appendAssumeCapacity(track.current_chunk_samples);
                track.current_chunk_samples = 0;
            }
        }
    }

    fn adjustChunkOffsets(self: *Self, delta: usize) void {
        for (self.tracks.items) |*track| {
            for (track.chunk_offsets.items) |*offset| {
                offset.* += @intCast(delta);
            }
        }
    }

    fn buildMoov(self: *Self) ![]u8 {
        var output: std.ArrayList(u8) = .empty;
        errdefer output.deinit(self.allocator);
        try self.writeMoov(&output);
        return output.toOwnedSlice(self.allocator);
    }

    fn calculateFtypSize(self: *const Self) usize {
        return 8 + 8 + (self.compatible_brands.items.len + 1) * 4;
    }

    fn writeFtyp(self: *Self, output: *std.ArrayList(u8)) !void {
        const size: u32 = @intCast(self.calculateFtypSize());
        try writeU32Be(output, self.allocator, size);
        try output.appendSlice(self.allocator, "ftyp");
        try output.appendSlice(self.allocator, &self.brand);
        try writeU32Be(output, self.allocator, self.minor_version);

        // Write isom as compatible brand
        try output.appendSlice(self.allocator, "isom");

        for (self.compatible_brands.items) |brand| {
            try output.appendSlice(self.allocator, &brand);
        }
    }

    fn writeMoov(self: *Self, output: *std.ArrayList(u8)) !void {
        const moov_start = output.items.len;

        // Placeholder for size
        try writeU32Be(output, self.allocator, 0);
        try output.appendSlice(self.allocator, "moov");

        // Write mvhd
        try self.writeMvhd(output);

        // Write tracks
        for (self.tracks.items, 0..) |*track, i| {
            try self.writeTrak(output, track, @intCast(i + 1));
        }

        // Fix moov size
        const moov_size: u32 = @intCast(output.items.len - moov_start);
        std.mem.writeInt(u32, output.items[moov_start..][0..4], moov_size, .big);
    }

    fn writeMvhd(self: *Self, output: *std.ArrayList(u8)) !void {
        // Calculate movie duration (max of all tracks)
        var max_duration: u64 = 0;
        const timescale: u32 = 1000; // Movie timescale

        for (self.tracks.items) |track| {
            const track_ts = track.config.timescale();
            if (track_ts == 0) continue;
            const track_dur_in_movie_ts = @divTrunc(track.duration * timescale, track_ts);
            if (track_dur_in_movie_ts > max_duration) {
                max_duration = track_dur_in_movie_ts;
            }
        }

        const size: u32 = 108; // Version 0 mvhd
        try writeU32Be(output, self.allocator, size);
        try output.appendSlice(self.allocator, "mvhd");

        // Version and flags
        try writeU32Be(output, self.allocator, 0);

        // Creation/modification time
        try writeU32Be(output, self.allocator, 0);
        try writeU32Be(output, self.allocator, 0);

        // Timescale and duration
        try writeU32Be(output, self.allocator, timescale);
        try writeU32Be(output, self.allocator, @intCast(max_duration));

        // Rate (1.0 = 0x00010000)
        try writeU32Be(output, self.allocator, 0x00010000);

        // Volume (1.0 = 0x0100)
        try writeU16Be(output, self.allocator, 0x0100);

        // Reserved
        try writeU16Be(output, self.allocator, 0);
        try writeU32Be(output, self.allocator, 0);
        try writeU32Be(output, self.allocator, 0);

        // Matrix (identity)
        try writeU32Be(output, self.allocator, 0x00010000);
        try writeU32Be(output, self.allocator, 0);
        try writeU32Be(output, self.allocator, 0);
        try writeU32Be(output, self.allocator, 0);
        try writeU32Be(output, self.allocator, 0x00010000);
        try writeU32Be(output, self.allocator, 0);
        try writeU32Be(output, self.allocator, 0);
        try writeU32Be(output, self.allocator, 0);
        try writeU32Be(output, self.allocator, 0x40000000);

        // Pre-defined (6 * 4 bytes)
        var i: u32 = 0;
        while (i < 6) : (i += 1) {
            try writeU32Be(output, self.allocator, 0);
        }

        // Next track ID
        try writeU32Be(output, self.allocator, @intCast(self.tracks.items.len + 1));
    }

    fn writeTrak(self: *Self, output: *std.ArrayList(u8), track: *TrackData, track_id: u32) !void {
        const trak_start = output.items.len;
        try writeU32Be(output, self.allocator, 0); // Placeholder
        try output.appendSlice(self.allocator, "trak");

        try self.writeTkhd(output, track, track_id);
        try self.writeMdia(output, track);

        const trak_size: u32 = @intCast(output.items.len - trak_start);
        std.mem.writeInt(u32, output.items[trak_start..][0..4], trak_size, .big);
    }

    fn writeTkhd(self: *Self, output: *std.ArrayList(u8), track: *TrackData, track_id: u32) !void {
        const size: u32 = 92; // Version 0
        try writeU32Be(output, self.allocator, size);
        try output.appendSlice(self.allocator, "tkhd");

        // Version and flags (track enabled, in movie, in preview)
        try writeU32Be(output, self.allocator, 0x00000007);

        // Creation/modification time
        try writeU32Be(output, self.allocator, 0);
        try writeU32Be(output, self.allocator, 0);

        // Track ID
        try writeU32Be(output, self.allocator, track_id);

        // Reserved
        try writeU32Be(output, self.allocator, 0);

        // Duration (in movie timescale)
        const movie_ts: u32 = 1000;
        const track_ts = track.config.timescale();
        const duration = @divTrunc(track.duration * movie_ts, track_ts);
        try writeU32Be(output, self.allocator, @intCast(duration));

        // Reserved
        try writeU32Be(output, self.allocator, 0);
        try writeU32Be(output, self.allocator, 0);

        // Layer and alternate group
        try writeU16Be(output, self.allocator, 0);
        try writeU16Be(output, self.allocator, 0);

        // Volume (audio = 0x0100, video = 0)
        const volume: u16 = switch (track.config) {
            .audio => 0x0100,
            .video => 0,
        };
        try writeU16Be(output, self.allocator, volume);

        // Reserved
        try writeU16Be(output, self.allocator, 0);

        // Matrix (identity)
        try writeU32Be(output, self.allocator, 0x00010000);
        try writeU32Be(output, self.allocator, 0);
        try writeU32Be(output, self.allocator, 0);
        try writeU32Be(output, self.allocator, 0);
        try writeU32Be(output, self.allocator, 0x00010000);
        try writeU32Be(output, self.allocator, 0);
        try writeU32Be(output, self.allocator, 0);
        try writeU32Be(output, self.allocator, 0);
        try writeU32Be(output, self.allocator, 0x40000000);

        // Width and height (16.16 fixed point)
        switch (track.config) {
            .video => |v| {
                try writeU32Be(output, self.allocator, @as(u32, v.width) << 16);
                try writeU32Be(output, self.allocator, @as(u32, v.height) << 16);
            },
            .audio => {
                try writeU32Be(output, self.allocator, 0);
                try writeU32Be(output, self.allocator, 0);
            },
        }
    }

    fn writeMdia(self: *Self, output: *std.ArrayList(u8), track: *TrackData) !void {
        const mdia_start = output.items.len;
        try writeU32Be(output, self.allocator, 0);
        try output.appendSlice(self.allocator, "mdia");

        try self.writeMdhd(output, track);
        try self.writeHdlr(output, track);
        try self.writeMinf(output, track);

        const mdia_size: u32 = @intCast(output.items.len - mdia_start);
        std.mem.writeInt(u32, output.items[mdia_start..][0..4], mdia_size, .big);
    }

    fn writeMdhd(self: *Self, output: *std.ArrayList(u8), track: *TrackData) !void {
        const size: u32 = 32; // Version 0
        try writeU32Be(output, self.allocator, size);
        try output.appendSlice(self.allocator, "mdhd");

        // Version and flags
        try writeU32Be(output, self.allocator, 0);

        // Creation/modification time
        try writeU32Be(output, self.allocator, 0);
        try writeU32Be(output, self.allocator, 0);

        // Timescale
        try writeU32Be(output, self.allocator, track.config.timescale());

        // Duration
        try writeU32Be(output, self.allocator, @intCast(track.duration));

        // Language (und = undetermined)
        try writeU16Be(output, self.allocator, 0x55C4);

        // Pre-defined
        try writeU16Be(output, self.allocator, 0);
    }

    fn writeHdlr(self: *Self, output: *std.ArrayList(u8), track: *TrackData) !void {
        const handler_type: [4]u8 = switch (track.config) {
            .video => "vide".*,
            .audio => "soun".*,
        };
        const name = switch (track.config) {
            .video => "VideoHandler",
            .audio => "SoundHandler",
        };

        const size: u32 = @intCast(32 + name.len + 1);
        try writeU32Be(output, self.allocator, size);
        try output.appendSlice(self.allocator, "hdlr");

        // Version and flags
        try writeU32Be(output, self.allocator, 0);

        // Pre-defined
        try writeU32Be(output, self.allocator, 0);

        // Handler type
        try output.appendSlice(self.allocator, &handler_type);

        // Reserved
        try writeU32Be(output, self.allocator, 0);
        try writeU32Be(output, self.allocator, 0);
        try writeU32Be(output, self.allocator, 0);

        // Name (null-terminated)
        try output.appendSlice(self.allocator, name);
        try output.append(self.allocator, 0);
    }

    fn writeMinf(self: *Self, output: *std.ArrayList(u8), track: *TrackData) !void {
        const minf_start = output.items.len;
        try writeU32Be(output, self.allocator, 0);
        try output.appendSlice(self.allocator, "minf");

        // Write vmhd or smhd
        switch (track.config) {
            .video => try self.writeVmhd(output),
            .audio => try self.writeSmhd(output),
        }

        try self.writeDinf(output);
        try self.writeStbl(output, track);

        const minf_size: u32 = @intCast(output.items.len - minf_start);
        std.mem.writeInt(u32, output.items[minf_start..][0..4], minf_size, .big);
    }

    fn writeVmhd(self: *Self, output: *std.ArrayList(u8)) !void {
        try writeU32Be(output, self.allocator, 20);
        try output.appendSlice(self.allocator, "vmhd");
        try writeU32Be(output, self.allocator, 1); // Version 0, flags 1
        try writeU16Be(output, self.allocator, 0); // Graphics mode
        try writeU16Be(output, self.allocator, 0); // Opcolor
        try writeU16Be(output, self.allocator, 0);
        try writeU16Be(output, self.allocator, 0);
    }

    fn writeSmhd(self: *Self, output: *std.ArrayList(u8)) !void {
        try writeU32Be(output, self.allocator, 16);
        try output.appendSlice(self.allocator, "smhd");
        try writeU32Be(output, self.allocator, 0); // Version and flags
        try writeU16Be(output, self.allocator, 0); // Balance
        try writeU16Be(output, self.allocator, 0); // Reserved
    }

    fn writeDinf(self: *Self, output: *std.ArrayList(u8)) !void {
        // dinf > dref > url
        try writeU32Be(output, self.allocator, 36);
        try output.appendSlice(self.allocator, "dinf");

        try writeU32Be(output, self.allocator, 28);
        try output.appendSlice(self.allocator, "dref");
        try writeU32Be(output, self.allocator, 0); // Version and flags
        try writeU32Be(output, self.allocator, 1); // Entry count

        try writeU32Be(output, self.allocator, 12);
        try output.appendSlice(self.allocator, "url ");
        try writeU32Be(output, self.allocator, 1); // Self-contained flag
    }

    fn writeStbl(self: *Self, output: *std.ArrayList(u8), track: *TrackData) !void {
        const stbl_start = output.items.len;
        try writeU32Be(output, self.allocator, 0);
        try output.appendSlice(self.allocator, "stbl");

        try self.writeStsd(output, track);
        try self.writeStts(output, track);

        // Write ctts if we have composition offsets
        var has_ctts = false;
        for (track.samples.items) |sample| {
            if (sample.composition_offset != 0) {
                has_ctts = true;
                break;
            }
        }
        if (has_ctts) {
            try self.writeCtts(output, track);
        }

        try self.writeStsc(output, track);
        try self.writeStsz(output, track);
        try self.writeStco(output, track);

        // Write stss if video track
        if (track.config == .video) {
            try self.writeStss(output, track);
        }

        const stbl_size: u32 = @intCast(output.items.len - stbl_start);
        std.mem.writeInt(u32, output.items[stbl_start..][0..4], stbl_size, .big);
    }

    fn writeStsd(self: *Self, output: *std.ArrayList(u8), track: *TrackData) !void {
        const stsd_start = output.items.len;
        try writeU32Be(output, self.allocator, 0);
        try output.appendSlice(self.allocator, "stsd");
        try writeU32Be(output, self.allocator, 0); // Version and flags
        try writeU32Be(output, self.allocator, 1); // Entry count

        switch (track.config) {
            .video => |v| try self.writeVideoSampleEntry(output, v),
            .audio => |a| try self.writeAudioSampleEntry(output, a),
        }

        const stsd_size: u32 = @intCast(output.items.len - stsd_start);
        std.mem.writeInt(u32, output.items[stsd_start..][0..4], stsd_size, .big);
    }

    fn writeVideoSampleEntry(self: *Self, output: *std.ArrayList(u8), config: VideoTrackConfig) !void {
        const entry_start = output.items.len;
        try writeU32Be(output, self.allocator, 0); // Placeholder

        // Codec type
        const codec_tag: [4]u8 = switch (config.codec) {
            .h264 => "avc1".*,
            .hevc => "hvc1".*,
            .vp9 => "vp09".*,
            .av1 => "av01".*,
            else => "mp4v".*,
        };
        try output.appendSlice(self.allocator, &codec_tag);

        // Reserved
        const reserved_6: [6]u8 = @splat(0);
        try output.appendSlice(self.allocator, &reserved_6);

        // Data reference index
        try writeU16Be(output, self.allocator, 1);

        // Pre-defined and reserved
        try writeU16Be(output, self.allocator, 0);
        try writeU16Be(output, self.allocator, 0);
        const reserved_12: [12]u8 = @splat(0);
        try output.appendSlice(self.allocator, &reserved_12);

        // Width and height
        try writeU16Be(output, self.allocator, config.width);
        try writeU16Be(output, self.allocator, config.height);

        // Horizontal and vertical resolution (72 dpi = 0x00480000)
        try writeU32Be(output, self.allocator, 0x00480000);
        try writeU32Be(output, self.allocator, 0x00480000);

        // Reserved
        try writeU32Be(output, self.allocator, 0);

        // Frame count
        try writeU16Be(output, self.allocator, 1);

        // Compressor name (32 bytes, first byte is length)
        const compressor_name: [32]u8 = @splat(0);
        try output.appendSlice(self.allocator, &compressor_name);

        // Depth
        try writeU16Be(output, self.allocator, 0x0018); // 24-bit

        // Pre-defined
        try writeU16Be(output, self.allocator, 0xFFFF);

        // Write codec config (avcC, hvcC, etc.)
        if (config.codec_config) |codec_config| {
            const config_tag: [4]u8 = switch (config.codec) {
                .h264 => "avcC".*,
                .hevc => "hvcC".*,
                .vp9 => "vpcC".*,
                .av1 => "av1C".*,
                else => "esds".*,
            };

            try writeU32Be(output, self.allocator, @intCast(8 + codec_config.len));
            try output.appendSlice(self.allocator, &config_tag);
            try output.appendSlice(self.allocator, codec_config);
        }

        const entry_size: u32 = @intCast(output.items.len - entry_start);
        std.mem.writeInt(u32, output.items[entry_start..][0..4], entry_size, .big);
    }

    fn writeAudioSampleEntry(self: *Self, output: *std.ArrayList(u8), config: AudioTrackConfig) !void {
        const entry_start = output.items.len;
        try writeU32Be(output, self.allocator, 0); // Placeholder

        // Codec type
        const codec_tag: [4]u8 = switch (config.codec) {
            .aac => "mp4a".*,
            .opus => "Opus".*,
            .flac => "fLaC".*,
            .alac => "alac".*,
            else => "mp4a".*,
        };
        try output.appendSlice(self.allocator, &codec_tag);

        // Reserved
        const reserved: [6]u8 = @splat(0);
        try output.appendSlice(self.allocator, &reserved);

        // Data reference index
        try writeU16Be(output, self.allocator, 1);

        // Version and revision
        try writeU16Be(output, self.allocator, 0);
        try writeU16Be(output, self.allocator, 0);

        // Vendor
        try writeU32Be(output, self.allocator, 0);

        // Channels
        try writeU16Be(output, self.allocator, config.channels);

        // Sample size
        try writeU16Be(output, self.allocator, config.bits_per_sample);

        // Compression ID and packet size
        try writeU16Be(output, self.allocator, 0);
        try writeU16Be(output, self.allocator, 0);

        // Sample rate (16.16 fixed point)
        try writeU32Be(output, self.allocator, config.sample_rate << 16);

        // Write esds for AAC
        if (config.codec == .aac) {
            try self.writeEsds(output, config);
        } else if (config.codec_config) |codec_cfg| {
            const config_tag: [4]u8 = switch (config.codec) {
                .opus => "dOps".*,
                .flac => "dfLa".*,
                else => "esds".*,
            };
            try writeU32Be(output, self.allocator, @intCast(8 + codec_cfg.len));
            try output.appendSlice(self.allocator, &config_tag);
            try output.appendSlice(self.allocator, codec_cfg);
        }

        const entry_size: u32 = @intCast(output.items.len - entry_start);
        std.mem.writeInt(u32, output.items[entry_start..][0..4], entry_size, .big);
    }

    fn writeEsds(self: *Self, output: *std.ArrayList(u8), config: AudioTrackConfig) !void {
        // Build AudioSpecificConfig
        const asc = config.codec_config orelse &[_]u8{ 0x11, 0x90 }; // Default AAC-LC 48kHz stereo

        const esds_start = output.items.len;
        try writeU32Be(output, self.allocator, 0);
        try output.appendSlice(self.allocator, "esds");
        try writeU32Be(output, self.allocator, 0); // Version and flags

        // Exact encoded lengths for ISO/IEC 14496-1 nested descriptors
        const asc_len: u32 = std.math.cast(u32, asc.len) orelse return VideoError.InvalidInput;
        const dsi_total_len: u32 = 1 + descriptorLengthSize(asc_len) + asc_len;
        const dcd_payload_len: u32 = 13 + dsi_total_len;
        const dcd_total_len: u32 = 1 + descriptorLengthSize(dcd_payload_len) + dcd_payload_len;
        const sl_total_len: u32 = 1 + descriptorLengthSize(1) + 1;
        const es_payload_len: u32 = 3 + dcd_total_len + sl_total_len;

        // ES_Descriptor
        try output.append(self.allocator, 0x03); // Tag
        try writeDescriptorLength(output, self.allocator, es_payload_len);
        try writeU16Be(output, self.allocator, 0); // ES_ID
        try output.append(self.allocator, 0); // Flags

        // DecoderConfigDescriptor
        try output.append(self.allocator, 0x04); // Tag
        try writeDescriptorLength(output, self.allocator, dcd_payload_len);
        try output.append(self.allocator, 0x40); // ObjectTypeIndication (AAC)
        try output.append(self.allocator, 0x15); // StreamType (AudioStream)
        try output.appendSlice(self.allocator, &[_]u8{ 0, 0, 0 }); // Buffer size
        try writeU32Be(output, self.allocator, 128000); // Max bitrate
        try writeU32Be(output, self.allocator, 128000); // Avg bitrate

        // DecoderSpecificInfo
        try output.append(self.allocator, 0x05); // Tag
        try writeDescriptorLength(output, self.allocator, asc_len);
        try output.appendSlice(self.allocator, asc);

        // SLConfigDescriptor
        try output.append(self.allocator, 0x06); // Tag
        try writeDescriptorLength(output, self.allocator, 1);
        try output.append(self.allocator, 0x02); // Predefined

        const esds_size: u32 = @intCast(output.items.len - esds_start);
        std.mem.writeInt(u32, output.items[esds_start..][0..4], esds_size, .big);
    }

    fn writeStts(self: *Self, output: *std.ArrayList(u8), track: *TrackData) !void {
        // Run-length encode durations
        var entries: std.ArrayList(struct { count: u32, delta: u32 }) = .empty;
        defer entries.deinit(self.allocator);

        if (track.samples.items.len > 0) {
            var current_delta = track.samples.items[0].duration;
            var count: u32 = 1;

            for (track.samples.items[1..]) |sample| {
                if (sample.duration == current_delta) {
                    count += 1;
                } else {
                    try entries.append(self.allocator, .{ .count = count, .delta = current_delta });
                    current_delta = sample.duration;
                    count = 1;
                }
            }
            try entries.append(self.allocator, .{ .count = count, .delta = current_delta });
        }

        const size: u32 = @intCast(16 + entries.items.len * 8);
        try writeU32Be(output, self.allocator, size);
        try output.appendSlice(self.allocator, "stts");
        try writeU32Be(output, self.allocator, 0); // Version and flags
        try writeU32Be(output, self.allocator, @intCast(entries.items.len));

        for (entries.items) |entry| {
            try writeU32Be(output, self.allocator, entry.count);
            try writeU32Be(output, self.allocator, entry.delta);
        }
    }

    fn writeCtts(self: *Self, output: *std.ArrayList(u8), track: *TrackData) !void {
        // Run-length encode composition offsets
        var entries: std.ArrayList(struct { count: u32, offset: i32 }) = .empty;
        defer entries.deinit(self.allocator);

        if (track.samples.items.len > 0) {
            var current_offset = track.samples.items[0].composition_offset;
            var count: u32 = 1;

            for (track.samples.items[1..]) |sample| {
                if (sample.composition_offset == current_offset) {
                    count += 1;
                } else {
                    try entries.append(self.allocator, .{ .count = count, .offset = current_offset });
                    current_offset = sample.composition_offset;
                    count = 1;
                }
            }
            try entries.append(self.allocator, .{ .count = count, .offset = current_offset });
        }

        const size: u32 = @intCast(16 + entries.items.len * 8);
        try writeU32Be(output, self.allocator, size);
        try output.appendSlice(self.allocator, "ctts");
        try writeU32Be(output, self.allocator, 0x01000000); // Version 1 for signed offsets

        try writeU32Be(output, self.allocator, @intCast(entries.items.len));
        for (entries.items) |entry| {
            try writeU32Be(output, self.allocator, entry.count);
            try writeI32Be(output, self.allocator, entry.offset);
        }
    }

    fn writeStsc(self: *Self, output: *std.ArrayList(u8), track: *TrackData) !void {
        // Run-length encode exact per-chunk sample counts so sample offsets into `mdat` are accurate.
        var entries: std.ArrayList(struct { first_chunk: u32, samples_per_chunk: u32 }) = .empty;
        defer entries.deinit(self.allocator);

        var prev_count: ?u32 = null;
        for (track.chunk_sample_counts.items, 0..) |count, idx| {
            if (prev_count == null or prev_count.? != count) {
                try entries.append(self.allocator, .{
                    .first_chunk = @intCast(idx + 1),
                    .samples_per_chunk = count,
                });
                prev_count = count;
            }
        }

        const size: u32 = @intCast(16 + entries.items.len * 12);
        try writeU32Be(output, self.allocator, size);
        try output.appendSlice(self.allocator, "stsc");
        try writeU32Be(output, self.allocator, 0); // Version and flags
        try writeU32Be(output, self.allocator, @intCast(entries.items.len));

        for (entries.items) |entry| {
            try writeU32Be(output, self.allocator, entry.first_chunk);
            try writeU32Be(output, self.allocator, entry.samples_per_chunk);
            try writeU32Be(output, self.allocator, 1); // Sample description index
        }
    }

    fn writeStsz(self: *Self, output: *std.ArrayList(u8), track: *TrackData) !void {
        // Check if all samples have same size
        var same_size = true;
        const first_size = if (track.samples.items.len > 0) track.samples.items[0].size else 0;
        for (track.samples.items) |sample| {
            if (sample.size != first_size) {
                same_size = false;
                break;
            }
        }

        if (same_size) {
            // Compact form
            try writeU32Be(output, self.allocator, 20);
            try output.appendSlice(self.allocator, "stsz");
            try writeU32Be(output, self.allocator, 0);
            try writeU32Be(output, self.allocator, first_size);
            try writeU32Be(output, self.allocator, @intCast(track.samples.items.len));
        } else {
            // Full form
            const size: u32 = @intCast(20 + track.samples.items.len * 4);
            try writeU32Be(output, self.allocator, size);
            try output.appendSlice(self.allocator, "stsz");
            try writeU32Be(output, self.allocator, 0);
            try writeU32Be(output, self.allocator, 0);
            try writeU32Be(output, self.allocator, @intCast(track.samples.items.len));

            for (track.samples.items) |sample| {
                try writeU32Be(output, self.allocator, sample.size);
            }
        }
    }

    fn writeStco(self: *Self, output: *std.ArrayList(u8), track: *TrackData) !void {
        // Check if we need 64-bit offsets
        var need_64bit = false;
        for (track.chunk_offsets.items) |offset| {
            if (offset > 0xFFFFFFFF) {
                need_64bit = true;
                break;
            }
        }

        if (need_64bit) {
            const size: u32 = @intCast(16 + track.chunk_offsets.items.len * 8);
            try writeU32Be(output, self.allocator, size);
            try output.appendSlice(self.allocator, "co64");
            try writeU32Be(output, self.allocator, 0);
            try writeU32Be(output, self.allocator, @intCast(track.chunk_offsets.items.len));

            for (track.chunk_offsets.items) |offset| {
                try writeU64Be(output, self.allocator, offset);
            }
        } else {
            const size: u32 = @intCast(16 + track.chunk_offsets.items.len * 4);
            try writeU32Be(output, self.allocator, size);
            try output.appendSlice(self.allocator, "stco");
            try writeU32Be(output, self.allocator, 0);
            try writeU32Be(output, self.allocator, @intCast(track.chunk_offsets.items.len));

            for (track.chunk_offsets.items) |offset| {
                try writeU32Be(output, self.allocator, @intCast(offset));
            }
        }
    }

    fn writeStss(self: *Self, output: *std.ArrayList(u8), track: *TrackData) !void {
        // Count keyframes
        var keyframe_count: u32 = 0;
        for (track.samples.items) |sample| {
            if (sample.is_keyframe) keyframe_count += 1;
        }

        // If all frames are keyframes, don't write stss
        if (keyframe_count == track.samples.items.len) return;

        const size: u32 = @intCast(16 + keyframe_count * 4);
        try writeU32Be(output, self.allocator, size);
        try output.appendSlice(self.allocator, "stss");
        try writeU32Be(output, self.allocator, 0);
        try writeU32Be(output, self.allocator, keyframe_count);

        for (track.samples.items, 0..) |sample, i| {
            if (sample.is_keyframe) {
                try writeU32Be(output, self.allocator, @intCast(i + 1)); // 1-indexed
            }
        }
    }
};

// ============================================================================
// Helper Functions
// ============================================================================

fn writeU16Be(output: *std.ArrayList(u8), allocator: std.mem.Allocator, value: u16) !void {
    var buf: [2]u8 = undefined;
    std.mem.writeInt(u16, &buf, value, .big);
    try output.appendSlice(allocator, &buf);
}

fn writeU32Be(output: *std.ArrayList(u8), allocator: std.mem.Allocator, value: u32) !void {
    var buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &buf, value, .big);
    try output.appendSlice(allocator, &buf);
}

fn writeI32Be(output: *std.ArrayList(u8), allocator: std.mem.Allocator, value: i32) !void {
    var buf: [4]u8 = undefined;
    std.mem.writeInt(i32, &buf, value, .big);
    try output.appendSlice(allocator, &buf);
}

fn writeU64Be(output: *std.ArrayList(u8), allocator: std.mem.Allocator, value: u64) !void {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, value, .big);
    try output.appendSlice(allocator, &buf);
}

fn descriptorLengthSize(length: u32) u32 {
    if (length < 0x80) return 1;
    if (length < 0x4000) return 2;
    if (length < 0x200000) return 3;
    return 4;
}

fn writeDescriptorLength(output: *std.ArrayList(u8), allocator: std.mem.Allocator, length: u32) !void {
    // ISO/IEC 14496-1 expandable size encoding (max 28-bit length < 0x10000000)
    if (length >= 0x10000000) return VideoError.InvalidInput;
    if (length < 0x80) {
        try output.append(allocator, @intCast(length));
    } else if (length < 0x4000) {
        try output.append(allocator, @intCast(0x80 | (length >> 7)));
        try output.append(allocator, @intCast(length & 0x7F));
    } else if (length < 0x200000) {
        try output.append(allocator, @intCast(0x80 | (length >> 14)));
        try output.append(allocator, @intCast(0x80 | ((length >> 7) & 0x7F)));
        try output.append(allocator, @intCast(length & 0x7F));
    } else {
        try output.append(allocator, @intCast(0x80 | (length >> 21)));
        try output.append(allocator, @intCast(0x80 | ((length >> 14) & 0x7F)));
        try output.append(allocator, @intCast(0x80 | ((length >> 7) & 0x7F)));
        try output.append(allocator, @intCast(length & 0x7F));
    }
}

// ============================================================================
// Tests
// ============================================================================

test "Mp4Muxer basic" {
    var muxer = Mp4Muxer.init(std.testing.allocator);
    defer muxer.deinit();

    // Add video track
    const video_track = try muxer.addVideoTrack(.{
        .width = 1920,
        .height = 1080,
        .codec = .h264,
    });
    try std.testing.expectEqual(@as(u32, 1), video_track);

    // Add audio track
    const audio_track = try muxer.addAudioTrack(.{
        .sample_rate = 48000,
        .channels = 2,
        .codec = .aac,
    });
    try std.testing.expectEqual(@as(u32, 2), audio_track);
}

test "Mp4Muxer write samples" {
    var muxer = Mp4Muxer.init(std.testing.allocator);
    defer muxer.deinit();

    const track = try muxer.addVideoTrack(.{
        .width = 640,
        .height = 480,
        .codec = .h264,
    });

    // Write some samples
    const sample_data = "fake video frame data";
    try muxer.writeSample(track, .{
        .data = sample_data,
        .duration = 3000, // 1/30 second at 90000 timescale
        .pts = 0,
        .dts = 0,
        .is_keyframe = true,
        .composition_offset = 0,
    });

    try muxer.writeSample(track, .{
        .data = sample_data,
        .duration = 3000,
        .pts = 3000,
        .dts = 3000,
        .is_keyframe = false,
        .composition_offset = 0,
    });

    try std.testing.expectEqual(@as(usize, 2), muxer.tracks.items[0].samples.items.len);
}

test "Mp4Muxer finalize" {
    var muxer = Mp4Muxer.init(std.testing.allocator);
    defer muxer.deinit();

    _ = try muxer.addAudioTrack(.{
        .sample_rate = 44100,
        .channels = 2,
        .codec = .aac,
    });

    const sample_data = [_]u8{ 0x21, 0x10, 0x05 }; // Fake AAC frame
    try muxer.writeSample(1, .{
        .data = &sample_data,
        .duration = 1024,
        .pts = 0,
        .dts = 0,
        .is_keyframe = true,
        .composition_offset = 0,
    });

    const mp4_data = try muxer.finalize();
    defer std.testing.allocator.free(mp4_data);

    // Verify ftyp box at start
    try std.testing.expectEqualSlices(u8, "ftyp", mp4_data[4..8]);

    // Find moov box (handle extended size boxes)
    var found_moov = false;
    var i: usize = 0;
    while (i + 8 < mp4_data.len) {
        var box_size: u64 = std.mem.readInt(u32, mp4_data[i..][0..4], .big);
        const box_type = mp4_data[i + 4 ..][0..4];

        // Handle extended size
        if (box_size == 1 and i + 16 < mp4_data.len) {
            box_size = std.mem.readInt(u64, mp4_data[i + 8 ..][0..8], .big);
        }

        if (std.mem.eql(u8, box_type, "moov")) {
            found_moov = true;
            break;
        }
        if (box_size == 0) break;
        i += @intCast(box_size);
    }
    try std.testing.expect(found_moov);
}

// ============================================================================
// Fragmented MP4 (fMP4) Support for Streaming
// ============================================================================

pub const FragmentedMp4Muxer = struct {
    allocator: std.mem.Allocator,
    tracks: std.ArrayList(TrackConfig),
    sequence_number: u32 = 1,
    fragment_duration: u32, // In timescale units
    current_fragment: std.ArrayList(u8),

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, fragment_duration: u32) Self {
        return .{
            .allocator = allocator,
            .tracks = .empty,
            .fragment_duration = fragment_duration,
            .current_fragment = .empty,
        };
    }

    pub fn deinit(self: *Self) void {
        self.tracks.deinit(self.allocator);
        self.current_fragment.deinit(self.allocator);
    }

    pub fn addVideoTrack(self: *Self, config: VideoTrackConfig) !u32 {
        const track_id: u32 = @intCast(self.tracks.items.len + 1);
        try self.tracks.append(self.allocator, .{ .video = config });
        return track_id;
    }

    pub fn addAudioTrack(self: *Self, config: AudioTrackConfig) !u32 {
        const track_id: u32 = @intCast(self.tracks.items.len + 1);
        try self.tracks.append(self.allocator, .{ .audio = config });
        return track_id;
    }

    /// Write initialization segment (ftyp + moov)
    pub fn writeInitSegment(self: *Self) ![]u8 {
        var output: std.ArrayList(u8) = .empty;
        errdefer output.deinit(self.allocator);

        // Write ftyp for fragmented MP4
        try writeU32Be(&output, self.allocator, 24); // Size
        try output.appendSlice(self.allocator, "ftyp");
        try output.appendSlice(self.allocator, "iso5"); // Major brand for fMP4
        try writeU32Be(&output, self.allocator, 512); // Minor version
        try output.appendSlice(self.allocator, "iso5");
        try output.appendSlice(self.allocator, "iso6");
        try output.appendSlice(self.allocator, "mp41");

        // Write moov with mvex (movie extends)
        const moov_start = output.items.len;
        try writeU32Be(&output, self.allocator, 0); // Placeholder
        try output.appendSlice(self.allocator, "moov");

        // mvhd
        try self.writeMvhd(&output);

        // For each track: trak
        for (self.tracks.items, 0..) |track, i| {
            const track_id: u32 = @intCast(i + 1);
            try self.writeTrak(&output, track, track_id);
        }

        // mvex (movie extends)
        const mvex_start = output.items.len;
        try writeU32Be(&output, self.allocator, 0);
        try output.appendSlice(self.allocator, "mvex");

        // trex for each track
        for (0..self.tracks.items.len) |i| {
            const track_id: u32 = @intCast(i + 1);
            try self.writeTrex(&output, track_id);
        }

        // Update mvex size
        const mvex_size: u32 = @intCast(output.items.len - mvex_start);
        std.mem.writeInt(u32, output.items[mvex_start..][0..4], mvex_size, .big);

        // Update moov size
        const moov_size: u32 = @intCast(output.items.len - moov_start);
        std.mem.writeInt(u32, output.items[moov_start..][0..4], moov_size, .big);

        return output.toOwnedSlice(self.allocator);
    }

    /// Write media fragment (moof + mdat)
    pub fn writeFragment(self: *Self, track_id: u32, samples: []const Sample) ![]u8 {
        var output: std.ArrayList(u8) = .empty;
        errdefer output.deinit(self.allocator);

        // moof (movie fragment)
        const moof_start = output.items.len;
        try writeU32Be(&output, self.allocator, 0);
        try output.appendSlice(self.allocator, "moof");

        // mfhd (movie fragment header)
        try writeU32Be(&output, self.allocator, 16);
        try output.appendSlice(self.allocator, "mfhd");
        try writeU32Be(&output, self.allocator, 0); // Version/flags
        try writeU32Be(&output, self.allocator, self.sequence_number);

        // traf (track fragment)
        const traf_start = output.items.len;
        try writeU32Be(&output, self.allocator, 0);
        try output.appendSlice(self.allocator, "traf");

        // tfhd (track fragment header: 4 size + 4 type + 4 version/flags + 4 track_id = 16 bytes)
        try writeU32Be(&output, self.allocator, 16);
        try output.appendSlice(self.allocator, "tfhd");
        try writeU32Be(&output, self.allocator, 0x020000); // default-base-is-moof
        try writeU32Be(&output, self.allocator, track_id);

        // tfdt (track fragment decode time)
        try writeU32Be(&output, self.allocator, 20);
        try output.appendSlice(self.allocator, "tfdt");
        try writeU32Be(&output, self.allocator, 0x01000000); // Version 1
        try writeU64Be(&output, self.allocator, 0); // Base media decode time

        // trun (track fragment run)
        const trun_data_offset_pos = try self.writeTrun(&output, samples);

        // Update traf size
        const traf_size: u32 = @intCast(output.items.len - traf_start);
        std.mem.writeInt(u32, output.items[traf_start..][0..4], traf_size, .big);

        // Update moof size
        const moof_size: u32 = @intCast(output.items.len - moof_start);
        std.mem.writeInt(u32, output.items[moof_start..][0..4], moof_size, .big);

        // Patch trun data_offset relative to moof start: first sample payload starts right after moof + 8-byte mdat header.
        std.mem.writeInt(u32, output.items[trun_data_offset_pos..][0..4], moof_size + 8, .big);

        // mdat (media data)
        var mdat_size: u32 = 8;
        for (samples) |sample| {
            mdat_size += @intCast(sample.data.len);
        }
        try writeU32Be(&output, self.allocator, mdat_size);
        try output.appendSlice(self.allocator, "mdat");

        for (samples) |sample| {
            try output.appendSlice(self.allocator, sample.data);
        }

        self.sequence_number += 1;

        return output.toOwnedSlice(self.allocator);
    }

    fn writeMvhd(self: *Self, output: *std.ArrayList(u8)) !void {
        try writeU32Be(output, self.allocator, 108);
        try output.appendSlice(self.allocator, "mvhd");
        try writeU32Be(output, self.allocator, 0); // Version 0
        try writeU32Be(output, self.allocator, 0); // Creation time
        try writeU32Be(output, self.allocator, 0); // Modification time
        try writeU32Be(output, self.allocator, 1000); // Timescale
        try writeU32Be(output, self.allocator, 0); // Duration (unknown for live)
        try writeU32Be(output, self.allocator, 0x00010000); // Rate 1.0
        try writeU16Be(output, self.allocator, 0x0100); // Volume 1.0
        try writeU16Be(output, self.allocator, 0); // Reserved
        try writeU32Be(output, self.allocator, 0); // Reserved
        try writeU32Be(output, self.allocator, 0); // Reserved

        // Matrix
        const unity_matrix = [_]u32{ 0x00010000, 0, 0, 0, 0x00010000, 0, 0, 0, 0x40000000 };
        for (unity_matrix) |val| {
            try writeU32Be(output, self.allocator, val);
        }

        // Pre-defined
        for (0..6) |_| {
            try writeU32Be(output, self.allocator, 0);
        }

        try writeU32Be(output, self.allocator, @intCast(self.tracks.items.len + 1)); // Next track ID
    }

    fn writeTrak(self: *Self, output: *std.ArrayList(u8), track: TrackConfig, track_id: u32) !void {
        const trak_start = output.items.len;
        try writeU32Be(output, self.allocator, 0);
        try output.appendSlice(self.allocator, "trak");

        // tkhd
        try self.writeTkhd(output, track, track_id);

        // mdia
        try self.writeMdia(output, track);

        const trak_size: u32 = @intCast(output.items.len - trak_start);
        std.mem.writeInt(u32, output.items[trak_start..][0..4], trak_size, .big);
    }

    fn writeTkhd(self: *Self, output: *std.ArrayList(u8), track: TrackConfig, track_id: u32) !void {
        try writeU32Be(output, self.allocator, 92);
        try output.appendSlice(self.allocator, "tkhd");
        try writeU32Be(output, self.allocator, 0x00000007); // Enabled, in movie, in preview
        try writeU32Be(output, self.allocator, 0); // Creation time
        try writeU32Be(output, self.allocator, 0); // Modification time
        try writeU32Be(output, self.allocator, track_id);
        try writeU32Be(output, self.allocator, 0); // Reserved
        try writeU32Be(output, self.allocator, 0); // Duration

        try writeU32Be(output, self.allocator, 0); // Reserved
        try writeU32Be(output, self.allocator, 0); // Reserved
        try writeU16Be(output, self.allocator, 0); // Layer
        try writeU16Be(output, self.allocator, 0); // Alternate group

        const volume: u16 = switch (track) {
            .audio => 0x0100, // 1.0
            .video => 0x0000, // 0.0
        };
        try writeU16Be(output, self.allocator, volume);
        try writeU16Be(output, self.allocator, 0); // Reserved

        // Matrix
        const unity_matrix = [_]u32{ 0x00010000, 0, 0, 0, 0x00010000, 0, 0, 0, 0x40000000 };
        for (unity_matrix) |val| {
            try writeU32Be(output, self.allocator, val);
        }

        const width: u32 = switch (track) {
            .video => |v| @as(u32, v.width) << 16,
            .audio => 0,
        };
        const height: u32 = switch (track) {
            .video => |v| @as(u32, v.height) << 16,
            .audio => 0,
        };
        try writeU32Be(output, self.allocator, width);
        try writeU32Be(output, self.allocator, height);
    }

    fn writeMdia(self: *Self, output: *std.ArrayList(u8), track: TrackConfig) !void {
        _ = track;
        const mdia_start = output.items.len;
        try writeU32Be(output, self.allocator, 0);
        try output.appendSlice(self.allocator, "mdia");

        // Simplified - just placeholder
        try writeU32Be(output, self.allocator, 32);
        try output.appendSlice(self.allocator, "mdhd");
        try writeU32Be(output, self.allocator, 0);
        try writeU32Be(output, self.allocator, 0);
        try writeU32Be(output, self.allocator, 0);
        try writeU32Be(output, self.allocator, 1000);
        try writeU32Be(output, self.allocator, 0);
        try writeU32Be(output, self.allocator, 0x55c40000);

        const mdia_size: u32 = @intCast(output.items.len - mdia_start);
        std.mem.writeInt(u32, output.items[mdia_start..][0..4], mdia_size, .big);
    }

    fn writeTrex(self: *Self, output: *std.ArrayList(u8), track_id: u32) !void {
        try writeU32Be(output, self.allocator, 32);
        try output.appendSlice(self.allocator, "trex");
        try writeU32Be(output, self.allocator, 0); // Version/flags
        try writeU32Be(output, self.allocator, track_id);
        try writeU32Be(output, self.allocator, 1); // Default sample description index
        try writeU32Be(output, self.allocator, 0); // Default sample duration
        try writeU32Be(output, self.allocator, 0); // Default sample size
        try writeU32Be(output, self.allocator, 0); // Default sample flags
    }

    fn writeTrun(self: *Self, output: *std.ArrayList(u8), samples: []const Sample) !usize {
        const flags: u32 = 0x00000F01; // data-offset, duration, size, flags, composition-offset
        const trun_start = output.items.len;
        try writeU32Be(output, self.allocator, 0);
        try output.appendSlice(self.allocator, "trun");
        try writeU32Be(output, self.allocator, flags);
        try writeU32Be(output, self.allocator, @intCast(samples.len));

        // Data offset (patched by writeFragment once moof_size is known)
        const data_offset_pos = output.items.len;
        try writeU32Be(output, self.allocator, 0);

        // Samples
        for (samples) |sample| {
            try writeU32Be(output, self.allocator, sample.duration);
            try writeU32Be(output, self.allocator, @intCast(sample.data.len));
            const sample_flags: u32 = if (sample.is_keyframe) 0x02000000 else 0x01010000;
            try writeU32Be(output, self.allocator, sample_flags);
            try writeI32Be(output, self.allocator, sample.composition_offset);
        }

        const trun_size: u32 = @intCast(output.items.len - trun_start);
        std.mem.writeInt(u32, output.items[trun_start..][0..4], trun_size, .big);

        return data_offset_pos;
    }
};

// ============================================================================
// Fast-Start MP4 (moov before mdat)
// ============================================================================

pub const FastStartMp4Muxer = struct {
    inner: Mp4Muxer,
    moov_reserved_size: usize = 1048576, // 1MB reserved for moov

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator) Self {
        return .{
            .inner = Mp4Muxer.init(allocator),
        };
    }

    pub fn deinit(self: *Self) void {
        self.inner.deinit();
    }

    pub fn addVideoTrack(self: *Self, config: VideoTrackConfig) !u32 {
        return self.inner.addVideoTrack(config);
    }

    pub fn addAudioTrack(self: *Self, config: AudioTrackConfig) !u32 {
        return self.inner.addAudioTrack(config);
    }

    pub fn writeSample(self: *Self, track_id: u32, sample: Sample) !void {
        return self.inner.writeSample(track_id, sample);
    }

    /// Finalize with moov-before-mdat layout for fast start
    pub fn finalize(self: *Self) ![]u8 {
        try self.inner.finalizeChunks();

        // Build once to determine the moov size, then adjust the chunk offsets
        // to their final absolute positions and rebuild with those offsets.
        var moov_data: ?[]u8 = try self.inner.buildMoov();
        defer if (moov_data) |data| self.inner.allocator.free(data);
        const ftyp_size = self.inner.calculateFtypSize();
        const mdat_size = self.inner.mdat_size + 8;
        const mdat_header_size: usize = if (mdat_size > std.math.maxInt(u32)) 16 else 8;
        self.inner.adjustChunkOffsets(ftyp_size + moov_data.?.len + mdat_header_size - 8);

        const provisional_moov_size = moov_data.?.len;
        self.inner.allocator.free(moov_data.?);
        moov_data = null;
        moov_data = try self.inner.buildMoov();
        if (moov_data.?.len != provisional_moov_size) {
            if (moov_data.?.len > provisional_moov_size) {
                self.inner.adjustChunkOffsets(moov_data.?.len - provisional_moov_size);
            } else {
                for (self.inner.tracks.items) |*track| {
                    for (track.chunk_offsets.items) |*offset| {
                        offset.* -= @intCast(provisional_moov_size - moov_data.?.len);
                    }
                }
            }
            self.inner.allocator.free(moov_data.?);
            moov_data = null;
            moov_data = try self.inner.buildMoov();
        }

        // Build output: ftyp + moov + mdat
        var output: std.ArrayList(u8) = .empty;
        errdefer output.deinit(self.inner.allocator);

        // Write ftyp
        try self.inner.writeFtyp(&output);

        // Write moov FIRST (fast-start)
        try output.appendSlice(self.inner.allocator, moov_data.?);

        // Write mdat
        if (mdat_size > std.math.maxInt(u32)) {
            // Extended 16-byte mdat box header (4 size=1 + 4 "mdat" + 8 largesize)
            try writeU32Be(&output, self.inner.allocator, 1);
            try output.appendSlice(self.inner.allocator, "mdat");
            try writeU64Be(&output, self.inner.allocator, self.inner.mdat_size + 16);
        } else {
            try writeU32Be(&output, self.inner.allocator, @intCast(mdat_size));
            try output.appendSlice(self.inner.allocator, "mdat");
        }

        // Copy mdat content (already in buffer)
        const mdat_start = self.inner.mdat_start;
        const mdat_end = mdat_start + self.inner.mdat_size;
        try output.appendSlice(self.inner.allocator, self.inner.buffer.items[mdat_start..mdat_end]);

        return output.toOwnedSlice(self.inner.allocator);
    }
};

test "FragmentedMp4Muxer writes initialization and media segments" {
    var muxer = FragmentedMp4Muxer.init(std.testing.allocator, 3000);
    defer muxer.deinit();

    const track_id = try muxer.addVideoTrack(.{
        .width = 640,
        .height = 360,
        .codec = .h264,
    });

    const init_segment = try muxer.writeInitSegment();
    defer std.testing.allocator.free(init_segment);
    try std.testing.expectEqualSlices(u8, "ftyp", init_segment[4..8]);
    try std.testing.expect(std.mem.indexOf(u8, init_segment, "mvex") != null);

    const samples = [_]Sample{.{
        .data = "frame",
        .duration = 3000,
        .pts = 0,
        .dts = 0,
        .is_keyframe = true,
        .composition_offset = 0,
    }};
    const fragment = try muxer.writeFragment(track_id, &samples);
    defer std.testing.allocator.free(fragment);
    try std.testing.expectEqualSlices(u8, "moof", fragment[4..8]);
    try std.testing.expect(std.mem.indexOf(u8, fragment, "mdat") != null);
    try std.testing.expectEqual(@as(u32, 2), muxer.sequence_number);
}

test "FastStartMp4Muxer writes moov before mdat" {
    var muxer = FastStartMp4Muxer.init(std.testing.allocator);
    defer muxer.deinit();

    const track_id = try muxer.addAudioTrack(.{
        .sample_rate = 48000,
        .channels = 2,
        .codec = .aac,
    });
    try muxer.writeSample(track_id, .{
        .data = "audio",
        .duration = 1024,
        .pts = 0,
        .dts = 0,
        .is_keyframe = true,
        .composition_offset = 0,
    });

    const output = try muxer.finalize();
    defer std.testing.allocator.free(output);
    const moov_offset = std.mem.indexOf(u8, output, "moov") orelse return error.MissingMoov;
    const mdat_offset = std.mem.indexOf(u8, output, "mdat") orelse return error.MissingMdat;
    try std.testing.expect(moov_offset < mdat_offset);
}
