const std = @import("std");
const magic = @import("magic.zig");
const encrypt = @import("encrypt.zig");
const compress = @import("compress.zig");
const builtin = @import("builtin");

/// Internal working buffer for intermediate processing steps.
/// Used as scratch space for compression output and encryption input staging.
var heap: [4 * 1024 * 1024]u8 align(16) = undefined;

pub export fn getHeapBase() usize {
    if (builtin.cpu.arch != .wasm32) return 0;
    const heap_base = @extern(*const u8, .{ .name = "__heap_base" });
    return @intFromPtr(heap_base);
}

/// Output header format (8 bytes):
///   byte 0: success (0 = failure, 1 = success)
///   byte 1: file type (0 = unknown, 1 = image, 2 = pdf, 3 = csv)
///   byte 2: compressed (0 = no, 1 = yes)
///   byte 3: encrypted (0 = no, 1 = yes)
///   bytes 4-7: payload length (u32 little-endian)
const HEADER_SIZE = 8;

fn writeHeader(out: [*]u8, success: bool, file_type: magic.FileType, compressed: bool, encrypted: bool, payload_len: u32) void {
    out[0] = if (success) 1 else 0;
    out[1] = file_type.toHeaderByte();
    out[2] = if (compressed) 1 else 0;
    out[3] = if (encrypted) 1 else 0;
    std.mem.writeInt(u32, out[4..8], payload_len, .little);
}

fn writeError(out: [*]u8, out_len: usize) usize {
    if (out_len < HEADER_SIZE) return 0;
    writeHeader(out, false, .unknown, false, false, 0);
    return HEADER_SIZE;
}

/// Upload path: validate file type, compress if image, encrypt if key provided.
///
/// Inputs:
///   file_ptr/file_len: raw file bytes from JavaScript
///   key_ptr/key_len: encryption key (passphrase), key_len = 0 means no encryption
///   out_ptr/out_len: output buffer for header + processed bytes
///
/// Returns: total bytes written to out_ptr (header + payload)
export fn processFile(
    file_ptr: [*]const u8,
    file_len: usize,
    key_ptr: [*]const u8,
    key_len: usize,
    out_ptr: [*]u8,
    out_len: usize,
) usize {
    if (out_len < HEADER_SIZE) return 0;
    if (file_len == 0) return writeError(out_ptr, out_len);

    const file_data = file_ptr[0..file_len];
    const has_key = key_len > 0;

    // Step 1: Validate file type
    const file_type = magic.detect(file_data);
    if (file_type == .unknown) {
        return writeError(out_ptr, out_len);
    }

    // Available space for payload after header
    const max_payload = out_len - HEADER_SIZE;
    const payload_start = out_ptr + HEADER_SIZE;

    var compressed = false;
    var current_data = file_data;

    // Step 2: Strip metadata if image
    if (file_type.isImage()) {
        const stripped_len = switch (file_type) {
            .jpeg => compress.stripJpeg(file_data, &heap),
            .png => compress.stripPng(file_data, &heap),
            else => null,
        };

        if (stripped_len) |len| {
            // Only use stripped version if it's actually smaller
            if (len < file_data.len) {
                current_data = heap[0..len];
                compressed = true;
            }
        }
    }

    // Step 3: Encrypt if key provided
    if (has_key) {
        const password = key_ptr[0..key_len];
        const encrypted_len = encrypt.encrypt(
            current_data,
            password,
            payload_start[0..max_payload],
        ) catch {
            return writeError(out_ptr, out_len);
        };

        writeHeader(out_ptr, true, file_type, compressed, true, @intCast(encrypted_len));
        return HEADER_SIZE + encrypted_len;
    }

    // No encryption - copy data directly to output
    const payload_len = current_data.len;
    if (payload_len > max_payload) return writeError(out_ptr, out_len);

    @memcpy(payload_start[0..payload_len], current_data);

    writeHeader(out_ptr, true, file_type, compressed, false, @intCast(payload_len));
    return HEADER_SIZE + payload_len;
}

/// Download/preview path: decrypt file bytes.
///
/// Inputs:
///   file_ptr/file_len: encrypted file bytes from storage
///   key_ptr/key_len: encryption key (passphrase)
///   out_ptr/out_len: output buffer for header + decrypted bytes
///
/// Returns: total bytes written to out_ptr (header + payload)
export fn decryptFile(
    file_ptr: [*]const u8,
    file_len: usize,
    key_ptr: [*]const u8,
    key_len: usize,
    out_ptr: [*]u8,
    out_len: usize,
) usize {
    if (out_len < HEADER_SIZE) return 0;
    if (file_len == 0 or key_len == 0) return writeError(out_ptr, out_len);

    const file_data = file_ptr[0..file_len];
    const password = key_ptr[0..key_len];

    const max_payload = out_len - HEADER_SIZE;
    const payload_start = out_ptr + HEADER_SIZE;

    const plaintext_len = encrypt.decrypt(
        file_data,
        password,
        payload_start[0..max_payload],
    ) catch {
        return writeError(out_ptr, out_len);
    };

    // Detect the original file type from the decrypted bytes
    const file_type = magic.detect(payload_start[0..plaintext_len]);

    writeHeader(out_ptr, true, file_type, false, false, @intCast(plaintext_len));
    return HEADER_SIZE + plaintext_len;
}
