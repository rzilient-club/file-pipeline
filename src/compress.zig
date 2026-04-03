const std = @import("std");

/// JPEG marker bytes
const SOI = [_]u8{ 0xFF, 0xD8 }; // Start of Image
const SOS = [_]u8{ 0xFF, 0xDA }; // Start of Scan (image data follows, stop stripping here)

/// JPEG APP markers that contain metadata (EXIF, XMP, ICC, etc.)
/// APP0 (FF E0) is kept - it contains JFIF header needed for rendering.
/// APP1-APP15 (FF E1 - FF EF) are stripped - EXIF, XMP, FlashPix, etc.
/// COM (FF FE) is also stripped - comment segments.
fn isStrippableJpegMarker(marker: u8) bool {
    return switch (marker) {
        0xE1...0xEF => true, // APP1-APP15
        0xFE => true, // COM (comment)
        else => false,
    };
}

/// Strips metadata from a JPEG file by removing APP1-APP15 and COM segments.
/// Keeps SOI, APP0 (JFIF), quantization tables, huffman tables, frame headers,
/// and all image data intact.
///
/// Returns: number of bytes written to out, or null if input is not valid JPEG.
pub fn stripJpeg(input: []const u8, out: []u8) ?usize {
    // Minimum JPEG: SOI (2) + at least one marker
    if (input.len < 4) return null;

    // Verify SOI marker
    if (input[0] != SOI[0] or input[1] != SOI[1]) return null;

    // Copy SOI
    if (out.len < 2) return null;
    out[0] = SOI[0];
    out[1] = SOI[1];

    var pos: usize = 2;
    var out_pos: usize = 2;

    while (pos + 1 < input.len) {
        // Every marker starts with 0xFF
        if (input[pos] != 0xFF) return null;

        const marker = input[pos + 1];

        // SOS marker - everything after this is image data, copy rest verbatim
        if (marker == SOS[1]) {
            const remaining = input.len - pos;
            if (out_pos + remaining > out.len) return null;
            @memcpy(out[out_pos..][0..remaining], input[pos..][0..remaining]);
            out_pos += remaining;
            break;
        }

        // Markers without a length field (standalone markers)
        // 0xD0-0xD7 are RST markers, 0xD8 is SOI, 0xD9 is EOI, 0x01 is TEM
        if ((marker >= 0xD0 and marker <= 0xD9) or marker == 0x01) {
            if (out_pos + 2 > out.len) return null;
            out[out_pos] = input[pos];
            out[out_pos + 1] = input[pos + 1];
            out_pos += 2;
            pos += 2;
            continue;
        }

        // All other markers have a 2-byte length field following them
        if (pos + 3 >= input.len) return null;

        const seg_len = std.mem.readInt(u16, input[pos + 2 ..][0..2], .big);
        const total_seg = @as(usize, 2) + seg_len; // marker (2) + length includes itself

        if (pos + total_seg > input.len) return null;

        if (isStrippableJpegMarker(marker)) {
            // Skip this segment entirely
            pos += total_seg;
        } else {
            // Keep this segment - copy marker + length + data
            if (out_pos + total_seg > out.len) return null;
            @memcpy(out[out_pos..][0..total_seg], input[pos..][0..total_seg]);
            out_pos += total_seg;
            pos += total_seg;
        }
    }

    return out_pos;
}

/// PNG chunk types to keep. All others are stripped.
/// Critical chunks must always be kept.
const png_keep_chunks = [_]*const [4]u8{
    "IHDR", // Image header
    "PLTE", // Palette
    "IDAT", // Image data
    "IEND", // Image end
    "tRNS", // Transparency
    "cHRM", // Chromaticity
    "gAMA", // Gamma
    "sRGB", // Standard RGB
    "iCCP", // ICC profile (needed for correct color rendering)
    "sBIT", // Significant bits
    "bKGD", // Background color
    "pHYs", // Physical dimensions
};

const PNG_SIG = [_]u8{ 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A };

fn shouldKeepPngChunk(chunk_type: *const [4]u8) bool {
    for (png_keep_chunks) |keep| {
        if (std.mem.eql(u8, chunk_type, keep)) return true;
    }
    return false;
}

/// Strips metadata chunks from a PNG file.
/// Keeps critical chunks and rendering-essential ancillary chunks.
/// Removes tEXt, iTXt, zTXt, eXIf, tIME, and other non-essential chunks.
///
/// Returns: number of bytes written to out, or null if input is not valid PNG.
pub fn stripPng(input: []const u8, out: []u8) ?usize {
    // PNG signature is 8 bytes
    if (input.len < 8) return null;

    // Verify PNG signature
    if (!std.mem.eql(u8, input[0..8], &PNG_SIG)) return null;

    // Copy signature
    if (out.len < 8) return null;
    @memcpy(out[0..8], &PNG_SIG);

    var pos: usize = 8;
    var out_pos: usize = 8;

    // PNG chunks: [4 bytes length][4 bytes type][data][4 bytes CRC]
    while (pos + 12 <= input.len) {
        const data_len = std.mem.readInt(u32, input[pos..][0..4], .big);
        const chunk_type: *const [4]u8 = input[pos + 4 ..][0..4];
        const total_chunk = @as(usize, 12) + data_len; // length(4) + type(4) + data + crc(4)

        if (pos + total_chunk > input.len) return null;

        if (shouldKeepPngChunk(chunk_type)) {
            if (out_pos + total_chunk > out.len) return null;
            @memcpy(out[out_pos..][0..total_chunk], input[pos..][0..total_chunk]);
            out_pos += total_chunk;
        }

        pos += total_chunk;

        // Stop after IEND
        if (std.mem.eql(u8, chunk_type, "IEND")) break;
    }

    return out_pos;
}

// --- Tests ---

test "strip jpeg - removes APP1 EXIF" {
    // Minimal JPEG: SOI + APP1 (fake EXIF) + APP0 (JFIF) + SOS + image data
    var input: [64]u8 = undefined;
    var pos: usize = 0;

    // SOI
    input[pos] = 0xFF;
    input[pos + 1] = 0xD8;
    pos += 2;

    // APP0 (JFIF) - should be kept
    input[pos] = 0xFF;
    input[pos + 1] = 0xE0;
    input[pos + 2] = 0x00;
    input[pos + 3] = 0x04; // length = 4 (includes length bytes + 2 data bytes)
    input[pos + 4] = 0xAA;
    input[pos + 5] = 0xBB;
    pos += 6;

    // APP1 (EXIF) - should be stripped
    input[pos] = 0xFF;
    input[pos + 1] = 0xE1;
    input[pos + 2] = 0x00;
    input[pos + 3] = 0x06; // length = 6
    input[pos + 4] = 'E';
    input[pos + 5] = 'x';
    input[pos + 6] = 'i';
    input[pos + 7] = 'f';
    pos += 8;

    // SOS + fake image data
    input[pos] = 0xFF;
    input[pos + 1] = 0xDA;
    input[pos + 2] = 0x00;
    input[pos + 3] = 0x02; // minimal SOS
    input[pos + 4] = 0x01;
    input[pos + 5] = 0x02;
    input[pos + 6] = 0x03;
    pos += 7;

    var out: [64]u8 = undefined;
    const result_len = stripJpeg(input[0..pos], &out) orelse {
        return error.TestUnexpectedResult;
    };

    // Should be 8 bytes smaller (the APP1 segment was stripped)
    try std.testing.expectEqual(pos - 8, result_len);

    // SOI should be preserved
    try std.testing.expectEqual(@as(u8, 0xFF), out[0]);
    try std.testing.expectEqual(@as(u8, 0xD8), out[1]);

    // APP0 should be next (not APP1)
    try std.testing.expectEqual(@as(u8, 0xFF), out[2]);
    try std.testing.expectEqual(@as(u8, 0xE0), out[3]);
}

test "strip jpeg - rejects non-jpeg" {
    const png_data = [_]u8{ 0x89, 0x50, 0x4E, 0x47 };
    var out: [64]u8 = undefined;
    try std.testing.expectEqual(@as(?usize, null), stripJpeg(&png_data, &out));
}

test "strip png - removes tEXt chunk" {
    var input: [128]u8 = undefined;
    var pos: usize = 0;

    // PNG signature
    @memcpy(input[0..8], &PNG_SIG);
    pos = 8;

    // IHDR chunk (length=4, type=IHDR, data=4 bytes, crc=4 bytes)
    std.mem.writeInt(u32, input[pos..][0..4], 4, .big);
    @memcpy(input[pos + 4 ..][0..4], "IHDR");
    input[pos + 8] = 0x01;
    input[pos + 9] = 0x02;
    input[pos + 10] = 0x03;
    input[pos + 11] = 0x04;
    // CRC (fake)
    input[pos + 12] = 0x00;
    input[pos + 13] = 0x00;
    input[pos + 14] = 0x00;
    input[pos + 15] = 0x00;
    pos += 16;

    // tEXt chunk (should be stripped) - length=5
    std.mem.writeInt(u32, input[pos..][0..4], 5, .big);
    @memcpy(input[pos + 4 ..][0..4], "tEXt");
    input[pos + 8] = 'h';
    input[pos + 9] = 'e';
    input[pos + 10] = 'l';
    input[pos + 11] = 'l';
    input[pos + 12] = 'o';
    // CRC
    input[pos + 13] = 0x00;
    input[pos + 14] = 0x00;
    input[pos + 15] = 0x00;
    input[pos + 16] = 0x00;
    pos += 17;

    // IEND chunk (length=0)
    std.mem.writeInt(u32, input[pos..][0..4], 0, .big);
    @memcpy(input[pos + 4 ..][0..4], "IEND");
    // CRC
    input[pos + 8] = 0x00;
    input[pos + 9] = 0x00;
    input[pos + 10] = 0x00;
    input[pos + 11] = 0x00;
    pos += 12;

    var out: [128]u8 = undefined;
    const result_len = stripPng(input[0..pos], &out) orelse {
        return error.TestUnexpectedResult;
    };

    // Should be 17 bytes smaller (the tEXt chunk was stripped)
    try std.testing.expectEqual(pos - 17, result_len);

    // PNG signature should be preserved
    try std.testing.expect(std.mem.eql(u8, out[0..8], &PNG_SIG));
}

test "strip png - rejects non-png" {
    const jpeg_data = [_]u8{ 0xFF, 0xD8, 0xFF, 0xE0 };
    var out: [64]u8 = undefined;
    try std.testing.expectEqual(@as(?usize, null), stripPng(&jpeg_data, &out));
}
