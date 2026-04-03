const std = @import("std");

const ChaCha20Poly1305 = std.crypto.aead.chacha_poly.ChaCha20Poly1305;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;

pub const SaltLen = 16;
pub const NonceLen = 12;
pub const TagLen = 16;
pub const KeyLen = 32;

/// Overhead added to the ciphertext: salt + nonce + tag
pub const OVERHEAD = SaltLen + NonceLen + TagLen;

/// PBKDF2 iterations - lower than native (200k) for WASM performance.
/// Still sufficient given files are behind authentication.
const Pbkdf2Iters: u32 = 50_000;

/// Encrypted format:
///   [salt: 16 bytes] [nonce: 12 bytes] [ciphertext] [tag: 16 bytes]
pub const EncryptError = error{
    OutputTooSmall,
    KeyDerivationFailed,
};

pub const DecryptError = error{
    OutputTooSmall,
    InputTooSmall,
    KeyDerivationFailed,
    AuthenticationFailed,
};

fn deriveKey(password: []const u8, salt: *[SaltLen]u8) ![KeyLen]u8 {
    var key: [KeyLen]u8 = undefined;
    std.crypto.pwhash.pbkdf2(&key, password, salt, Pbkdf2Iters, HmacSha256) catch return error.KeyDerivationFailed;
    return key;
}

const builtin = @import("builtin");

/// Get random bytes - calls into JavaScript on WASM, uses test IO on native.
/// Native path only runs during tests.
fn fillRandom(buf: []u8) void {
    if (builtin.cpu.arch == .wasm32) {
        jsGetRandomBytes(buf.ptr, buf.len);
    } else {
        std.Io.random(std.testing.io, buf);
    }
}

/// Imported from JavaScript at instantiation time.
/// JS provides: { env: { jsGetRandomBytes: (ptr, len) => crypto.getRandomValues(...) } }
extern "env" fn jsGetRandomBytes(ptr: [*]u8, len: usize) void;

/// Encrypts plaintext using ChaCha20Poly1305.
///
/// Generates random salt and nonce internally via JavaScript's crypto.getRandomValues.
///
/// Inputs:
///   plaintext: raw file bytes
///   password: customer passphrase
///   out: output buffer, must be at least plaintext.len + OVERHEAD
///
/// Output format: [salt:16][nonce:12][ciphertext][tag:16]
///
/// Returns: total bytes written to out
pub fn encrypt(
    plaintext: []const u8,
    password: []const u8,
    out: []u8,
) EncryptError!usize {
    const total_len = plaintext.len + OVERHEAD;
    if (out.len < total_len) return error.OutputTooSmall;

    // Generate random salt and nonce
    var salt: [SaltLen]u8 = undefined;
    var nonce: [NonceLen]u8 = undefined;
    fillRandom(&salt);
    fillRandom(&nonce);

    // Derive key from passphrase
    const key = try deriveKey(password, &salt);

    // Write salt and nonce to output
    @memcpy(out[0..SaltLen], &salt);
    @memcpy(out[SaltLen..][0..NonceLen], &nonce);

    // Encrypt: ciphertext goes after salt + nonce, tag at the end
    const ct_start = SaltLen + NonceLen;
    const ct_end = ct_start + plaintext.len;
    var tag: [TagLen]u8 = undefined;

    ChaCha20Poly1305.encrypt(
        out[ct_start..ct_end],
        &tag,
        plaintext,
        &.{}, // no additional data
        nonce,
        key,
    );

    // Append tag
    @memcpy(out[ct_end..][0..TagLen], &tag);

    return total_len;
}

/// Decrypts ciphertext produced by encrypt().
///
/// Inputs:
///   encrypted: [salt:16][nonce:12][ciphertext][tag:16]
///   password: customer passphrase
///   out: output buffer, must be at least encrypted.len - OVERHEAD
///
/// Returns: bytes written to out (plaintext length)
pub fn decrypt(
    encrypted: []const u8,
    password: []const u8,
    out: []u8,
) DecryptError!usize {
    if (encrypted.len < OVERHEAD) return error.InputTooSmall;

    const plaintext_len = encrypted.len - OVERHEAD;
    if (out.len < plaintext_len) return error.OutputTooSmall;

    // Extract salt, nonce, ciphertext, tag
    var salt: [SaltLen]u8 = undefined;
    @memcpy(&salt, encrypted[0..SaltLen]);

    const nonce: *const [NonceLen]u8 = encrypted[SaltLen..][0..NonceLen];

    const ct_start = SaltLen + NonceLen;
    const ciphertext = encrypted[ct_start .. ct_start + plaintext_len];

    var tag: [TagLen]u8 = undefined;
    @memcpy(&tag, encrypted[ct_start + plaintext_len ..][0..TagLen]);

    // Derive key from passphrase
    const key = deriveKey(password, &salt) catch return error.KeyDerivationFailed;

    // Decrypt and verify
    ChaCha20Poly1305.decrypt(
        out[0..plaintext_len],
        ciphertext,
        tag,
        &.{}, // no additional data
        nonce.*,
        key,
    ) catch return error.AuthenticationFailed;

    return plaintext_len;
}

test "encrypt and decrypt round trip" {
    const plaintext = "This is a secret file for testing";
    const password = "customer_passphrase_123";

    var encrypted: [plaintext.len + OVERHEAD]u8 = undefined;
    const enc_len = try encrypt(plaintext, password, &encrypted);

    try std.testing.expectEqual(plaintext.len + OVERHEAD, enc_len);

    var decrypted: [plaintext.len]u8 = undefined;
    const dec_len = try decrypt(encrypted[0..enc_len], password, &decrypted);

    try std.testing.expectEqual(plaintext.len, dec_len);
    try std.testing.expectEqualStrings(plaintext, &decrypted);
}

test "decrypt with wrong password fails" {
    const plaintext = "Secret data";
    const correct_password = "correct123";
    const wrong_password = "wrong456";

    var encrypted: [plaintext.len + OVERHEAD]u8 = undefined;
    const enc_len = try encrypt(plaintext, correct_password, &encrypted);

    var decrypted: [plaintext.len]u8 = undefined;
    try std.testing.expectError(
        error.AuthenticationFailed,
        decrypt(encrypted[0..enc_len], wrong_password, &decrypted),
    );
}

test "decrypt with truncated input fails" {
    const short_input = "too short";
    var out: [100]u8 = undefined;
    try std.testing.expectError(
        error.InputTooSmall,
        decrypt(short_input, "password", &out),
    );
}
