const std = @import("std");

/// Internal file type detection - granular for processing logic
pub const FileType = enum {
    jpeg,
    png,
    pdf,
    csv,
    unknown,

    /// Maps to the simplified header byte value for the React side:
    /// 0 = unknown/invalid
    /// 1 = image (jpeg or png)
    /// 2 = pdf
    /// 3 = csv
    pub fn toHeaderByte(self: FileType) u8 {
        return switch (self) {
            .jpeg, .png => 1,
            .pdf => 2,
            .csv => 3,
            .unknown => 0,
        };
    }

    pub fn isImage(self: FileType) bool {
        return self == .jpeg or self == .png;
    }
};

/// Magic byte signatures for supported file types
const Magic = struct {
    bytes: []const u8,
    file_type: FileType,
};

const signatures = [_]Magic{
    .{ .bytes = &.{ 0xFF, 0xD8, 0xFF }, .file_type = .jpeg },
    .{ .bytes = &.{ 0x89, 0x50, 0x4E, 0x47 }, .file_type = .png }, // .PNG
    .{ .bytes = &.{ 0x25, 0x50, 0x44, 0x46 }, .file_type = .pdf }, // %PDF
};

/// Detects file type by examining the first bytes of the file.
/// CSV has no magic bytes, so it falls through to a heuristic check.
pub fn detect(data: []const u8) FileType {
    if (data.len == 0) return .unknown;

    for (signatures) |sig| {
        if (data.len >= sig.bytes.len and std.mem.eql(u8, data[0..sig.bytes.len], sig.bytes)) {
            return sig.file_type;
        }
    }

    // CSV has no magic bytes - check if it looks like text with commas
    if (looksLikeCsv(data)) return .csv;

    return .unknown;
}

/// Basic heuristic: file starts with printable ASCII and contains commas
fn looksLikeCsv(data: []const u8) bool {
    const check_len = @min(data.len, 1024);
    var has_comma = false;
    var has_newline = false;

    for (data[0..check_len]) |c| {
        if (c == ',') has_comma = true;
        if (c == '\n') has_newline = true;
        // reject if we find non-text bytes (binary data)
        if (c == 0) return false;
    }

    return has_comma and has_newline;
}

test "detect jpeg" {
    const jpeg_header = [_]u8{ 0xFF, 0xD8, 0xFF, 0xE0, 0x00 };
    const result = detect(&jpeg_header);
    try std.testing.expectEqual(FileType.jpeg, result);
    try std.testing.expectEqual(@as(u8, 1), result.toHeaderByte());
    try std.testing.expect(result.isImage());
}

test "detect png" {
    const png_header = [_]u8{ 0x89, 0x50, 0x4E, 0x47, 0x0D };
    const result = detect(&png_header);
    try std.testing.expectEqual(FileType.png, result);
    try std.testing.expectEqual(@as(u8, 1), result.toHeaderByte());
    try std.testing.expect(result.isImage());
}

test "detect pdf" {
    const pdf_header = [_]u8{ 0x25, 0x50, 0x44, 0x46, 0x2D };
    const result = detect(&pdf_header);
    try std.testing.expectEqual(FileType.pdf, result);
    try std.testing.expectEqual(@as(u8, 2), result.toHeaderByte());
    try std.testing.expect(!result.isImage());
}

test "detect csv" {
    const csv_data = "name,email,age\nAlice,alice@example.com,30\n";
    const result = detect(csv_data);
    try std.testing.expectEqual(FileType.csv, result);
    try std.testing.expectEqual(@as(u8, 3), result.toHeaderByte());
}

test "detect unknown" {
    const exe_header = [_]u8{ 0x4D, 0x5A, 0x90, 0x00 }; // MZ (exe)
    const result = detect(&exe_header);
    try std.testing.expectEqual(FileType.unknown, result);
    try std.testing.expectEqual(@as(u8, 0), result.toHeaderByte());
}

test "detect empty" {
    const result = detect("");
    try std.testing.expectEqual(FileType.unknown, result);
}
