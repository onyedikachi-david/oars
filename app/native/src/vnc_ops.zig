//! VNC (RFB 3.8) client, SSH tunnel bridge, SSH Agent discovery/auth helpers,
//! and multi-hop Jump Host (ProxyJump) tunnel orchestration for Oars Native.
//!
//! Architecture:
//! - Pure-Zig FIPS 46-3 DES + RFC 6143 §7.2.2 VNC bit-reversed key auth.
//! - RFB 003.008 / 003.007 / 003.003 client supporting Security None & VncAuth,
//!   ClientInit/ServerInit, SetPixelFormat (32-bit BGRA8 or RGBA8),
//!   SetEncodings (Raw, CopyRect, DesktopSize), FramebufferUpdateRequest
//!   (full & incremental), FramebufferUpdate decoding into a double-buffered
//!   pixel buffer ready for Native SDK's `media-surface`, PointerEvent,
//!   KeyEvent, and ClientCutText / ServerCutText clipboard sync.
//! - Transport abstraction supporting SSH `direct-tcpip` channels
//!   (`libssh2_channel_direct_tcpip_ex` via `core.ssh.Session.openTunnel`),
//!   direct TCP sockets (for local testing), and in-memory pipes (unit tests).
//! - SSH Agent discovery/listing and session auth helpers wrapping `core.agent`.
//! - Jump Host (`ProxyJump`) chain resolution and multi-hop tunnel stack so
//!   `app.zig` can connect through chained bastion profiles (up to 3 hops).

const std = @import("std");
const builtin = @import("builtin");
const core = @import("oars_core");
const ssh = core.ssh;
const agent = core.agent;
const vnc = core.vnc;
const servers = core.servers;
const openssh = core.openssh;

const is_windows = builtin.os.tag == .windows;
const SocketHandle = if (is_windows) usize else std.posix.fd_t;

/// Upper bound on framebuffer pixel bytes (matches Native SDK's
/// `max_media_surface_pixel_bytes` = 8 MiB, fitting up to 1920x1080x4).
pub const max_framebuffer_bytes: usize = 8 * 1024 * 1024;
pub const max_desktop_name_bytes: usize = 256;
pub const max_clipboard_bytes: usize = 256 * 1024;
pub const max_security_reason_bytes: usize = 512;
pub const max_jump_hops: usize = 3;

const poll_interval_ms: u64 = 10;
const jump_pump_cap: usize = 256 * 1024;

fn lockSpin(m: *std.atomic.Mutex) void {
    while (!m.tryLock()) std.atomic.spinLoopHint();
}

fn nowNs(io: std.Io) i128 {
    return std.Io.Timestamp.now(io, .real).nanoseconds;
}

fn deadlineFromNow(io: std.Io, ms: u64) i128 {
    return nowNs(io) + @as(i128, ms) * std.time.ns_per_ms;
}

fn sleepPoll(io: std.Io) void {
    std.Io.sleep(io, std.Io.Duration.fromMilliseconds(poll_interval_ms), .awake) catch {};
}

// ============================================================================
// Pure-Zig FIPS 46-3 DES & RFC 6143 VNC Challenge-Response Auth
// ============================================================================

const des_ip = [64]u8{
    58, 50, 42, 34, 26, 18, 10, 2,
    60, 52, 44, 36, 28, 20, 12, 4,
    62, 54, 46, 38, 30, 22, 14, 6,
    64, 56, 48, 40, 32, 24, 16, 8,
    57, 49, 41, 33, 25, 17, 9,  1,
    59, 51, 43, 35, 27, 19, 11, 3,
    61, 53, 45, 37, 29, 21, 13, 5,
    63, 55, 47, 39, 31, 23, 15, 7,
};

const des_fp = [64]u8{
    40, 8, 48, 16, 56, 24, 64, 32,
    39, 7, 47, 15, 55, 23, 63, 31,
    38, 6, 46, 14, 54, 22, 62, 30,
    37, 5, 45, 13, 53, 21, 61, 29,
    36, 4, 44, 12, 52, 20, 60, 28,
    35, 3, 43, 11, 51, 19, 59, 27,
    34, 2, 42, 10, 50, 18, 58, 26,
    33, 1, 41, 9,  49, 17, 57, 25,
};

const des_e = [48]u8{
    32, 1,  2,  3,  4,  5,
    4,  5,  6,  7,  8,  9,
    8,  9,  10, 11, 12, 13,
    12, 13, 14, 15, 16, 17,
    16, 17, 18, 19, 20, 21,
    20, 21, 22, 23, 24, 25,
    24, 25, 26, 27, 28, 29,
    28, 29, 30, 31, 32, 1,
};

const des_p = [32]u8{
    16, 7,  20, 21, 29, 12, 28, 17,
    1,  15, 23, 26, 5,  18, 31, 10,
    2,  8,  24, 14, 32, 27, 3,  9,
    19, 13, 30, 6,  22, 11, 4,  25,
};

const des_pc1 = [56]u8{
    57, 49, 41, 33, 25, 17, 9,
    1,  58, 50, 42, 34, 26, 18,
    10, 2,  59, 51, 43, 35, 27,
    19, 11, 3,  60, 52, 44, 36,
    63, 55, 47, 39, 31, 23, 15,
    7,  62, 54, 46, 38, 30, 22,
    14, 6,  61, 53, 45, 37, 29,
    21, 13, 5,  28, 20, 12, 4,
};

const des_pc2 = [48]u8{
    14, 17, 11, 24, 1,  5,  3,  28,
    15, 6,  21, 10, 23, 19, 12, 4,
    26, 8,  16, 7,  27, 20, 13, 2,
    41, 52, 31, 37, 47, 55, 30, 40,
    51, 45, 33, 48, 44, 49, 39, 56,
    34, 53, 46, 42, 50, 36, 29, 32,
};

const des_shifts = [16]u5{ 1, 1, 2, 2, 2, 2, 2, 2, 1, 2, 2, 2, 2, 2, 2, 1 };

const des_sboxes = [8][64]u4{
    .{
        14, 4,  13, 1,  2,  15, 11, 8,  3,  10, 6,  12, 5,  9,  0,  7,
        0,  15, 7,  4,  14, 2,  13, 1,  10, 6,  12, 11, 9,  5,  3,  8,
        4,  1,  14, 8,  13, 6,  2,  11, 15, 12, 9,  7,  3,  10, 5,  0,
        15, 12, 8,  2,  4,  9,  1,  7,  5,  11, 3,  14, 10, 0,  6,  13,
    },
    .{
        15, 1,  8,  14, 6,  11, 3,  4,  9,  7,  2,  13, 12, 0,  5,  10,
        3,  13, 4,  7,  15, 2,  8,  14, 12, 0,  1,  10, 6,  9,  11, 5,
        0,  14, 7,  11, 10, 4,  13, 1,  5,  8,  12, 6,  9,  3,  2,  15,
        13, 8,  10, 1,  3,  15, 4,  2,  11, 6,  7,  12, 0,  5,  14, 9,
    },
    .{
        10, 0,  9,  14, 6,  3,  15, 5,  1,  13, 12, 7,  11, 4,  2,  8,
        13, 7,  0,  9,  3,  4,  6,  10, 2,  8,  5,  14, 12, 11, 15, 1,
        13, 6,  4,  9,  8,  15, 3,  0,  11, 1,  2,  12, 5,  10, 14, 7,
        1,  10, 13, 0,  6,  9,  8,  7,  4,  15, 14, 3,  11, 5,  2,  12,
    },
    .{
        7,  13, 14, 3,  0,  6,  9,  10, 1,  2,  8,  5,  11, 12, 4,  15,
        13, 8,  11, 5,  6,  15, 0,  3,  4,  7,  2,  12, 1,  10, 14, 9,
        10, 6,  9,  0,  12, 11, 7,  13, 15, 1,  3,  14, 5,  2,  8,  4,
        3,  15, 0,  6,  10, 1,  13, 8,  9,  4,  5,  11, 12, 7,  2,  14,
    },
    .{
        2,  12, 4,  1,  7,  10, 11, 6,  8,  5,  3,  15, 13, 0,  14, 9,
        14, 11, 2,  12, 4,  7,  13, 1,  5,  0,  15, 10, 3,  9,  8,  6,
        4,  2,  1,  11, 10, 13, 7,  8,  15, 9,  12, 5,  6,  3,  0,  14,
        11, 8,  12, 7,  1,  14, 2,  13, 6,  15, 0,  9,  10, 4,  5,  3,
    },
    .{
        12, 1,  10, 15, 9,  2,  6,  8,  0,  13, 3,  4,  14, 7,  5,  11,
        10, 15, 4,  2,  7,  12, 9,  5,  6,  1,  13, 14, 0,  11, 3,  8,
        9,  14, 15, 5,  2,  8,  12, 3,  7,  0,  4,  10, 1,  13, 11, 6,
        4,  3,  2,  12, 9,  5,  15, 10, 11, 14, 1,  7,  6,  0,  8,  13,
    },
    .{
        4,  11, 2,  14, 15, 0,  8,  13, 3,  12, 9,  7,  5,  10, 6,  1,
        13, 0,  11, 7,  4,  9,  1,  10, 14, 3,  5,  12, 2,  15, 8,  6,
        1,  4,  11, 13, 12, 3,  7,  14, 10, 15, 6,  8,  0,  5,  9,  2,
        6,  11, 13, 8,  1,  4,  10, 7,  9,  5,  0,  15, 14, 2,  3,  12,
    },
    .{
        13, 2,  8,  4,  6,  15, 11, 1,  10, 9,  3,  14, 5,  0,  12, 7,
        1,  15, 13, 8,  10, 3,  7,  4,  12, 5,  6,  11, 0,  14, 9,  2,
        7,  11, 4,  1,  9,  12, 14, 2,  0,  6,  10, 13, 15, 3,  5,  8,
        2,  1,  14, 7,  4,  10, 8,  13, 15, 12, 9,  0,  3,  5,  6,  11,
    },
};

fn permuteBits(comptime OutT: type, comptime in_bits: u8, input: u64, table: []const u8) OutT {
    var out: OutT = 0;
    for (table) |pos| {
        const shift: u6 = @intCast(in_bits - pos);
        out = (out << 1) | @as(OutT, @intCast((input >> shift) & 1));
    }
    return out;
}

fn rotl28(val: u28, shift: u5) u28 {
    return (val << shift) | (val >> @intCast(28 - @as(u6, shift)));
}

fn desSubkeys(key: [8]u8) [16]u48 {
    const key64 = std.mem.readInt(u64, &key, .big);
    const cd = permuteBits(u56, 64, key64, &des_pc1);
    var c: u28 = @intCast(cd >> 28);
    var d: u28 = @truncate(cd);
    var subkeys: [16]u48 = undefined;
    for (0..16) |round| {
        c = rotl28(c, des_shifts[round]);
        d = rotl28(d, des_shifts[round]);
        const combined: u64 = (@as(u64, c) << 28) | @as(u64, d);
        subkeys[round] = permuteBits(u48, 56, combined, &des_pc2);
    }
    return subkeys;
}

fn desFeistel(r: u32, k: u48) u32 {
    const expanded = permuteBits(u48, 32, @as(u64, r), &des_e) ^ k;
    var s_out: u32 = 0;
    for (0..8) |box| {
        const shift: u6 = @intCast(42 - box * 6);
        const chunk: u6 = @truncate(expanded >> shift);
        const row: usize = (@as(usize, chunk & 0x20) >> 4) | @as(usize, chunk & 0x01);
        const col: usize = @as(usize, (chunk >> 1) & 0x0F);
        s_out = (s_out << 4) | @as(u32, des_sboxes[box][row * 16 + col]);
    }
    return permuteBits(u32, 32, @as(u64, s_out), &des_p);
}

/// Standard FIPS 46-3 single-block DES encryption (ECB).
pub fn desEncryptBlock(key: [8]u8, block: [8]u8) [8]u8 {
    const subkeys = desSubkeys(key);
    const input = std.mem.readInt(u64, &block, .big);
    const ip = permuteBits(u64, 64, input, &des_ip);
    var l: u32 = @intCast(ip >> 32);
    var r: u32 = @truncate(ip);
    for (0..16) |round| {
        const next_l = r;
        const next_r = l ^ desFeistel(r, subkeys[round]);
        l = next_l;
        r = next_r;
    }
    const pre_out: u64 = (@as(u64, r) << 32) | @as(u64, l);
    const fp = permuteBits(u64, 64, pre_out, &des_fp);
    var out: [8]u8 = undefined;
    std.mem.writeInt(u64, &out, fp, .big);
    return out;
}

/// Derives the 8-byte VNC DES key from a password per RFC 6143 §7.2.2:
/// truncates or NUL-pads to 8 bytes, then reverses the bit order of every byte.
pub fn vncDesKey(password: []const u8) [8]u8 {
    var key: [8]u8 = [_]u8{0} ** 8;
    const len = @min(password.len, 8);
    for (0..len) |i| {
        key[i] = @bitReverse(password[i]);
    }
    return key;
}

/// Computes the 16-byte RFB VNC Authentication response by encrypting both
/// 8-byte halves of the server's 16-byte challenge with the bit-reversed DES key.
pub fn vncEncryptChallenge(password: []const u8, challenge: [16]u8) [16]u8 {
    const key = vncDesKey(password);
    const lo = desEncryptBlock(key, challenge[0..8].*);
    const hi = desEncryptBlock(key, challenge[8..16].*);
    var out: [16]u8 = undefined;
    @memcpy(out[0..8], &lo);
    @memcpy(out[8..16], &hi);
    return out;
}

// ============================================================================
// RFB 3.8 / 3.7 / 3.3 Protocol Types & Encoders
// ============================================================================

pub const Error = error{
    InvalidProtocol,
    UnsupportedProtocol,
    SecurityRejected,
    UnsupportedSecurity,
    PasswordRequired,
    AuthFailed,
    InvalidServerInit,
    InvalidDimensions,
    FramebufferTooLarge,
    UnsupportedEncoding,
    InvalidMessage,
    ConnectionFailed,
    Timeout,
    Canceled,
    EndOfStream,
    BufferTooSmall,
    OutOfMemory,
};

pub const ProtocolVersion = struct {
    major: u16,
    minor: u16,

    pub const v3_3: ProtocolVersion = .{ .major = 3, .minor = 3 };
    pub const v3_7: ProtocolVersion = .{ .major = 3, .minor = 7 };
    pub const v3_8: ProtocolVersion = .{ .major = 3, .minor = 8 };

    pub fn parse(bytes: *const [12]u8) Error!ProtocolVersion {
        if (!std.mem.eql(u8, bytes[0..4], "RFB ") or bytes[7] != '.' or bytes[11] != '\n') {
            return error.InvalidProtocol;
        }
        const major = std.fmt.parseInt(u16, bytes[4..7], 10) catch return error.InvalidProtocol;
        const minor = std.fmt.parseInt(u16, bytes[8..11], 10) catch return error.InvalidProtocol;
        return .{ .major = major, .minor = minor };
    }

    pub fn negotiate(server: ProtocolVersion) Error!ProtocolVersion {
        if (server.major < 3) return error.UnsupportedProtocol;
        if (server.major > 3 or server.minor >= 8) return v3_8;
        if (server.minor == 7) return v3_7;
        return v3_3;
    }

    pub fn format(self: ProtocolVersion) [12]u8 {
        var out: [12]u8 = undefined;
        _ = std.fmt.bufPrint(&out, "RFB {d:0>3}.{d:0>3}\n", .{ self.major, self.minor }) catch unreachable;
        return out;
    }
};

pub const SecurityType = enum(u8) {
    invalid = 0,
    none = 1,
    vnc_auth = 2,
};

pub const Encoding = enum(i32) {
    raw = 0,
    copy_rect = 1,
    desktop_size = -223,
};

pub const ClientMessage = enum(u8) {
    set_pixel_format = 0,
    set_encodings = 2,
    framebuffer_update_request = 3,
    key_event = 4,
    pointer_event = 5,
    client_cut_text = 6,
};

pub const ServerMessage = enum(u8) {
    framebuffer_update = 0,
    set_colour_map_entries = 1,
    bell = 2,
    server_cut_text = 3,
};

/// Pixel byte layout in memory (4 bytes per pixel, opaque alpha = 0xFF).
/// - `.bgra8`: `[B, G, R, A]` matching Metal/GPU `bgra8_unorm` surfaces.
/// - `.rgba8`: `[R, G, B, A]` matching Native SDK `MediaSurfaceProducer.pushFrame`.
pub const PixelOrder = enum {
    bgra8,
    rgba8,
};

pub const PixelFormat = struct {
    bits_per_pixel: u8,
    depth: u8,
    big_endian: bool,
    true_colour: bool,
    red_max: u16,
    green_max: u16,
    blue_max: u16,
    red_shift: u8,
    green_shift: u8,
    blue_shift: u8,

    /// 32-bit little-endian BGRA8 (`[B, G, R, X]`) matching `bgra8_unorm`.
    pub const bgra8: PixelFormat = .{
        .bits_per_pixel = 32,
        .depth = 24,
        .big_endian = false,
        .true_colour = true,
        .red_max = 255,
        .green_max = 255,
        .blue_max = 255,
        .red_shift = 16,
        .green_shift = 8,
        .blue_shift = 0,
    };

    /// 32-bit little-endian RGBA8 (`[R, G, B, X]`) matching `MediaSurfaceProducer.pushFrame`.
    pub const rgba8: PixelFormat = .{
        .bits_per_pixel = 32,
        .depth = 24,
        .big_endian = false,
        .true_colour = true,
        .red_max = 255,
        .green_max = 255,
        .blue_max = 255,
        .red_shift = 0,
        .green_shift = 8,
        .blue_shift = 16,
    };

    pub fn forOrder(order: PixelOrder) PixelFormat {
        return switch (order) {
            .bgra8 => bgra8,
            .rgba8 => rgba8,
        };
    }

    pub fn encode(self: PixelFormat) [16]u8 {
        var out: [16]u8 = [_]u8{0} ** 16;
        out[0] = self.bits_per_pixel;
        out[1] = self.depth;
        out[2] = if (self.big_endian) 1 else 0;
        out[3] = if (self.true_colour) 1 else 0;
        std.mem.writeInt(u16, out[4..6], self.red_max, .big);
        std.mem.writeInt(u16, out[6..8], self.green_max, .big);
        std.mem.writeInt(u16, out[8..10], self.blue_max, .big);
        out[10] = self.red_shift;
        out[11] = self.green_shift;
        out[12] = self.blue_shift;
        return out;
    }

    pub fn decode(bytes: *const [16]u8) PixelFormat {
        return .{
            .bits_per_pixel = bytes[0],
            .depth = bytes[1],
            .big_endian = bytes[2] != 0,
            .true_colour = bytes[3] != 0,
            .red_max = std.mem.readInt(u16, bytes[4..6], .big),
            .green_max = std.mem.readInt(u16, bytes[6..8], .big),
            .blue_max = std.mem.readInt(u16, bytes[8..10], .big),
            .red_shift = bytes[10],
            .green_shift = bytes[11],
            .blue_shift = bytes[12],
        };
    }

    pub fn bytesPerPixel(self: PixelFormat) usize {
        return @max(@as(usize, 1), @as(usize, self.bits_per_pixel) / 8);
    }

    pub fn eql(self: PixelFormat, other: PixelFormat) bool {
        return self.bits_per_pixel == other.bits_per_pixel and
            self.depth == other.depth and
            self.big_endian == other.big_endian and
            self.true_colour == other.true_colour and
            self.red_max == other.red_max and
            self.green_max == other.green_max and
            self.blue_max == other.blue_max and
            self.red_shift == other.red_shift and
            self.green_shift == other.green_shift and
            self.blue_shift == other.blue_shift;
    }

    /// Decodes a single raw pixel in this format into `[B, G, R, 255]`.
    pub fn decodePixelBgra8(self: PixelFormat, raw: []const u8) [4]u8 {
        const rgba = self.decodePixelRgba8(raw);
        return .{ rgba[2], rgba[1], rgba[0], 0xFF };
    }

    /// Decodes a single raw pixel in this format into `[R, G, B, 255]`.
    pub fn decodePixelRgba8(self: PixelFormat, raw: []const u8) [4]u8 {
        const bpp = self.bytesPerPixel();
        if (raw.len < bpp) return .{ 0, 0, 0, 0xFF };
        const value: u32 = switch (bpp) {
            1 => raw[0],
            2 => if (self.big_endian)
                std.mem.readInt(u16, raw[0..2], .big)
            else
                std.mem.readInt(u16, raw[0..2], .little),
            4 => if (self.big_endian)
                std.mem.readInt(u32, raw[0..4], .big)
            else
                std.mem.readInt(u32, raw[0..4], .little),
            else => 0,
        };
        const r = scaleChannel(value, self.red_shift, self.red_max);
        const g = scaleChannel(value, self.green_shift, self.green_max);
        const b = scaleChannel(value, self.blue_shift, self.blue_max);
        return .{ r, g, b, 0xFF };
    }
};

fn scaleChannel(value: u32, shift: u8, max_val: u16) u8 {
    if (max_val == 0) return 0;
    const shifted = if (shift >= 32) 0 else (value >> @intCast(shift));
    const raw = shifted & @as(u32, max_val);
    if (max_val == 255) return @intCast(raw);
    return @intCast((raw * 255 + @as(u32, max_val) / 2) / @as(u32, max_val));
}

pub const RectHeader = struct {
    x: u16,
    y: u16,
    width: u16,
    height: u16,
    encoding: i32,

    pub fn decode(bytes: *const [12]u8) RectHeader {
        return .{
            .x = std.mem.readInt(u16, bytes[0..2], .big),
            .y = std.mem.readInt(u16, bytes[2..4], .big),
            .width = std.mem.readInt(u16, bytes[4..6], .big),
            .height = std.mem.readInt(u16, bytes[6..8], .big),
            .encoding = std.mem.readInt(i32, bytes[8..12], .big),
        };
    }

    pub fn encode(self: RectHeader) [12]u8 {
        var out: [12]u8 = undefined;
        std.mem.writeInt(u16, out[0..2], self.x, .big);
        std.mem.writeInt(u16, out[2..4], self.y, .big);
        std.mem.writeInt(u16, out[4..6], self.width, .big);
        std.mem.writeInt(u16, out[6..8], self.height, .big);
        std.mem.writeInt(i32, out[8..12], self.encoding, .big);
        return out;
    }
};

/// Common X11 keysym constants for RFB KeyEvent (RFC 6143 §7.5.4).
pub const Keysym = struct {
    pub const backspace: u32 = 0xFF08;
    pub const tab: u32 = 0xFF09;
    pub const @"return": u32 = 0xFF0D;
    pub const escape: u32 = 0xFF1B;
    pub const delete: u32 = 0xFFFF;
    pub const home: u32 = 0xFF50;
    pub const left: u32 = 0xFF51;
    pub const up: u32 = 0xFF52;
    pub const right: u32 = 0xFF53;
    pub const down: u32 = 0xFF54;
    pub const page_up: u32 = 0xFF55;
    pub const page_down: u32 = 0xFF56;
    pub const end: u32 = 0xFF57;
    pub const insert: u32 = 0xFF63;
    pub const f1: u32 = 0xFFBE;
    pub const f2: u32 = 0xFFBF;
    pub const f3: u32 = 0xFFC0;
    pub const f4: u32 = 0xFFC1;
    pub const f5: u32 = 0xFFC2;
    pub const f6: u32 = 0xFFC3;
    pub const f7: u32 = 0xFFC4;
    pub const f8: u32 = 0xFFC5;
    pub const f9: u32 = 0xFFC6;
    pub const f10: u32 = 0xFFC7;
    pub const f11: u32 = 0xFFC8;
    pub const f12: u32 = 0xFFC9;
    pub const shift_l: u32 = 0xFFE1;
    pub const shift_r: u32 = 0xFFE2;
    pub const control_l: u32 = 0xFFE3;
    pub const control_r: u32 = 0xFFE4;
    pub const alt_l: u32 = 0xFFE9;
    pub const alt_r: u32 = 0xFFEA;
    pub const super_l: u32 = 0xFFEB;
    pub const super_r: u32 = 0xFFEC;

    /// Converts a Unicode codepoint to an X11 keysym (Latin-1 maps 1:1;
    /// higher codepoints use `0x01000000 | codepoint`).
    pub fn fromCodepoint(cp: u21) u32 {
        return switch (cp) {
            '\n', '\r' => @"return",
            '\t' => tab,
            0x08 => backspace,
            0x1B => escape,
            0x7F => delete,
            0x20...0x7E, 0xA0...0xFF => @as(u32, cp),
            else => 0x0100_0000 | @as(u32, cp),
        };
    }
};

/// Pointer button mask bits per RFC 6143 §7.5.5.
pub const PointerButton = struct {
    pub const left: u8 = 1 << 0;
    pub const middle: u8 = 1 << 1;
    pub const right: u8 = 1 << 2;
    pub const wheel_up: u8 = 1 << 3;
    pub const wheel_down: u8 = 1 << 4;
};

pub fn encodeSetPixelFormat(pf: PixelFormat) [20]u8 {
    var out: [20]u8 = [_]u8{0} ** 20;
    out[0] = @intFromEnum(ClientMessage.set_pixel_format);
    const encoded = pf.encode();
    @memcpy(out[4..20], &encoded);
    return out;
}

pub fn encodeSetEncodings(encodings: []const Encoding, out: []u8) Error![]u8 {
    const needed = 4 + encodings.len * 4;
    if (out.len < needed) return error.BufferTooSmall;
    out[0] = @intFromEnum(ClientMessage.set_encodings);
    out[1] = 0;
    std.mem.writeInt(u16, out[2..4], @intCast(encodings.len), .big);
    for (encodings, 0..) |enc, i| {
        const off = 4 + i * 4;
        std.mem.writeInt(i32, out[off..][0..4], @intFromEnum(enc), .big);
    }
    return out[0..needed];
}

pub fn encodeFramebufferUpdateRequest(incremental: bool, x: u16, y: u16, width: u16, height: u16) [10]u8 {
    var out: [10]u8 = undefined;
    out[0] = @intFromEnum(ClientMessage.framebuffer_update_request);
    out[1] = if (incremental) 1 else 0;
    std.mem.writeInt(u16, out[2..4], x, .big);
    std.mem.writeInt(u16, out[4..6], y, .big);
    std.mem.writeInt(u16, out[6..8], width, .big);
    std.mem.writeInt(u16, out[8..10], height, .big);
    return out;
}

pub fn encodeKeyEvent(down: bool, keysym: u32) [8]u8 {
    var out: [8]u8 = [_]u8{0} ** 8;
    out[0] = @intFromEnum(ClientMessage.key_event);
    out[1] = if (down) 1 else 0;
    std.mem.writeInt(u32, out[4..8], keysym, .big);
    return out;
}

pub fn encodePointerEvent(button_mask: u8, x: u16, y: u16) [6]u8 {
    var out: [6]u8 = undefined;
    out[0] = @intFromEnum(ClientMessage.pointer_event);
    out[1] = button_mask;
    std.mem.writeInt(u16, out[2..4], x, .big);
    std.mem.writeInt(u16, out[4..6], y, .big);
    return out;
}

pub fn encodeClientCutText(allocator: std.mem.Allocator, text: []const u8) Error![]u8 {
    const clamped = text[0..@min(text.len, max_clipboard_bytes)];
    const buf = allocator.alloc(u8, 8 + clamped.len) catch return error.OutOfMemory;
    buf[0] = @intFromEnum(ClientMessage.client_cut_text);
    buf[1] = 0;
    buf[2] = 0;
    buf[3] = 0;
    std.mem.writeInt(u32, buf[4..8], @intCast(clamped.len), .big);
    @memcpy(buf[8..], clamped);
    return buf;
}

// ============================================================================
// Double-Buffered Pixel Framebuffer (BGRA8 / RGBA8 -> Native SDK media-surface)
// ============================================================================

/// Swizzles tightly-packed 4-byte pixels between BGRA8 and RGBA8 (swaps bytes
/// 0 and 2, forcing alpha byte 3 to 0xFF). Safe when `dst.ptr == src.ptr`.
pub fn swizzleBgraRgba(dst: []u8, src: []const u8) void {
    const len = @min(dst.len, src.len) & ~@as(usize, 3);
    var i: usize = 0;
    while (i < len) : (i += 4) {
        const c0 = src[i + 0];
        const c1 = src[i + 1];
        const c2 = src[i + 2];
        dst[i + 0] = c2;
        dst[i + 1] = c1;
        dst[i + 2] = c0;
        dst[i + 3] = 0xFF;
    }
}

/// Double-buffered 32-bit pixel framebuffer.
///
/// The VNC worker writes Raw and CopyRect updates into `back` (which always
/// holds the complete, authoritative desktop state for incremental updates),
/// then calls `publish()` to atomically copy `back -> front` under `mutex`
/// and bump `generation`. Readers (e.g. `MediaSurfaceProducer.pushFrame`) read
/// `front` without ever seeing a half-decoded rectangle.
pub const Framebuffer = struct {
    allocator: std.mem.Allocator,
    mutex: std.atomic.Mutex = .unlocked,
    width: u16 = 0,
    height: u16 = 0,
    pixel_order: PixelOrder = .bgra8,
    back: []u8 = &.{},
    front: []u8 = &.{},
    scratch_rgba: []u8 = &.{},
    generation: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, pixel_order: PixelOrder) Framebuffer {
        return .{
            .allocator = allocator,
            .pixel_order = pixel_order,
        };
    }

    pub fn deinit(self: *Framebuffer) void {
        lockSpin(&self.mutex);
        defer self.mutex.unlock();
        if (self.back.len > 0) self.allocator.free(self.back);
        if (self.front.len > 0) self.allocator.free(self.front);
        if (self.scratch_rgba.len > 0) self.allocator.free(self.scratch_rgba);
        self.back = &.{};
        self.front = &.{};
        self.scratch_rgba = &.{};
        self.width = 0;
        self.height = 0;
    }

    pub fn byteLen(width: u16, height: u16) Error!usize {
        if (width == 0 or height == 0) return error.InvalidDimensions;
        const pixels = std.math.mul(usize, @as(usize, width), @as(usize, height)) catch return error.FramebufferTooLarge;
        const bytes = std.math.mul(usize, pixels, 4) catch return error.FramebufferTooLarge;
        if (bytes > max_framebuffer_bytes) return error.FramebufferTooLarge;
        return bytes;
    }

    /// Resizes both back and front buffers, clearing to opaque black.
    pub fn resize(self: *Framebuffer, width: u16, height: u16) Error!void {
        const bytes = try byteLen(width, height);
        const new_back = self.allocator.alloc(u8, bytes) catch return error.OutOfMemory;
        errdefer self.allocator.free(new_back);
        const new_front = self.allocator.alloc(u8, bytes) catch return error.OutOfMemory;
        errdefer self.allocator.free(new_front);

        // Clear to opaque black (0, 0, 0, 255).
        @memset(new_back, 0);
        var i: usize = 3;
        while (i < bytes) : (i += 4) new_back[i] = 0xFF;
        @memcpy(new_front, new_back);

        lockSpin(&self.mutex);
        defer self.mutex.unlock();
        if (self.back.len > 0) self.allocator.free(self.back);
        if (self.front.len > 0) self.allocator.free(self.front);
        if (self.scratch_rgba.len > 0) {
            self.allocator.free(self.scratch_rgba);
            self.scratch_rgba = &.{};
        }
        self.back = new_back;
        self.front = new_front;
        self.width = width;
        self.height = height;
        self.generation +%= 1;
    }

    /// Blits a Raw rectangle encoded in `src_format` into `back` at `(x, y, w, h)`.
    /// Pixels outside framebuffer bounds are safely clipped.
    pub fn blitRaw(
        self: *Framebuffer,
        x: u16,
        y: u16,
        w: u16,
        h: u16,
        src_format: PixelFormat,
        src_bytes: []const u8,
    ) Error!void {
        const bpp = src_format.bytesPerPixel();
        const expected = std.math.mul(usize, std.math.mul(usize, w, h) catch return error.InvalidDimensions, bpp) catch return error.InvalidDimensions;
        if (src_bytes.len < expected) return error.InvalidMessage;
        if (w == 0 or h == 0 or self.width == 0 or self.height == 0) return;

        const fb_w: usize = self.width;
        const fb_h: usize = self.height;
        const dst_x: usize = x;
        const dst_y: usize = y;
        if (dst_x >= fb_w or dst_y >= fb_h) return;

        const copy_w = @min(@as(usize, w), fb_w - dst_x);
        const copy_h = @min(@as(usize, h), fb_h - dst_y);
        const src_stride = @as(usize, w) * bpp;
        const dst_stride = fb_w * 4;

        const target_fmt = PixelFormat.forOrder(self.pixel_order);
        const fast_match = src_format.eql(target_fmt);

        var row: usize = 0;
        while (row < copy_h) : (row += 1) {
            const src_row = src_bytes[row * src_stride ..][0 .. copy_w * bpp];
            const dst_off = (dst_y + row) * dst_stride + dst_x * 4;
            const dst_row = self.back[dst_off..][0 .. copy_w * 4];
            if (fast_match) {
                @memcpy(dst_row, src_row);
                var p: usize = 3;
                while (p < dst_row.len) : (p += 4) dst_row[p] = 0xFF;
            } else {
                var col: usize = 0;
                while (col < copy_w) : (col += 1) {
                    const px = switch (self.pixel_order) {
                        .bgra8 => src_format.decodePixelBgra8(src_row[col * bpp ..][0..bpp]),
                        .rgba8 => src_format.decodePixelRgba8(src_row[col * bpp ..][0..bpp]),
                    };
                    @memcpy(dst_row[col * 4 ..][0..4], &px);
                }
            }
        }
    }

    /// Overlap-safe CopyRect blit within `back` from `(src_x, src_y)` to
    /// `(dst_x, dst_y)` of size `(w, h)`.
    pub fn blitCopyRect(self: *Framebuffer, src_x: u16, src_y: u16, dst_x: u16, dst_y: u16, w: u16, h: u16) void {
        if (w == 0 or h == 0 or self.width == 0 or self.height == 0) return;
        const fb_w: usize = self.width;
        const fb_h: usize = self.height;
        if (src_x >= fb_w or src_y >= fb_h or dst_x >= fb_w or dst_y >= fb_h) return;

        const max_src_w = fb_w - @as(usize, src_x);
        const max_dst_w = fb_w - @as(usize, dst_x);
        const max_src_h = fb_h - @as(usize, src_y);
        const max_dst_h = fb_h - @as(usize, dst_y);
        const copy_w = @min(@as(usize, w), @min(max_src_w, max_dst_w));
        const copy_h = @min(@as(usize, h), @min(max_src_h, max_dst_h));
        if (copy_w == 0 or copy_h == 0) return;

        const stride = fb_w * 4;
        const row_bytes = copy_w * 4;

        if (dst_y > src_y) {
            // Copy bottom-to-top to prevent overwriting unread source rows.
            var row: usize = copy_h;
            while (row > 0) {
                row -= 1;
                const s_off = (@as(usize, src_y) + row) * stride + @as(usize, src_x) * 4;
                const d_off = (@as(usize, dst_y) + row) * stride + @as(usize, dst_x) * 4;
                copyRowOverlapSafe(self.back[d_off..][0..row_bytes], self.back[s_off..][0..row_bytes], dst_x > src_x);
            }
        } else {
            var row: usize = 0;
            while (row < copy_h) : (row += 1) {
                const s_off = (@as(usize, src_y) + row) * stride + @as(usize, src_x) * 4;
                const d_off = (@as(usize, dst_y) + row) * stride + @as(usize, dst_x) * 4;
                copyRowOverlapSafe(self.back[d_off..][0..row_bytes], self.back[s_off..][0..row_bytes], dst_x > src_x);
            }
        }
    }

    fn copyRowOverlapSafe(dst: []u8, src: []const u8, backwards: bool) void {
        if (backwards) {
            std.mem.copyBackwards(u8, dst, src);
        } else {
            std.mem.copyForwards(u8, dst, src);
        }
    }

    /// Publishes the completed `back` frame into `front` under lock and bumps
    /// `generation`.
    pub fn publish(self: *Framebuffer) u64 {
        lockSpin(&self.mutex);
        defer self.mutex.unlock();
        if (self.front.len == self.back.len and self.front.len > 0) {
            @memcpy(self.front, self.back);
        }
        self.generation +%= 1;
        return self.generation;
    }

    pub const Snapshot = struct {
        width: u16,
        height: u16,
        generation: u64,
        pixel_order: PixelOrder,
        pixels: []u8,

        pub fn deinit(self: *Snapshot, allocator: std.mem.Allocator) void {
            if (self.pixels.len > 0) allocator.free(self.pixels);
            self.pixels = &.{};
        }
    };

    /// Returns a thread-safe owned copy of the published front buffer in its
    /// native pixel order (`bgra8` or `rgba8`).
    pub fn copyFront(self: *Framebuffer, allocator: std.mem.Allocator) Error!Snapshot {
        lockSpin(&self.mutex);
        defer self.mutex.unlock();
        const pixels = if (self.front.len > 0)
            allocator.dupe(u8, self.front) catch return error.OutOfMemory
        else
            &.{};
        return .{
            .width = self.width,
            .height = self.height,
            .generation = self.generation,
            .pixel_order = self.pixel_order,
            .pixels = pixels,
        };
    }

    /// Returns a thread-safe owned copy of the published front buffer in
    /// straight-alpha RGBA8 format (ready for `MediaSurfaceProducer.pushFrame`).
    pub fn copyFrontRgba8(self: *Framebuffer, allocator: std.mem.Allocator) Error!Snapshot {
        lockSpin(&self.mutex);
        defer self.mutex.unlock();
        const pixels = if (self.front.len > 0) blk: {
            const out = allocator.alloc(u8, self.front.len) catch return error.OutOfMemory;
            if (self.pixel_order == .rgba8) {
                @memcpy(out, self.front);
            } else {
                swizzleBgraRgba(out, self.front);
            }
            break :blk out;
        } else &.{};
        return .{
            .width = self.width,
            .height = self.height,
            .generation = self.generation,
            .pixel_order = .rgba8,
            .pixels = pixels,
        };
    }

    /// Pushes the published front buffer directly into any producer exposing
    /// `pushFrame(width: usize, height: usize, rgba8: []const u8) anyerror!void`
    /// (such as `native_sdk.MediaSurfaceProducer`). Returns `true` if a frame
    /// was pushed.
    pub fn pushToMediaSurface(self: *Framebuffer, producer: anytype) anyerror!bool {
        lockSpin(&self.mutex);
        if (self.width == 0 or self.height == 0 or self.front.len == 0) {
            self.mutex.unlock();
            return false;
        }
        const w: usize = self.width;
        const h: usize = self.height;
        const bytes = self.front.len;
        if (self.pixel_order == .rgba8) {
            if (self.scratch_rgba.len != bytes) {
                if (self.scratch_rgba.len > 0) self.allocator.free(self.scratch_rgba);
                self.scratch_rgba = self.allocator.alloc(u8, bytes) catch {
                    self.mutex.unlock();
                    return error.OutOfMemory;
                };
            }
            @memcpy(self.scratch_rgba, self.front);
        } else {
            if (self.scratch_rgba.len != bytes) {
                if (self.scratch_rgba.len > 0) self.allocator.free(self.scratch_rgba);
                self.scratch_rgba = self.allocator.alloc(u8, bytes) catch {
                    self.mutex.unlock();
                    return error.OutOfMemory;
                };
            }
            swizzleBgraRgba(self.scratch_rgba, self.front);
        }
        const payload = self.scratch_rgba[0..bytes];
        self.mutex.unlock();
        try producer.pushFrame(w, h, payload);
        return true;
    }

    /// Reads one pixel `[c0, c1, c2, c3]` from the published front buffer.
    pub fn frontPixel(self: *Framebuffer, x: u16, y: u16) ?[4]u8 {
        lockSpin(&self.mutex);
        defer self.mutex.unlock();
        if (x >= self.width or y >= self.height) return null;
        const off = (@as(usize, y) * @as(usize, self.width) + @as(usize, x)) * 4;
        if (off + 4 > self.front.len) return null;
        return self.front[off..][0..4].*;
    }
};

// ============================================================================
// Transport Layer: SSH direct-tcpip Channel, Direct TCP Socket, Memory Pipe
// ============================================================================

pub const TcpSocket = struct {
    fd: SocketHandle,
    open: bool = true,

    pub fn connect(io: std.Io, host: []const u8, port: u16, timeout_ms: u64, stop: ?*const std.atomic.Value(bool)) Error!TcpSocket {
        const addr = resolveHost(io, host, port) catch return error.ConnectionFailed;
        const deadline = deadlineFromNow(io, timeout_ms);
        if (comptime is_windows) {
            return connectWindows(io, addr, deadline, stop);
        } else {
            const family = std.Io.Threaded.posixAddressFamily(&addr);
            const fd = ssh.c.socket(family, ssh.c.SOCK_STREAM, 0);
            if (fd < 0) return error.ConnectionFailed;
            errdefer _ = ssh.c.close(fd);
            try setSocketNonBlocking(fd);
            var storage: std.Io.Threaded.PosixAddress = undefined;
            const length = std.Io.Threaded.addressToPosix(&addr, &storage);
            const rc = ssh.c.connect(fd, @ptrCast(&storage.any), length);
            if (rc != 0) {
                switch (std.posix.errno(rc)) {
                    .INPROGRESS, .AGAIN, .INTR => {},
                    else => return error.ConnectionFailed,
                }
                while (true) {
                    if (stop) |flag| if (flag.load(.acquire)) return error.Canceled;
                    if (nowNs(io) >= deadline) return error.Timeout;
                    var pfd = ssh.c.struct_pollfd{ .fd = fd, .events = ssh.c.POLLOUT, .revents = 0 };
                    const ready = ssh.c.poll(&pfd, 1, @intCast(poll_interval_ms));
                    if (ready < 0) {
                        if (std.posix.errno(ready) == .INTR) continue;
                        return error.ConnectionFailed;
                    }
                    if (ready == 0) continue;
                    var so_err: c_int = 0;
                    var so_len: ssh.c.socklen_t = @sizeOf(c_int);
                    if (ssh.c.getsockopt(fd, ssh.c.SOL_SOCKET, ssh.c.SO_ERROR, &so_err, &so_len) != 0 or so_err != 0) {
                        return error.ConnectionFailed;
                    }
                    break;
                }
            }
            return .{ .fd = fd, .open = true };
        }
    }

    fn connectWindows(io: std.Io, addr: std.Io.net.IpAddress, deadline: i128, stop: ?*const std.atomic.Value(bool)) Error!TcpSocket {
        const family: c_int = switch (addr) {
            .ip4 => ssh.c.AF_INET,
            .ip6 => ssh.c.AF_INET6,
        };
        const fd = ssh.c.socket(family, ssh.c.SOCK_STREAM, ssh.c.IPPROTO_TCP);
        if (fd == ssh.c.INVALID_SOCKET) return error.ConnectionFailed;
        const handle: SocketHandle = @intCast(fd);
        errdefer closeSocketHandle(handle);
        try setSocketNonBlocking(handle);

        const rc: c_int = switch (addr) {
            .ip4 => |v| blk: {
                const sa = std.os.windows.ws2_32.sockaddr.in{
                    .port = std.mem.nativeToBig(u16, v.port),
                    .addr = @bitCast(v.bytes),
                };
                break :blk ssh.c.connect(@intCast(fd), @ptrCast(&sa), @sizeOf(@TypeOf(sa)));
            },
            .ip6 => |v| blk: {
                const sa = std.os.windows.ws2_32.sockaddr.in6{
                    .port = std.mem.nativeToBig(u16, v.port),
                    .flowinfo = 0,
                    .addr = v.bytes,
                    .scope_id = 0,
                };
                break :blk ssh.c.connect(@intCast(fd), @ptrCast(&sa), @sizeOf(@TypeOf(sa)));
            },
        };
        if (rc == -1) {
            const code = ssh.c.WSAGetLastError();
            if (code != ssh.c.WSAEWOULDBLOCK and code != ssh.c.WSAEINPROGRESS) return error.ConnectionFailed;
            while (true) {
                if (stop) |flag| if (flag.load(.acquire)) return error.Canceled;
                if (nowNs(io) >= deadline) return error.Timeout;
                var pfd = ssh.c.WSAPOLLFD{ .fd = @intCast(fd), .events = ssh.c.POLLWRNORM, .revents = 0 };
                const ready = ssh.c.WSAPoll(&pfd, 1, @intCast(poll_interval_ms));
                if (ready == -1) return error.ConnectionFailed;
                if (ready == 0) continue;
                var so_err: c_int = 0;
                var so_len: c_int = @sizeOf(c_int);
                if (ssh.c.getsockopt(@intCast(fd), ssh.c.SOL_SOCKET, ssh.c.SO_ERROR, @ptrCast(&so_err), &so_len) != 0 or so_err != 0) {
                    return error.ConnectionFailed;
                }
                break;
            }
        }
        return .{ .fd = handle, .open = true };
    }

    pub fn close(self: *TcpSocket) void {
        if (self.open) {
            closeSocketHandle(self.fd);
            self.open = false;
        }
    }

    pub fn readNonBlocking(self: *TcpSocket, buf: []u8) ssh.Channel.ReadResult {
        if (!self.open) return .eof;
        if (comptime is_windows) {
            const n = ssh.c.recv(@intCast(self.fd), buf.ptr, @intCast(buf.len), 0);
            if (n > 0) return .{ .data = @intCast(n) };
            if (n == 0) return .eof;
            const code = ssh.c.WSAGetLastError();
            return if (code == ssh.c.WSAEWOULDBLOCK) .again else .eof;
        } else {
            const n = ssh.c.recv(self.fd, buf.ptr, buf.len, 0);
            if (n > 0) return .{ .data = @intCast(n) };
            if (n == 0) return .eof;
            return switch (std.posix.errno(n)) {
                .AGAIN, .INTR => .again,
                else => .eof,
            };
        }
    }

    pub fn writeNonBlocking(self: *TcpSocket, data: []const u8) isize {
        if (!self.open) return -1;
        return socketWriteNoSigpipe(self.fd, data);
    }
};

/// In-memory byte transport for deterministic RFB protocol unit tests.
pub const MemoryTransport = struct {
    allocator: std.mem.Allocator,
    rx: []const u8,
    rx_pos: usize = 0,
    tx: std.ArrayList(u8) = .empty,
    /// When true, reaching the end of `rx` returns `.again` instead of `.eof`.
    non_eof_at_end: bool = false,

    pub fn init(allocator: std.mem.Allocator, rx: []const u8) MemoryTransport {
        return .{ .allocator = allocator, .rx = rx };
    }

    pub fn deinit(self: *MemoryTransport) void {
        self.tx.deinit(self.allocator);
    }

    pub fn written(self: *const MemoryTransport) []const u8 {
        return self.tx.items;
    }

    pub fn readNonBlocking(self: *MemoryTransport, buf: []u8) ssh.Channel.ReadResult {
        if (self.rx_pos >= self.rx.len) {
            return if (self.non_eof_at_end) .again else .eof;
        }
        const avail = @min(buf.len, self.rx.len - self.rx_pos);
        @memcpy(buf[0..avail], self.rx[self.rx_pos..][0..avail]);
        self.rx_pos += avail;
        return .{ .data = avail };
    }

    pub fn writeNonBlocking(self: *MemoryTransport, data: []const u8) isize {
        self.tx.appendSlice(self.allocator, data) catch return -1;
        return @intCast(data.len);
    }
};

/// Unified VNC byte-stream transport over an SSH `direct-tcpip` tunnel,
/// direct TCP socket, or in-memory test pipe.
pub const Transport = union(enum) {
    ssh_channel: struct {
        channel: *ssh.Channel,
        owns_channel: bool = true,
    },
    tcp: TcpSocket,
    memory: *MemoryTransport,

    /// Opens an SSH `direct-tcpip` forwarded channel to `remote_host:remote_port`
    /// using `libssh2_channel_direct_tcpip_ex` on the connected SSH session.
    pub fn openSshTunnel(session: *ssh.Session, io: std.Io, remote_host: []const u8, remote_port: u16) Error!Transport {
        const ch = session.openTunnel(io, remote_host, remote_port) catch |err| return switch (err) {
            error.Timeout => error.Timeout,
            error.Canceled => error.Canceled,
            else => error.ConnectionFailed,
        };
        return .{ .ssh_channel = .{ .channel = ch, .owns_channel = true } };
    }

    /// Opens a direct TCP connection (useful for local VNC servers or tests).
    pub fn openTcp(io: std.Io, host: []const u8, port: u16, timeout_ms: u64, stop: ?*const std.atomic.Value(bool)) Error!Transport {
        return .{ .tcp = try TcpSocket.connect(io, host, port, timeout_ms, stop) };
    }

    pub fn fromMemory(mem: *MemoryTransport) Transport {
        return .{ .memory = mem };
    }

    pub fn close(self: *Transport, io: std.Io) void {
        switch (self.*) {
            .ssh_channel => |*sc| {
                if (sc.owns_channel) {
                    sc.channel.close(io);
                    sc.owns_channel = false;
                }
            },
            .tcp => |*sock| sock.close(),
            .memory => {},
        }
    }

    pub fn readNonBlocking(self: *Transport, buf: []u8) ssh.Channel.ReadResult {
        return switch (self.*) {
            .ssh_channel => |sc| sc.channel.readOpenStream(buf),
            .tcp => |*sock| sock.readNonBlocking(buf),
            .memory => |mem| mem.readNonBlocking(buf),
        };
    }

    pub fn writeAll(self: *Transport, io: std.Io, data: []const u8, timeout_ms: u64, stop: ?*const std.atomic.Value(bool)) Error!void {
        const deadline = deadlineFromNow(io, timeout_ms);
        var off: usize = 0;
        while (off < data.len) {
            if (stop) |flag| if (flag.load(.acquire)) return error.Canceled;
            switch (self.*) {
                .ssh_channel => |sc| {
                    const n = sc.channel.write(data[off..]);
                    if (n > 0) {
                        off += n;
                        continue;
                    }
                    if (nowNs(io) >= deadline) return error.Timeout;
                    sleepPoll(io);
                },
                .tcp => |*sock| {
                    const rc = sock.writeNonBlocking(data[off..]);
                    if (rc > 0) {
                        off += @intCast(rc);
                        continue;
                    }
                    if (rc == 0 or (rc < 0 and isWouldBlockWrite(rc))) {
                        if (nowNs(io) >= deadline) return error.Timeout;
                        sleepPoll(io);
                        continue;
                    }
                    return error.EndOfStream;
                },
                .memory => |mem| {
                    const rc = mem.writeNonBlocking(data[off..]);
                    if (rc < 0) return error.OutOfMemory;
                    off += @intCast(rc);
                },
            }
        }
    }

    pub fn readExact(self: *Transport, io: std.Io, out: []u8, timeout_ms: u64, stop: ?*const std.atomic.Value(bool)) Error!void {
        const deadline = deadlineFromNow(io, timeout_ms);
        var got: usize = 0;
        while (got < out.len) {
            if (stop) |flag| if (flag.load(.acquire)) return error.Canceled;
            switch (self.readNonBlocking(out[got..])) {
                .data => |n| got += n,
                .eof => return error.EndOfStream,
                .again => {
                    if (nowNs(io) >= deadline) return error.Timeout;
                    sleepPoll(io);
                },
            }
        }
    }

    pub fn drainExact(self: *Transport, io: std.Io, count: usize, timeout_ms: u64, stop: ?*const std.atomic.Value(bool)) Error!void {
        var scratch: [1024]u8 = undefined;
        var remaining = count;
        while (remaining > 0) {
            const chunk = @min(remaining, scratch.len);
            try self.readExact(io, scratch[0..chunk], timeout_ms, stop);
            remaining -= chunk;
        }
    }
};

// ============================================================================
// RFB 3.8 VNC Client
// ============================================================================

pub const VncConfig = struct {
    remote_host: []const u8 = "127.0.0.1",
    remote_port: u16 = 5900,
    password: ?[]const u8 = null,
    shared: bool = true,
    pixel_order: PixelOrder = .bgra8,
    handshake_timeout_ms: u64 = 15_000,
    io_timeout_ms: u64 = 10_000,
};

pub const ServerEvent = enum {
    none,
    framebuffer_update,
    desktop_resized,
    bell,
    server_cut_text,
    colour_map,
    eof,
};

pub const VncClient = struct {
    allocator: std.mem.Allocator,
    transport: Transport,
    framebuffer: Framebuffer,
    config: VncConfig,
    stop: ?*const std.atomic.Value(bool) = null,
    protocol_version: ProtocolVersion = ProtocolVersion.v3_8,
    security_type: SecurityType = .none,
    pixel_format: PixelFormat = PixelFormat.bgra8,
    desktop_name_buf: [max_desktop_name_bytes]u8 = [_]u8{0} ** max_desktop_name_bytes,
    desktop_name_len: usize = 0,
    security_reason_buf: [max_security_reason_bytes]u8 = [_]u8{0} ** max_security_reason_bytes,
    security_reason_len: usize = 0,
    clipboard_mutex: std.atomic.Mutex = .unlocked,
    clipboard: []u8 = &.{},
    clipboard_seq: u64 = 0,
    bell_count: u64 = 0,
    frames_received: u64 = 0,
    rects_received: u64 = 0,
    raw_scratch: []u8 = &.{},

    /// Performs the complete RFB 3.8/3.7/3.3 handshake, security negotiation,
    /// ClientInit/ServerInit, SetPixelFormat, SetEncodings, and sends the
    /// initial full FramebufferUpdateRequest.
    pub fn connect(
        allocator: std.mem.Allocator,
        io: std.Io,
        transport: Transport,
        config: VncConfig,
        stop: ?*const std.atomic.Value(bool),
    ) Error!VncClient {
        var client = VncClient{
            .allocator = allocator,
            .transport = transport,
            .framebuffer = Framebuffer.init(allocator, config.pixel_order),
            .config = config,
            .stop = stop,
            .pixel_format = PixelFormat.forOrder(config.pixel_order),
        };
        errdefer client.deinit(io);

        // 1. ProtocolVersion handshake.
        var server_ver_bytes: [12]u8 = undefined;
        try client.transport.readExact(io, &server_ver_bytes, config.handshake_timeout_ms, stop);
        const server_ver = try ProtocolVersion.parse(&server_ver_bytes);
        const chosen_ver = try ProtocolVersion.negotiate(server_ver);
        client.protocol_version = chosen_ver;
        const client_ver_bytes = chosen_ver.format();
        try client.transport.writeAll(io, &client_ver_bytes, config.handshake_timeout_ms, stop);

        // 2. Security negotiation.
        try client.negotiateSecurity(io);

        // 3. ClientInit.
        const init_msg = [1]u8{if (config.shared) 1 else 0};
        try client.transport.writeAll(io, &init_msg, config.handshake_timeout_ms, stop);

        // 4. ServerInit.
        var srv_init: [24]u8 = undefined;
        try client.transport.readExact(io, &srv_init, config.handshake_timeout_ms, stop);
        const fb_width = std.mem.readInt(u16, srv_init[0..2], .big);
        const fb_height = std.mem.readInt(u16, srv_init[2..4], .big);
        _ = PixelFormat.decode(srv_init[4..20]);
        const name_len = std.mem.readInt(u32, srv_init[20..24], .big);
        const keep_len = @min(@as(usize, name_len), client.desktop_name_buf.len);
        if (keep_len > 0) {
            try client.transport.readExact(io, client.desktop_name_buf[0..keep_len], config.handshake_timeout_ms, stop);
        }
        client.desktop_name_len = keep_len;
        if (name_len > keep_len) {
            try client.transport.drainExact(io, name_len - keep_len, config.handshake_timeout_ms, stop);
        }
        try client.framebuffer.resize(fb_width, fb_height);

        // 5. SetPixelFormat (32-bit BGRA8 or RGBA8 matching config.pixel_order).
        client.pixel_format = PixelFormat.forOrder(config.pixel_order);
        const pf_msg = encodeSetPixelFormat(client.pixel_format);
        try client.transport.writeAll(io, &pf_msg, config.handshake_timeout_ms, stop);

        // 6. SetEncodings (CopyRect, Raw, DesktopSize).
        const encodings = [_]Encoding{ .copy_rect, .raw, .desktop_size };
        var enc_buf: [32]u8 = undefined;
        const enc_msg = try encodeSetEncodings(&encodings, &enc_buf);
        try client.transport.writeAll(io, enc_msg, config.handshake_timeout_ms, stop);

        // 7. Initial full FramebufferUpdateRequest.
        try client.requestFullUpdate(io);

        return client;
    }

    fn negotiateSecurity(self: *VncClient, io: std.Io) Error!void {
        const timeout = self.config.handshake_timeout_ms;
        if (self.protocol_version.major == 3 and self.protocol_version.minor == 3) {
            var sec_buf: [4]u8 = undefined;
            try self.transport.readExact(io, &sec_buf, timeout, self.stop);
            const sec_type = std.mem.readInt(u32, &sec_buf, .big);
            switch (sec_type) {
                0 => {
                    try self.readSecurityReason(io);
                    return error.SecurityRejected;
                },
                1 => {
                    self.security_type = .none;
                    return;
                },
                2 => {
                    self.security_type = .vnc_auth;
                    try self.performVncAuth(io);
                    try self.readSecurityResult(io, false);
                    return;
                },
                else => return error.UnsupportedSecurity,
            }
        }

        // RFB 3.7 / 3.8 security types list.
        var count_buf: [1]u8 = undefined;
        try self.transport.readExact(io, &count_buf, timeout, self.stop);
        const num_types = count_buf[0];
        if (num_types == 0) {
            try self.readSecurityReason(io);
            return error.SecurityRejected;
        }
        var types_buf: [256]u8 = undefined;
        const offered = types_buf[0..num_types];
        try self.transport.readExact(io, offered, timeout, self.stop);

        var has_none = false;
        var has_vnc_auth = false;
        for (offered) |t| {
            if (t == @intFromEnum(SecurityType.none)) has_none = true;
            if (t == @intFromEnum(SecurityType.vnc_auth)) has_vnc_auth = true;
        }

        const chosen: SecurityType = if (self.config.password != null and has_vnc_auth)
            .vnc_auth
        else if (has_none)
            .none
        else if (has_vnc_auth)
            return error.PasswordRequired
        else
            return error.UnsupportedSecurity;

        self.security_type = chosen;
        const reply = [1]u8{@intFromEnum(chosen)};
        try self.transport.writeAll(io, &reply, timeout, self.stop);

        switch (chosen) {
            .none => {
                // RFB 3.8 always sends SecurityResult even for SecurityType.none.
                if (self.protocol_version.minor >= 8) {
                    try self.readSecurityResult(io, true);
                }
            },
            .vnc_auth => {
                try self.performVncAuth(io);
                try self.readSecurityResult(io, self.protocol_version.minor >= 8);
            },
            .invalid => return error.SecurityRejected,
        }
    }

    fn performVncAuth(self: *VncClient, io: std.Io) Error!void {
        const password = self.config.password orelse return error.PasswordRequired;
        var challenge: [16]u8 = undefined;
        try self.transport.readExact(io, &challenge, self.config.handshake_timeout_ms, self.stop);
        const response = vncEncryptChallenge(password, challenge);
        try self.transport.writeAll(io, &response, self.config.handshake_timeout_ms, self.stop);
    }

    fn readSecurityResult(self: *VncClient, io: std.Io, has_reason_on_fail: bool) Error!void {
        var res_buf: [4]u8 = undefined;
        try self.transport.readExact(io, &res_buf, self.config.handshake_timeout_ms, self.stop);
        const status = std.mem.readInt(u32, &res_buf, .big);
        if (status == 0) return;
        if (has_reason_on_fail) {
            self.readSecurityReason(io) catch {};
        }
        return error.AuthFailed;
    }

    fn readSecurityReason(self: *VncClient, io: std.Io) Error!void {
        var len_buf: [4]u8 = undefined;
        try self.transport.readExact(io, &len_buf, self.config.handshake_timeout_ms, self.stop);
        const len = std.mem.readInt(u32, &len_buf, .big);
        const keep = @min(@as(usize, len), self.security_reason_buf.len);
        if (keep > 0) {
            try self.transport.readExact(io, self.security_reason_buf[0..keep], self.config.handshake_timeout_ms, self.stop);
        }
        self.security_reason_len = keep;
        if (len > keep) {
            try self.transport.drainExact(io, len - keep, self.config.handshake_timeout_ms, self.stop);
        }
    }

    pub fn deinit(self: *VncClient, io: std.Io) void {
        self.transport.close(io);
        self.framebuffer.deinit();
        if (self.raw_scratch.len > 0) {
            self.allocator.free(self.raw_scratch);
            self.raw_scratch = &.{};
        }
        lockSpin(&self.clipboard_mutex);
        if (self.clipboard.len > 0) {
            self.allocator.free(self.clipboard);
            self.clipboard = &.{};
        }
        self.clipboard_mutex.unlock();
    }

    pub fn desktopName(self: *const VncClient) []const u8 {
        return self.desktop_name_buf[0..self.desktop_name_len];
    }

    pub fn securityReason(self: *const VncClient) []const u8 {
        return self.security_reason_buf[0..self.security_reason_len];
    }

    pub fn requestUpdate(self: *VncClient, io: std.Io, incremental: bool, x: u16, y: u16, width: u16, height: u16) Error!void {
        const msg = encodeFramebufferUpdateRequest(incremental, x, y, width, height);
        try self.transport.writeAll(io, &msg, self.config.io_timeout_ms, self.stop);
    }

    pub fn requestFullUpdate(self: *VncClient, io: std.Io) Error!void {
        try self.requestUpdate(io, false, 0, 0, self.framebuffer.width, self.framebuffer.height);
    }

    pub fn requestIncrementalUpdate(self: *VncClient, io: std.Io) Error!void {
        try self.requestUpdate(io, true, 0, 0, self.framebuffer.width, self.framebuffer.height);
    }

    pub fn sendPointerEvent(self: *VncClient, io: std.Io, button_mask: u8, x: u16, y: u16) Error!void {
        const msg = encodePointerEvent(button_mask, x, y);
        try self.transport.writeAll(io, &msg, self.config.io_timeout_ms, self.stop);
    }

    pub fn sendKeyEvent(self: *VncClient, io: std.Io, down: bool, keysym: u32) Error!void {
        const msg = encodeKeyEvent(down, keysym);
        try self.transport.writeAll(io, &msg, self.config.io_timeout_ms, self.stop);
    }

    pub fn sendClientCutText(self: *VncClient, io: std.Io, text: []const u8) Error!void {
        const msg = try encodeClientCutText(self.allocator, text);
        defer self.allocator.free(msg);
        try self.transport.writeAll(io, msg, self.config.io_timeout_ms, self.stop);
    }

    /// Returns a copy of the latest ServerCutText clipboard payload if one is
    /// stored, clearing the pending slot.
    pub fn takeServerClipboard(self: *VncClient, allocator: std.mem.Allocator) Error!?[]u8 {
        lockSpin(&self.clipboard_mutex);
        defer self.clipboard_mutex.unlock();
        if (self.clipboard.len == 0) return null;
        const copy = allocator.dupe(u8, self.clipboard) catch return error.OutOfMemory;
        self.allocator.free(self.clipboard);
        self.clipboard = &.{};
        return copy;
    }

    /// Non-blocking poll for one server-to-client RFB message.
    /// Returns `.none` immediately if no message byte is currently buffered;
    /// once a message header byte is read, decodes the full message.
    pub fn pollServerMessage(self: *VncClient, io: std.Io) Error!ServerEvent {
        var msg_type_buf: [1]u8 = undefined;
        switch (self.transport.readNonBlocking(&msg_type_buf)) {
            .again => return .none,
            .eof => return .eof,
            .data => {},
        }
        return self.decodeServerMessage(io, msg_type_buf[0]);
    }

    /// Waits (up to `config.io_timeout_ms`) for one server-to-client message.
    pub fn readServerMessage(self: *VncClient, io: std.Io) Error!ServerEvent {
        var msg_type_buf: [1]u8 = undefined;
        self.transport.readExact(io, &msg_type_buf, self.config.io_timeout_ms, self.stop) catch |err| switch (err) {
            error.EndOfStream => return .eof,
            else => return err,
        };
        return self.decodeServerMessage(io, msg_type_buf[0]);
    }

    fn decodeServerMessage(self: *VncClient, io: std.Io, msg_type: u8) Error!ServerEvent {
        const timeout = self.config.io_timeout_ms;
        switch (msg_type) {
            @intFromEnum(ServerMessage.framebuffer_update) => {
                var hdr: [3]u8 = undefined;
                try self.transport.readExact(io, &hdr, timeout, self.stop);
                const num_rects = std.mem.readInt(u16, hdr[1..3], .big);
                var resized = false;
                var rect_idx: u16 = 0;
                while (rect_idx < num_rects) : (rect_idx += 1) {
                    var rect_bytes: [12]u8 = undefined;
                    try self.transport.readExact(io, &rect_bytes, timeout, self.stop);
                    const rect = RectHeader.decode(&rect_bytes);
                    self.rects_received += 1;
                    switch (rect.encoding) {
                        @intFromEnum(Encoding.raw) => {
                            const bpp = self.pixel_format.bytesPerPixel();
                            const pixel_count = std.math.mul(usize, rect.width, rect.height) catch return error.InvalidDimensions;
                            const raw_len = std.math.mul(usize, pixel_count, bpp) catch return error.FramebufferTooLarge;
                            if (raw_len > max_framebuffer_bytes) return error.FramebufferTooLarge;
                            if (raw_len > 0) {
                                if (self.raw_scratch.len < raw_len) {
                                    if (self.raw_scratch.len > 0) self.allocator.free(self.raw_scratch);
                                    self.raw_scratch = self.allocator.alloc(u8, raw_len) catch return error.OutOfMemory;
                                }
                                try self.transport.readExact(io, self.raw_scratch[0..raw_len], timeout, self.stop);
                                try self.framebuffer.blitRaw(rect.x, rect.y, rect.width, rect.height, self.pixel_format, self.raw_scratch[0..raw_len]);
                            }
                        },
                        @intFromEnum(Encoding.copy_rect) => {
                            var src_pos: [4]u8 = undefined;
                            try self.transport.readExact(io, &src_pos, timeout, self.stop);
                            const src_x = std.mem.readInt(u16, src_pos[0..2], .big);
                            const src_y = std.mem.readInt(u16, src_pos[2..4], .big);
                            self.framebuffer.blitCopyRect(src_x, src_y, rect.x, rect.y, rect.width, rect.height);
                        },
                        @intFromEnum(Encoding.desktop_size) => {
                            try self.framebuffer.resize(rect.width, rect.height);
                            resized = true;
                        },
                        else => return error.UnsupportedEncoding,
                    }
                }
                _ = self.framebuffer.publish();
                self.frames_received += 1;
                return if (resized) .desktop_resized else .framebuffer_update;
            },
            @intFromEnum(ServerMessage.set_colour_map_entries) => {
                var hdr: [5]u8 = undefined;
                try self.transport.readExact(io, &hdr, timeout, self.stop);
                const num_colours = std.mem.readInt(u16, hdr[3..5], .big);
                try self.transport.drainExact(io, @as(usize, num_colours) * 6, timeout, self.stop);
                return .colour_map;
            },
            @intFromEnum(ServerMessage.bell) => {
                self.bell_count += 1;
                return .bell;
            },
            @intFromEnum(ServerMessage.server_cut_text) => {
                var hdr: [7]u8 = undefined;
                try self.transport.readExact(io, &hdr, timeout, self.stop);
                const len = std.mem.readInt(u32, hdr[3..7], .big);
                const keep = @min(@as(usize, len), max_clipboard_bytes);
                const text_buf = self.allocator.alloc(u8, keep) catch return error.OutOfMemory;
                errdefer self.allocator.free(text_buf);
                if (keep > 0) {
                    try self.transport.readExact(io, text_buf, timeout, self.stop);
                }
                if (len > keep) {
                    try self.transport.drainExact(io, len - keep, timeout, self.stop);
                }
                lockSpin(&self.clipboard_mutex);
                if (self.clipboard.len > 0) self.allocator.free(self.clipboard);
                self.clipboard = text_buf;
                self.clipboard_seq +%= 1;
                self.clipboard_mutex.unlock();
                return .server_cut_text;
            },
            else => return error.InvalidMessage,
        }
    }
};

// ============================================================================
// Thread-Safe VNC Session Input Queue & Media-Surface Bridge
// ============================================================================

pub const VncInputEvent = union(enum) {
    pointer: struct { button_mask: u8, x: u16, y: u16 },
    key: struct { down: bool, keysym: u32 },
    cut_text: []u8,
    full_refresh: void,

    pub fn deinit(self: *VncInputEvent, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .cut_text => |buf| allocator.free(buf),
            else => {},
        }
    }
};

pub const VncState = enum(u8) {
    offline,
    connecting,
    connected,
    failed,
    closed,
};

/// Thread-safe VNC input queue that the UI thread writes into and the VNC
/// worker thread drains onto a live `VncClient`.
pub const InputQueue = struct {
    allocator: std.mem.Allocator,
    mutex: std.atomic.Mutex = .unlocked,
    events: std.ArrayList(VncInputEvent) = .empty,
    max_events: usize = 512,

    pub fn init(allocator: std.mem.Allocator) InputQueue {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *InputQueue) void {
        lockSpin(&self.mutex);
        defer self.mutex.unlock();
        for (self.events.items) |*ev| ev.deinit(self.allocator);
        self.events.deinit(self.allocator);
    }

    pub fn pushPointer(self: *InputQueue, button_mask: u8, x: u16, y: u16) bool {
        return self.push(.{ .pointer = .{ .button_mask = button_mask, .x = x, .y = y } });
    }

    pub fn pushKey(self: *InputQueue, down: bool, keysym: u32) bool {
        return self.push(.{ .key = .{ .down = down, .keysym = keysym } });
    }

    pub fn pushCutText(self: *InputQueue, text: []const u8) bool {
        const owned = self.allocator.dupe(u8, text[0..@min(text.len, max_clipboard_bytes)]) catch return false;
        if (!self.push(.{ .cut_text = owned })) {
            self.allocator.free(owned);
            return false;
        }
        return true;
    }

    pub fn pushFullRefresh(self: *InputQueue) bool {
        return self.push(.full_refresh);
    }

    fn push(self: *InputQueue, ev: VncInputEvent) bool {
        lockSpin(&self.mutex);
        defer self.mutex.unlock();
        if (self.events.items.len >= self.max_events) return false;
        self.events.append(self.allocator, ev) catch return false;
        return true;
    }

    /// Drains all queued input events onto `client` in FIFO order.
    pub fn drainInto(self: *InputQueue, client: *VncClient, io: std.Io) Error!usize {
        var batch: std.ArrayList(VncInputEvent) = .empty;
        defer {
            for (batch.items) |*ev| ev.deinit(self.allocator);
            batch.deinit(self.allocator);
        }
        {
            lockSpin(&self.mutex);
            defer self.mutex.unlock();
            if (self.events.items.len == 0) return 0;
            batch = self.events;
            self.events = .empty;
        }
        for (batch.items) |ev| {
            switch (ev) {
                .pointer => |p| try client.sendPointerEvent(io, p.button_mask, p.x, p.y),
                .key => |k| try client.sendKeyEvent(io, k.down, k.keysym),
                .cut_text => |t| try client.sendClientCutText(io, t),
                .full_refresh => try client.requestFullUpdate(io),
            }
        }
        return batch.items.len;
    }
};

/// Runs one non-blocking VNC service tick on a worker loop: flushes queued UI
/// input events, polls server updates, requests the next incremental update
/// whenever a frame lands, and pushes updated frames to `media_producer` (if
/// non-null).
pub fn pumpVncClient(
    client: *VncClient,
    input_queue: *InputQueue,
    io: std.Io,
    media_producer: anytype,
) Error!ServerEvent {
    _ = try input_queue.drainInto(client, io);
    const ev = try client.pollServerMessage(io);
    switch (ev) {
        .framebuffer_update => {
            if (@TypeOf(media_producer) != @TypeOf(null)) {
                _ = client.framebuffer.pushToMediaSurface(media_producer) catch {};
            }
            try client.requestIncrementalUpdate(io);
        },
        .desktop_resized => {
            if (@TypeOf(media_producer) != @TypeOf(null)) {
                _ = client.framebuffer.pushToMediaSurface(media_producer) catch {};
            }
            try client.requestFullUpdate(io);
        },
        else => {},
    }
    return ev;
}

/// Re-exports `core.vnc` probe & setup command builders so callers importing
/// `vnc_ops` have one entry point for both remote VNC setup and live RFB.
pub const probe = vnc;

// ============================================================================
// SSH Agent Discovery, Listing & Auth Helpers (wrapping core.agent)
// ============================================================================

pub const AgentStatus = struct {
    available: bool = false,
    socket_path: []u8 = &.{},
    identities: []agent.Identity = &.{},
    error_text: []u8 = &.{},

    pub fn deinit(self: *AgentStatus, allocator: std.mem.Allocator) void {
        if (self.socket_path.len > 0) allocator.free(self.socket_path);
        for (self.identities) |*id| id.deinit(allocator);
        if (self.identities.len > 0) allocator.free(self.identities);
        if (self.error_text.len > 0) allocator.free(self.error_text);
        self.* = .{};
    }
};

pub const AgentAuthError = agent.Error;

/// Discovers the local SSH agent (`explicit_socket` or `SSH_AUTH_SOCK`),
/// validates socket ownership/type, and lists all identities exposed by the
/// agent (`ssh-add -L` equivalent). Never fails fatally — errors are surfaced
/// cleanly in `AgentStatus.error_text`.
pub fn discoverAgent(allocator: std.mem.Allocator, explicit_socket: ?[]const u8) AgentStatus {
    var status = AgentStatus{};
    ssh.initGlobal();

    const path = agent.resolveSocket(allocator, explicit_socket) catch {
        status.error_text = allocator.dupe(u8, "No SSH agent found — start ssh-agent or set SSH_AUTH_SOCK") catch &.{};
        return status;
    };
    status.socket_path = @constCast(path);

    agent.validateSocket(path) catch |err| {
        const msg = switch (err) {
            error.NotOwned => "SSH agent socket is not owned by the current user",
            error.NotASocket => "SSH agent path is not a valid socket",
            else => "SSH agent socket is unavailable",
        };
        status.error_text = allocator.dupe(u8, msg) catch &.{};
        return status;
    };

    const raw_session = ssh.c.libssh2_session_init_ex(null, null, null, null) orelse {
        status.error_text = allocator.dupe(u8, "Could not initialize SSH library for agent query") catch &.{};
        return status;
    };
    defer _ = ssh.c.libssh2_session_free(raw_session);

    var conn = agent.Agent.initWithPath(raw_session, path) catch {
        status.error_text = allocator.dupe(u8, "Could not connect to the SSH agent") catch &.{};
        return status;
    };
    defer conn.deinit();

    const identities = conn.listIdentities(allocator) catch {
        status.error_text = allocator.dupe(u8, "Could not list identities from the SSH agent") catch &.{};
        return status;
    };
    status.identities = identities;
    status.available = true;
    return status;
}

/// Authenticates a connected `ssh.Session` via the local SSH agent
/// (`AuthKind.agent`). Resolves and validates the agent socket before touching
/// libssh2, then runs non-blocking-safe `Agent.authWithIo`.
pub fn authenticateWithAgent(
    allocator: std.mem.Allocator,
    io: std.Io,
    session: *ssh.Session,
    user: []const u8,
    explicit_socket: ?[]const u8,
    exact_fingerprint: ?[]const u8,
    stop: ?*const std.atomic.Value(bool),
) AgentAuthError!void {
    const path = try agent.resolveSocket(allocator, explicit_socket);
    defer allocator.free(path);
    try agent.validateSocket(path);

    var conn = try agent.Agent.initWithPath(session.rawSession(), path);
    defer conn.deinit();
    try conn.authWithIo(io, user, exact_fingerprint, stop);
}

// ============================================================================
// Jump Host (ProxyJump) Multi-Hop Tunnel Helpers
// ============================================================================

pub const JumpError = error{
    SelfLink,
    MissingVia,
    ChainTooDeep,
    Cycle,
    ConnectFailed,
    AuthFailed,
    TunnelFailed,
    SocketPairFailed,
    Timeout,
    Canceled,
    OutOfMemory,
};

pub const HopAuth = union(enum) {
    password: []const u8,
    key: struct {
        path: []const u8,
        passphrase: []const u8 = "",
    },
    agent: struct {
        socket_path: ?[]const u8 = null,
        fingerprint: ?[]const u8 = null,
    },
};

/// Ordered list of bastion servers to traverse before connecting to the target
/// (outermost bastion at index 0 -> innermost jump host at index `hops.len - 1`).
pub const JumpChain = struct {
    hops: []servers.Server = &.{},

    pub fn deinit(self: *JumpChain, allocator: std.mem.Allocator) void {
        for (self.hops) |*hop| hop.deinit(allocator);
        if (self.hops.len > 0) allocator.free(self.hops);
        self.hops = &.{};
    }
};

/// Validates `target.via_server_id` against `all_servers` (rejecting self-links,
/// missing references, cycles, and chains deeper than 3 hops) and returns the
/// bastion hops in connect order (outermost first, innermost last).
pub fn resolveJumpChain(
    allocator: std.mem.Allocator,
    target: servers.Server,
    all_servers: []const servers.Server,
) JumpError!JumpChain {
    servers.validateViaChain(target, all_servers) catch |err| return switch (err) {
        error.SelfLink => error.SelfLink,
        error.MissingVia => error.MissingVia,
        error.ChainTooDeep => error.ChainTooDeep,
        error.Cycle => error.Cycle,
    };

    const first_via = target.via_server_id orelse return .{};
    if (first_via.len == 0) return .{};

    var reversed: std.ArrayList(servers.Server) = .empty;
    errdefer {
        for (reversed.items) |*s| s.deinit(allocator);
        reversed.deinit(allocator);
    }

    var current_id: []const u8 = first_via;
    while (true) {
        const found = for (all_servers) |s| {
            if (std.mem.eql(u8, s.id, current_id)) break s;
        } else return error.MissingVia;

        const copy = found.copy(allocator) catch return error.OutOfMemory;
        reversed.append(allocator, copy) catch {
            var c = copy;
            c.deinit(allocator);
            return error.OutOfMemory;
        };

        const next_id = found.via_server_id orelse break;
        if (next_id.len == 0) break;
        current_id = next_id;
    }

    std.mem.reverse(servers.Server, reversed.items);
    const owned = reversed.toOwnedSlice(allocator) catch return error.OutOfMemory;
    return .{ .hops = owned };
}

/// Authenticates an already-connected `ssh.Session` using password, private
/// key (Ed25519 via `core.openssh` or PEM/OpenSSH via libssh2), or SSH agent.
pub fn authenticateSession(
    allocator: std.mem.Allocator,
    io: std.Io,
    session: *ssh.Session,
    user: []const u8,
    auth: HopAuth,
    stop: ?*const std.atomic.Value(bool),
) JumpError!void {
    switch (auth) {
        .password => |secret| {
            session.authPassword(io, user, secret) catch |err| return mapSshAuthErr(err);
        },
        .key => |k| {
            const key_bytes = std.Io.Dir.cwd().readFileAlloc(io, k.path, allocator, .limited(256 * 1024)) catch return error.AuthFailed;
            defer allocator.free(key_bytes);

            var pub_owned: ?[]u8 = null;
            defer if (pub_owned) |b| allocator.free(b);
            var pub_bytes: []const u8 = "";
            var pub_path_buf: [2048]u8 = undefined;
            if (std.fmt.bufPrint(&pub_path_buf, "{s}.pub", .{k.path})) |pub_path| {
                pub_owned = std.Io.Dir.cwd().readFileAlloc(io, pub_path, allocator, .limited(64 * 1024)) catch null;
                if (pub_owned) |b| pub_bytes = b;
            } else |_| {}

            const user_z = allocator.dupeZ(u8, user) catch return error.OutOfMemory;
            defer allocator.free(user_z);

            if (openssh.parse(allocator, key_bytes, k.passphrase)) |parsed_val| {
                var parsed = parsed_val;
                defer parsed.deinit(allocator);
                if (parsed.ed25519_seed) |seed| {
                    const key_pair = std.crypto.sign.Ed25519.KeyPair.generateDeterministic(seed) catch return error.AuthFailed;
                    session.authEd25519(io, user_z, parsed.public_wire, &key_pair) catch |err| return mapSshAuthErr(err);
                } else {
                    session.authKeyMemory(io, user, pub_bytes, key_bytes, k.passphrase) catch |err| return mapSshAuthErr(err);
                }
            } else |parse_err| switch (parse_err) {
                error.NotOpenSsh => session.authKeyMemory(io, user, pub_bytes, key_bytes, k.passphrase) catch |err| return mapSshAuthErr(err),
                else => return error.AuthFailed,
            }
        },
        .agent => |a| {
            authenticateWithAgent(allocator, io, session, user, a.socket_path, a.fingerprint, stop) catch |err| return switch (err) {
                error.Timeout => error.Timeout,
                error.Canceled => error.Canceled,
                error.OutOfMemory => error.OutOfMemory,
                else => error.AuthFailed,
            };
        },
    }
}

fn mapSshAuthErr(err: ssh.Error) JumpError {
    return switch (err) {
        error.Timeout => error.Timeout,
        error.Canceled => error.Canceled,
        else => error.AuthFailed,
    };
}

/// Active background tunnel bridge pumping bytes between a local socketpair end
/// and an SSH `direct-tcpip` channel on a jump host session.
pub const JumpBridge = struct {
    allocator: std.mem.Allocator,
    session: ssh.Session,
    channel: *ssh.Channel,
    local_fd: SocketHandle,
    stop: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    /// Starts pumping `channel <-> local_fd` on a dedicated worker thread.
    /// `self` must remain at a stable address until `closeAndDestroy` is called.
    pub fn start(
        allocator: std.mem.Allocator,
        session: ssh.Session,
        channel: *ssh.Channel,
        local_fd: SocketHandle,
    ) JumpError!*JumpBridge {
        const bridge = allocator.create(JumpBridge) catch return error.OutOfMemory;
        bridge.* = .{
            .allocator = allocator,
            .session = session,
            .channel = channel,
            .local_fd = local_fd,
        };
        bridge.thread = std.Thread.spawn(.{}, JumpBridge.pumpLoop, .{bridge}) catch {
            allocator.destroy(bridge);
            return error.TunnelFailed;
        };
        return bridge;
    }

    pub fn closeAndDestroy(self: *JumpBridge, io: std.Io) void {
        self.stop.store(true, .release);
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
        closeSocketHandle(self.local_fd);
        self.channel.close(io);
        self.session.disconnect(io);
        self.allocator.destroy(self);
    }

    fn pumpLoop(self: *JumpBridge) void {
        var threaded = std.Io.Threaded.init(self.allocator, .{});
        defer threaded.deinit();
        const io = threaded.io();

        var to_fd: std.ArrayList(u8) = .empty;
        defer to_fd.deinit(self.allocator);
        var to_chan: std.ArrayList(u8) = .empty;
        defer to_chan.deinit(self.allocator);
        var buf: [16 * 1024]u8 = undefined;

        while (!self.stop.load(.acquire)) {
            var progressed = false;

            // Drain channel -> local_fd.
            if (to_fd.items.len > 0) {
                const w = socketWriteNoSigpipe(self.local_fd, to_fd.items);
                if (w > 0) {
                    const n: usize = @intCast(w);
                    std.mem.copyForwards(u8, to_fd.items[0 .. to_fd.items.len - n], to_fd.items[n..]);
                    to_fd.items.len -= n;
                    progressed = true;
                } else if (w < 0 and !isWouldBlockWrite(w)) {
                    break;
                }
            }

            // Drain local_fd -> channel.
            if (to_chan.items.len > 0) {
                const w = self.channel.write(to_chan.items);
                if (w > 0) {
                    std.mem.copyForwards(u8, to_chan.items[0 .. to_chan.items.len - w], to_chan.items[w..]);
                    to_chan.items.len -= w;
                    progressed = true;
                }
            }

            // Read channel -> to_fd.
            if (to_fd.items.len < jump_pump_cap) {
                switch (self.channel.readOpenStream(&buf)) {
                    .eof => break,
                    .again => {},
                    .data => |n| {
                        to_fd.appendSlice(self.allocator, buf[0..n]) catch break;
                        progressed = true;
                    },
                }
            }

            // Read local_fd -> to_chan.
            if (to_chan.items.len < jump_pump_cap) {
                switch (socketReadNonBlocking(self.local_fd, &buf)) {
                    .eof => break,
                    .again => {},
                    .data => |n| {
                        to_chan.appendSlice(self.allocator, buf[0..n]) catch break;
                        progressed = true;
                    },
                }
            }

            if (!progressed) {
                std.Io.sleep(io, std.Io.Duration.fromMilliseconds(2), .awake) catch break;
            }
        }
    }
};

/// Owns the entire chain of live bastion sessions and tunnel pump threads
/// supporting a tunneled target SSH session. Always tear down AFTER the
/// target `ssh.Session` has disconnected.
pub const JumpTunnelStack = struct {
    allocator: std.mem.Allocator,
    bridges: std.ArrayList(*JumpBridge) = .empty,

    pub fn init(allocator: std.mem.Allocator) JumpTunnelStack {
        return .{ .allocator = allocator };
    }

    /// Closes every jump hop in reverse order (innermost -> outermost).
    pub fn deinit(self: *JumpTunnelStack, io: std.Io) void {
        var i = self.bridges.items.len;
        while (i > 0) {
            i -= 1;
            self.bridges.items[i].closeAndDestroy(io);
        }
        self.bridges.deinit(self.allocator);
    }
};

pub const HopAuthResolver = *const fn (ctx: ?*anyopaque, server: *const servers.Server) ?HopAuth;

/// Connects through every bastion in `chain` (outermost -> innermost) and
/// hands back:
/// - `stack`: live bastion sessions & pump bridges (must outlive the target
///   `ssh.Session`, then call `stack.deinit(io)` after disconnecting target).
/// - `target_fd`: the local non-blocking socket end ready to pass directly to
///   `target_session.connectFd(io, target_fd)`.
pub const JumpConnectResult = struct {
    stack: JumpTunnelStack,
    target_fd: SocketHandle,
};

pub fn connectThroughChain(
    allocator: std.mem.Allocator,
    io: std.Io,
    chain: *const JumpChain,
    target_host: []const u8,
    target_port: u16,
    resolve_auth: HopAuthResolver,
    resolve_ctx: ?*anyopaque,
    stop: ?*const std.atomic.Value(bool),
) JumpError!JumpConnectResult {
    if (chain.hops.len == 0) return error.MissingVia;
    ssh.initGlobal();

    var stack = JumpTunnelStack.init(allocator);
    errdefer stack.deinit(io);

    var next_fd: ?SocketHandle = null;
    errdefer if (next_fd) |fd| closeSocketHandle(fd);

    for (chain.hops, 0..) |*hop, idx| {
        if (stop) |flag| if (flag.load(.acquire)) return error.Canceled;

        var hop_session = ssh.Session.init(allocator) catch return error.ConnectFailed;
        var session_handed_off = false;
        errdefer if (!session_handed_off) hop_session.disconnect(io);

        if (next_fd) |fd| {
            next_fd = null; // hop_session now owns fd
            hop_session.connectFd(io, fd) catch |err| return switch (err) {
                error.Timeout => error.Timeout,
                error.Canceled => error.Canceled,
                else => error.ConnectFailed,
            };
        } else {
            hop_session.connect(io, hop.host, hop.port) catch |err| return switch (err) {
                error.Timeout => error.Timeout,
                error.Canceled => error.Canceled,
                else => error.ConnectFailed,
            };
        }
        hop_session.keepaliveConfig();

        const hop_auth = resolve_auth(resolve_ctx, hop) orelse return error.AuthFailed;
        try authenticateSession(allocator, io, &hop_session, hop.user, hop_auth, stop);

        const dest_host = if (idx + 1 < chain.hops.len) chain.hops[idx + 1].host else target_host;
        const dest_port = if (idx + 1 < chain.hops.len) chain.hops[idx + 1].port else target_port;

        const channel = hop_session.openTunnel(io, dest_host, dest_port) catch |err| return switch (err) {
            error.Timeout => error.Timeout,
            error.Canceled => error.Canceled,
            else => error.TunnelFailed,
        };
        errdefer if (!session_handed_off) channel.close(io);

        const pair = try createSocketPair();
        errdefer if (!session_handed_off) {
            closeSocketHandle(pair[0]);
            closeSocketHandle(pair[1]);
        };

        const bridge = try JumpBridge.start(allocator, hop_session, channel, pair[0]);
        session_handed_off = true;
        stack.bridges.append(allocator, bridge) catch {
            bridge.closeAndDestroy(io);
            closeSocketHandle(pair[1]);
            return error.OutOfMemory;
        };
        next_fd = pair[1];
    }

    return .{
        .stack = stack,
        .target_fd = next_fd.?,
    };
}

// ============================================================================
// Platform Socket Helpers (POSIX + Windows)
// ============================================================================

fn resolveHost(io: std.Io, host: []const u8, port: u16) !std.Io.net.IpAddress {
    if (std.Io.net.IpAddress.parse(host, port)) |addr| return addr else |_| {}
    const name = try std.Io.net.HostName.init(host);
    var queue_buf: [8]std.Io.net.HostName.LookupResult = undefined;
    var queue: std.Io.Queue(std.Io.net.HostName.LookupResult) = .init(&queue_buf);
    try std.Io.net.HostName.lookup(name, io, &queue, .{ .port = port });
    var results: [8]std.Io.net.HostName.LookupResult = undefined;
    const n = try queue.get(io, &results, 0);
    for (results[0..n]) |r| {
        switch (r) {
            .address => |addr| return addr,
            else => {},
        }
    }
    return error.ConnectionFailed;
}

fn setSocketNonBlocking(fd: SocketHandle) Error!void {
    if (comptime is_windows) {
        var mode: c_ulong = 1;
        const FIONBIO: c_long = @bitCast(@as(u32, 0x8004667E));
        if (ssh.c.ioctlsocket(@intCast(fd), FIONBIO, &mode) != 0) return error.ConnectionFailed;
    } else {
        const flags = ssh.c.fcntl(fd, ssh.c.F_GETFL);
        if (flags < 0 or ssh.c.fcntl(fd, ssh.c.F_SETFL, @as(c_int, flags | ssh.c.O_NONBLOCK)) < 0) {
            return error.ConnectionFailed;
        }
        if (@hasDecl(ssh.c, "SO_NOSIGPIPE")) {
            var one: c_int = 1;
            _ = ssh.c.setsockopt(fd, ssh.c.SOL_SOCKET, ssh.c.SO_NOSIGPIPE, &one, @sizeOf(c_int));
        }
    }
}

fn closeSocketHandle(fd: SocketHandle) void {
    if (comptime is_windows) {
        _ = ssh.c.closesocket(@intCast(fd));
    } else {
        _ = ssh.c.close(fd);
    }
}

fn socketWriteNoSigpipe(fd: SocketHandle, data: []const u8) isize {
    if (comptime is_windows) {
        return @intCast(ssh.c.send(@intCast(fd), data.ptr, @intCast(data.len), 0));
    } else {
        const flags: c_int = if (@hasDecl(ssh.c, "MSG_NOSIGNAL")) ssh.c.MSG_NOSIGNAL else 0;
        return ssh.c.send(fd, data.ptr, data.len, flags);
    }
}

fn isWouldBlockWrite(rc: isize) bool {
    if (comptime is_windows) {
        const code = ssh.c.WSAGetLastError();
        return code == ssh.c.WSAEWOULDBLOCK;
    } else {
        return switch (std.posix.errno(rc)) {
            .AGAIN, .INTR => true,
            else => false,
        };
    }
}

fn socketReadNonBlocking(fd: SocketHandle, buf: []u8) ssh.Channel.ReadResult {
    if (comptime is_windows) {
        const n = ssh.c.recv(@intCast(fd), buf.ptr, @intCast(buf.len), 0);
        if (n > 0) return .{ .data = @intCast(n) };
        if (n == 0) return .eof;
        return if (ssh.c.WSAGetLastError() == ssh.c.WSAEWOULDBLOCK) .again else .eof;
    } else {
        const n = ssh.c.recv(fd, buf.ptr, buf.len, 0);
        if (n > 0) return .{ .data = @intCast(n) };
        if (n == 0) return .eof;
        return switch (std.posix.errno(n)) {
            .AGAIN, .INTR => .again,
            else => .eof,
        };
    }
}

/// Creates a connected non-blocking bidirectional socket pair. Uses `AF_UNIX`
/// `socketpair` on POSIX and a loopback TCP socket pair on Windows.
pub fn createSocketPair() JumpError![2]SocketHandle {
    if (comptime is_windows) {
        const listener = ssh.c.socket(ssh.c.AF_INET, ssh.c.SOCK_STREAM, ssh.c.IPPROTO_TCP);
        if (listener == ssh.c.INVALID_SOCKET) return error.SocketPairFailed;
        defer _ = ssh.c.closesocket(listener);

        var sa = std.os.windows.ws2_32.sockaddr.in{
            .port = 0,
            .addr = @bitCast([4]u8{ 127, 0, 0, 1 }),
        };
        if (ssh.c.bind(listener, @ptrCast(&sa), @sizeOf(@TypeOf(sa))) != 0) return error.SocketPairFailed;
        if (ssh.c.listen(listener, 1) != 0) return error.SocketPairFailed;
        var sa_len: c_int = @sizeOf(@TypeOf(sa));
        if (ssh.c.getsockname(listener, @ptrCast(&sa), &sa_len) != 0) return error.SocketPairFailed;

        const client = ssh.c.socket(ssh.c.AF_INET, ssh.c.SOCK_STREAM, ssh.c.IPPROTO_TCP);
        if (client == ssh.c.INVALID_SOCKET) return error.SocketPairFailed;
        errdefer _ = ssh.c.closesocket(client);
        if (ssh.c.connect(client, @ptrCast(&sa), sa_len) != 0) return error.SocketPairFailed;

        const server = ssh.c.accept(listener, null, null);
        if (server == ssh.c.INVALID_SOCKET) return error.SocketPairFailed;
        errdefer _ = ssh.c.closesocket(server);

        const pair = [2]SocketHandle{ @intCast(server), @intCast(client) };
        setSocketNonBlocking(pair[0]) catch return error.SocketPairFailed;
        setSocketNonBlocking(pair[1]) catch return error.SocketPairFailed;
        return pair;
    } else {
        var fds: [2]std.posix.fd_t = undefined;
        if (ssh.c.socketpair(ssh.c.AF_UNIX, ssh.c.SOCK_STREAM, 0, &fds) != 0) {
            return error.SocketPairFailed;
        }
        errdefer {
            _ = ssh.c.close(fds[0]);
            _ = ssh.c.close(fds[1]);
        }
        setSocketNonBlocking(fds[0]) catch return error.SocketPairFailed;
        setSocketNonBlocking(fds[1]) catch return error.SocketPairFailed;
        return fds;
    }
}

// ============================================================================
// Unit Tests
// ============================================================================

const testing = std.testing;

test "DES single-block encryption matches official FIPS 46-3 / NIST test vectors" {
    // Classic FIPS 46-3 / Menezes et al. vector:
    // K = 133457799BBCDFF1, P = 0123456789ABCDEF -> C = 85E813540F0AB405
    const k1 = [8]u8{ 0x13, 0x34, 0x57, 0x79, 0x9B, 0xBC, 0xDF, 0xF1 };
    const p1 = [8]u8{ 0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF };
    const expected1 = [8]u8{ 0x85, 0xE8, 0x13, 0x54, 0x0F, 0x0A, 0xB4, 0x05 };
    try testing.expectEqualSlices(u8, &expected1, &desEncryptBlock(k1, p1));

    // NIST SP 800-17 / RFC vector:
    // K = 0123456789ABCDEF, P = "Now is t" (4E6F772069732074) -> C = 3FA40E8A984D4815
    const k2 = [8]u8{ 0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF };
    const p2 = [8]u8{ 0x4E, 0x6F, 0x77, 0x20, 0x69, 0x73, 0x20, 0x74 };
    const expected2 = [8]u8{ 0x3F, 0xA4, 0x0E, 0x8A, 0x98, 0x4D, 0x48, 0x15 };
    try testing.expectEqualSlices(u8, &expected2, &desEncryptBlock(k2, p2));
}

test "VNC DES key bit-reversal and 16-byte challenge-response" {
    // Bit-reversing each byte of the classic FIPS key yields a password whose
    // vncDesKey() equals the FIPS key — verifying both bit-reversal and 2-block ECB.
    const fips_key = [8]u8{ 0x13, 0x34, 0x57, 0x79, 0x9B, 0xBC, 0xDF, 0xF1 };
    var vnc_pass: [8]u8 = undefined;
    for (fips_key, 0..) |b, i| vnc_pass[i] = @bitReverse(b);
    try testing.expectEqualSlices(u8, &fips_key, &vncDesKey(&vnc_pass));

    // Passwords longer than 8 bytes are truncated at 8; shorter are zero-padded.
    var long_pass: [12]u8 = undefined;
    @memcpy(long_pass[0..8], &vnc_pass);
    @memcpy(long_pass[8..12], "XXXX");
    try testing.expectEqualSlices(u8, &fips_key, &vncDesKey(&long_pass));

    const short_key = vncDesKey("A"); // 'A' = 0x41 (0100_0001) -> reversed 0x82 (1000_0010)
    try testing.expectEqualSlices(u8, &[8]u8{ 0x82, 0, 0, 0, 0, 0, 0, 0 }, &short_key);

    // 16-byte challenge composed of two known FIPS plaintexts.
    var challenge: [16]u8 = undefined;
    @memcpy(challenge[0..8], &[8]u8{ 0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF });
    @memcpy(challenge[8..16], &[8]u8{ 0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF });
    const response = vncEncryptChallenge(&vnc_pass, challenge);
    const expected_half = [8]u8{ 0x85, 0xE8, 0x13, 0x54, 0x0F, 0x0A, 0xB4, 0x05 };
    try testing.expectEqualSlices(u8, &expected_half, response[0..8]);
    try testing.expectEqualSlices(u8, &expected_half, response[8..16]);
}

test "RFB protocol version parsing and negotiation (3.8, 3.7, 3.3)" {
    const v38 = try ProtocolVersion.parse("RFB 003.008\n");
    try testing.expectEqual(ProtocolVersion.v3_8, v38);
    try testing.expectEqual(ProtocolVersion.v3_8, try ProtocolVersion.negotiate(v38));
    try testing.expectEqualStrings("RFB 003.008\n", &v38.format());

    const v37 = try ProtocolVersion.parse("RFB 003.007\n");
    try testing.expectEqual(ProtocolVersion.v3_7, try ProtocolVersion.negotiate(v37));

    const v33 = try ProtocolVersion.parse("RFB 003.003\n");
    try testing.expectEqual(ProtocolVersion.v3_3, try ProtocolVersion.negotiate(v33));

    const v40 = try ProtocolVersion.parse("RFB 004.000\n");
    try testing.expectEqual(ProtocolVersion.v3_8, try ProtocolVersion.negotiate(v40));

    try testing.expectError(error.InvalidProtocol, ProtocolVersion.parse("SSH-2.0-Open"));
    try testing.expectError(error.UnsupportedProtocol, ProtocolVersion.negotiate(.{ .major = 2, .minor = 9 }));
}

test "PixelFormat encoding/decoding and RGB565 -> BGRA8 conversion" {
    const enc = PixelFormat.bgra8.encode();
    const dec = PixelFormat.decode(&enc);
    try testing.expect(dec.eql(PixelFormat.bgra8));
    try testing.expectEqual(@as(usize, 4), dec.bytesPerPixel());

    // 16-bit RGB565 little-endian: pure red (R=31, G=0, B=0) = 0xF800 -> LE [0x00, 0xF8]
    const rgb565 = PixelFormat{
        .bits_per_pixel = 16,
        .depth = 16,
        .big_endian = false,
        .true_colour = true,
        .red_max = 31,
        .green_max = 63,
        .blue_max = 31,
        .red_shift = 11,
        .green_shift = 5,
        .blue_shift = 0,
    };
    const bgra_red = rgb565.decodePixelBgra8(&.{ 0x00, 0xF8 });
    try testing.expectEqual([4]u8{ 0, 0, 255, 255 }, bgra_red);
    const rgba_red = rgb565.decodePixelRgba8(&.{ 0x00, 0xF8 });
    try testing.expectEqual([4]u8{ 255, 0, 0, 255 }, rgba_red);
}

test "Raw and overlapping CopyRect blitting into double-buffered BGRA8 framebuffer and RGBA8 media-surface push" {
    const allocator = testing.allocator;
    var fb = Framebuffer.init(allocator, .bgra8);
    defer fb.deinit();
    try fb.resize(4, 4);

    // Blit a 2x2 Raw BGRA8 rectangle at (0, 0):
    // (0,0)=Red [0,0,255,0], (1,0)=Green [0,255,0,0],
    // (0,1)=Blue [255,0,0,0], (1,1)=White [255,255,255,0].
    // Alpha byte 0 must be normalized to 255 on blit.
    const raw = [_]u8{
        0,   0,   255, 0, 0,   255, 0,   0,
        255, 0,   0,   0, 255, 255, 255, 0,
    };
    try fb.blitRaw(0, 0, 2, 2, PixelFormat.bgra8, &raw);
    _ = fb.publish();

    try testing.expectEqual([4]u8{ 0, 0, 255, 255 }, fb.frontPixel(0, 0).?);
    try testing.expectEqual([4]u8{ 0, 255, 0, 255 }, fb.frontPixel(1, 0).?);
    try testing.expectEqual([4]u8{ 255, 0, 0, 255 }, fb.frontPixel(0, 1).?);
    try testing.expectEqual([4]u8{ 255, 255, 255, 255 }, fb.frontPixel(1, 1).?);

    // Overlapping CopyRect shifting the 2x2 block diagonally down-right by (+1, +1) -> (1, 1).
    fb.blitCopyRect(0, 0, 1, 1, 2, 2);
    _ = fb.publish();
    try testing.expectEqual([4]u8{ 0, 0, 255, 255 }, fb.frontPixel(1, 1).?); // was (0,0) Red
    try testing.expectEqual([4]u8{ 0, 255, 0, 255 }, fb.frontPixel(2, 1).?); // was (1,0) Green
    try testing.expectEqual([4]u8{ 255, 0, 0, 255 }, fb.frontPixel(1, 2).?); // was (0,1) Blue
    try testing.expectEqual([4]u8{ 255, 255, 255, 255 }, fb.frontPixel(2, 2).?); // was (1,1) White

    // Push to a mock MediaSurfaceProducer expecting straight-alpha RGBA8.
    const MockProducer = struct {
        width: usize = 0,
        height: usize = 0,
        pixel_1_1: [4]u8 = .{ 0, 0, 0, 0 },
        pixel_1_2: [4]u8 = .{ 0, 0, 0, 0 },

        pub fn pushFrame(self: *@This(), width: usize, height: usize, rgba8: []const u8) anyerror!void {
            self.width = width;
            self.height = height;
            self.pixel_1_1 = rgba8[(1 * width + 1) * 4 ..][0..4].*;
            self.pixel_1_2 = rgba8[(2 * width + 1) * 4 ..][0..4].*;
        }
    };
    var mock = MockProducer{};
    try testing.expect(try fb.pushToMediaSurface(&mock));
    try testing.expectEqual(@as(usize, 4), mock.width);
    try testing.expectEqual(@as(usize, 4), mock.height);
    // (1,1) is Red -> RGBA [255, 0, 0, 255]; (1,2) is Blue -> RGBA [0, 0, 255, 255].
    try testing.expectEqual([4]u8{ 255, 0, 0, 255 }, mock.pixel_1_1);
    try testing.expectEqual([4]u8{ 0, 0, 255, 255 }, mock.pixel_1_2);
}

test "Full RFB 3.8 handshake, VNC DES auth, FramebufferUpdate, DesktopSize, CutText, and input events over MemoryTransport" {
    const allocator = testing.allocator;
    const io = testing.io;
    const password = "secret";
    const challenge = [16]u8{
        0x10, 0x20, 0x30, 0x40, 0x50, 0x60, 0x70, 0x80,
        0x90, 0xA0, 0xB0, 0xC0, 0xD0, 0xE0, 0xF0, 0x01,
    };

    var server_stream: std.ArrayList(u8) = .empty;
    defer server_stream.deinit(allocator);

    // 1. Server ProtocolVersion 3.8
    try server_stream.appendSlice(allocator, "RFB 003.008\n");
    // 2. Security types: [count=2, None=1, VncAuth=2] -> client has password so selects VncAuth(2)
    try server_stream.appendSlice(allocator, &.{ 2, 1, 2 });
    // 3. VNC DES 16-byte challenge
    try server_stream.appendSlice(allocator, &challenge);
    // 4. SecurityResult: 0 (OK)
    try server_stream.appendSlice(allocator, &.{ 0, 0, 0, 0 });
    // 5. ServerInit: 2x2 framebuffer, BGRA8 pixel format, name "oars-vnc"
    try server_stream.appendSlice(allocator, &.{ 0, 2, 0, 2 });
    const pf = PixelFormat.bgra8.encode();
    try server_stream.appendSlice(allocator, &pf);
    try server_stream.appendSlice(allocator, &.{ 0, 0, 0, 8 });
    try server_stream.appendSlice(allocator, "oars-vnc");

    // 6. Server FramebufferUpdate: 1 Raw rect covering (0,0)-(2x1) with Cyan [255,255,0,255] & Magenta [255,0,255,255]
    try server_stream.appendSlice(allocator, &.{ 0, 0, 0, 1 });
    const raw_hdr = (RectHeader{ .x = 0, .y = 0, .width = 2, .height = 1, .encoding = @intFromEnum(Encoding.raw) }).encode();
    try server_stream.appendSlice(allocator, &raw_hdr);
    try server_stream.appendSlice(allocator, &.{ 255, 255, 0, 0, 255, 0, 255, 0 });

    // 7. Server Bell
    try server_stream.append(allocator, @intFromEnum(ServerMessage.bell));

    // 8. ServerCutText: "hello clipboard"
    const clip = "hello clipboard";
    try server_stream.appendSlice(allocator, &.{ @intFromEnum(ServerMessage.server_cut_text), 0, 0, 0, 0, 0, 0, @intCast(clip.len) });
    try server_stream.appendSlice(allocator, clip);

    // 9. DesktopSize pseudo-encoding resize to 3x2
    try server_stream.appendSlice(allocator, &.{ 0, 0, 0, 1 });
    const resize_hdr = (RectHeader{ .x = 0, .y = 0, .width = 3, .height = 2, .encoding = @intFromEnum(Encoding.desktop_size) }).encode();
    try server_stream.appendSlice(allocator, &resize_hdr);

    var mem = MemoryTransport.init(allocator, server_stream.items);
    defer mem.deinit();

    var client = try VncClient.connect(allocator, io, Transport.fromMemory(&mem), .{
        .password = password,
        .pixel_order = .bgra8,
    }, null);
    defer client.deinit(io);

    try testing.expectEqual(ProtocolVersion.v3_8, client.protocol_version);
    try testing.expectEqual(SecurityType.vnc_auth, client.security_type);
    try testing.expectEqualStrings("oars-vnc", client.desktopName());
    try testing.expectEqual(@as(u16, 2), client.framebuffer.width);
    try testing.expectEqual(@as(u16, 2), client.framebuffer.height);

    // Verify client wrote: version(12) + sec_type(1) + des_response(16) + client_init(1) + set_pf(20) + set_enc(16) + fb_req(10) = 76 bytes.
    const tx = mem.written();
    try testing.expectEqual(@as(usize, 76), tx.len);
    try testing.expectEqualStrings("RFB 003.008\n", tx[0..12]);
    try testing.expectEqual(@as(u8, 2), tx[12]);
    const expected_des = vncEncryptChallenge(password, challenge);
    try testing.expectEqualSlices(u8, &expected_des, tx[13..29]);
    try testing.expectEqual(@as(u8, 1), tx[29]); // shared=true

    // Read FramebufferUpdate
    try testing.expectEqual(ServerEvent.framebuffer_update, try client.readServerMessage(io));
    try testing.expectEqual([4]u8{ 255, 255, 0, 255 }, client.framebuffer.frontPixel(0, 0).?);
    try testing.expectEqual([4]u8{ 255, 0, 255, 255 }, client.framebuffer.frontPixel(1, 0).?);

    // Read Bell
    try testing.expectEqual(ServerEvent.bell, try client.readServerMessage(io));
    try testing.expectEqual(@as(u64, 1), client.bell_count);

    // Read ServerCutText
    try testing.expectEqual(ServerEvent.server_cut_text, try client.readServerMessage(io));
    const got_clip = (try client.takeServerClipboard(allocator)).?;
    defer allocator.free(got_clip);
    try testing.expectEqualStrings(clip, got_clip);

    // Read DesktopSize
    try testing.expectEqual(ServerEvent.desktop_resized, try client.readServerMessage(io));
    try testing.expectEqual(@as(u16, 3), client.framebuffer.width);
    try testing.expectEqual(@as(u16, 2), client.framebuffer.height);

    // Queue pointer, key, and cut-text events and drain them onto the transport.
    var iq = InputQueue.init(allocator);
    defer iq.deinit();
    try testing.expect(iq.pushPointer(PointerButton.left, 10, 20));
    try testing.expect(iq.pushKey(true, Keysym.fromCodepoint('a')));
    try testing.expect(iq.pushCutText("hi"));
    const drained = try iq.drainInto(&client, io);
    try testing.expectEqual(@as(usize, 3), drained);

    // End of stream cleanly returns .eof.
    try testing.expectEqual(ServerEvent.eof, try client.readServerMessage(io));
}

test "discoverAgent reports missing or invalid explicit socket cleanly" {
    const allocator = testing.allocator;
    var status = discoverAgent(allocator, "/tmp/oars-nonexistent-agent-socket-test");
    defer status.deinit(allocator);
    try testing.expect(!status.available);
    try testing.expectEqual(@as(usize, 0), status.identities.len);
    try testing.expect(status.error_text.len > 0);

    var empty = discoverAgent(allocator, "");
    defer empty.deinit(allocator);
    try testing.expect(!empty.available);
    try testing.expect(empty.error_text.len > 0);
}

test "resolveJumpChain orders bastions outermost-first and rejects invalid chains" {
    const allocator = testing.allocator;
    const all = [_]servers.Server{
        .{ .id = "bastion-outer", .name = "Outer", .host = "10.0.0.1", .user = "ops" },
        .{ .id = "bastion-mid", .name = "Mid", .host = "10.0.1.1", .user = "ops", .via_server_id = "bastion-outer" },
        .{ .id = "bastion-inner", .name = "Inner", .host = "10.0.2.1", .user = "ops", .via_server_id = "bastion-mid" },
        .{ .id = "target", .name = "App", .host = "10.0.3.1", .user = "deploy", .via_server_id = "bastion-inner" },
    };

    var chain = try resolveJumpChain(allocator, all[3], &all);
    defer chain.deinit(allocator);
    try testing.expectEqual(@as(usize, 3), chain.hops.len);
    try testing.expectEqualStrings("bastion-outer", chain.hops[0].id);
    try testing.expectEqualStrings("bastion-mid", chain.hops[1].id);
    try testing.expectEqualStrings("bastion-inner", chain.hops[2].id);

    // Direct target (no via_server_id) resolves to an empty chain.
    var direct = try resolveJumpChain(allocator, all[0], &all);
    defer direct.deinit(allocator);
    try testing.expectEqual(@as(usize, 0), direct.hops.len);

    // Missing jump host is rejected.
    const broken = servers.Server{ .id = "t2", .name = "Broken", .host = "10.0.9.9", .user = "ops", .via_server_id = "ghost" };
    try testing.expectError(error.MissingVia, resolveJumpChain(allocator, broken, &all));

    // Self-link is rejected.
    const self_loop = servers.Server{ .id = "self", .name = "Self", .host = "10.0.9.9", .user = "ops", .via_server_id = "self" };
    try testing.expectError(error.SelfLink, resolveJumpChain(allocator, self_loop, &all));
}

test "createSocketPair transfers bytes bidirectionally" {
    const pair = try createSocketPair();
    defer closeSocketHandle(pair[0]);
    defer closeSocketHandle(pair[1]);

    const payload = "oars-jump-ping";
    const wrote = socketWriteNoSigpipe(pair[0], payload);
    try testing.expectEqual(@as(isize, payload.len), wrote);

    var buf: [64]u8 = undefined;
    var got: usize = 0;
    var tries: usize = 0;
    while (got < payload.len and tries < 100) : (tries += 1) {
        switch (socketReadNonBlocking(pair[1], buf[got..])) {
            .data => |n| got += n,
            .again => sleepPoll(testing.io),
            .eof => return error.TestUnexpectedResult,
        }
    }
    try testing.expectEqualStrings(payload, buf[0..got]);
}
