# File Pipeline — WASM Module

Client-side file processing module for the rzilient platform. Validates file types, strips image metadata, and optionally encrypts files before upload. Decrypts files for preview/download.

Built in Zig, compiled to WebAssembly. **Binary size: ~18KB.**

## Overview

Two exported functions handle the entire lifecycle:

- **`processFile`** — Upload path: validate → strip metadata → encrypt (if key provided)
- **`decryptFile`** — Download/preview path: decrypt → return original bytes

All processing happens in the browser. The server never sees plaintext when encryption is enabled.

## Supported File Types

| Type | Extensions | Validation | Metadata Stripping |
|------|-----------|------------|-------------------|
| JPEG | .jpg, .jpeg | Magic bytes `FF D8 FF` | EXIF, XMP, comments removed |
| PNG | .png | Magic bytes `89 50 4E 47` | tEXt, iTXt, zTXt, eXIf removed |
| PDF | .pdf | Magic bytes `25 50 44 46` | No stripping |
| CSV | .csv | Text heuristic (commas + newlines) | No stripping |

Any other file type is rejected with `success: false`.

## Loading the Module

```javascript
let wasmInstance = null;

const wasmResult = await WebAssembly.instantiateStreaming(
  fetch("/path/to/file_pipeline.wasm"),
  {
    env: {
      jsGetRandomBytes: (ptr, len) => {
        const buf = new Uint8Array(wasmInstance.exports.memory.buffer, ptr, len);
        crypto.getRandomValues(buf);
      }
    }
  }
);

wasmInstance = wasmResult.instance;
```

The `jsGetRandomBytes` import is required — the module uses it to generate random salt and nonce values for encryption. It must be provided at instantiation even if you don't plan to use encryption.

## Memory Layout

The module operates on shared WASM linear memory. You write inputs to specific offsets, call the function, and read results from the output offset.

```javascript
const heapBase = wasmInstance.exports.getHeapBase();
const align = 64 * 1024; // 64KB WASM page boundary
const base = Math.ceil(heapBase / align) * align;

const FILE_OFFSET = base;
const KEY_OFFSET  = base + 4 * 1024 * 1024;          // 4MB after file
const OUT_OFFSET  = base + 4 * 1024 * 1024 + 64 * 1024; // 64KB after key
const MAX_OUT     = 5 * 1024 * 1024;                  // 5MB output buffer
```

These offsets must be computed after loading — do not hardcode them.

## Output Header Format

Both functions write an 8-byte header at the start of the output buffer, followed by the payload bytes.

```
Offset  Size  Field
------  ----  -----
0       1     success    (0 = failure, 1 = success)
1       1     file_type  (0 = unknown, 1 = image, 2 = pdf, 3 = csv)
2       1     compressed (0 = no, 1 = yes — metadata was stripped)
3       1     encrypted  (0 = no, 1 = yes)
4-7     4     payload_len (u32 little-endian)
8+      N     payload bytes
```

### Parsing the header

```javascript
function parseResult(wasm, outOffset) {
  const mem = new Uint8Array(wasm.exports.memory.buffer);
  const view = new DataView(wasm.exports.memory.buffer);

  const success    = mem[outOffset] === 1;
  const fileType   = mem[outOffset + 1]; // 0=unknown, 1=image, 2=pdf, 3=csv
  const compressed = mem[outOffset + 2] === 1;
  const encrypted  = mem[outOffset + 3] === 1;
  const payloadLen = view.getUint32(outOffset + 4, true);

  const payload = success
    ? new Uint8Array(wasm.exports.memory.buffer, outOffset + 8, payloadLen).slice()
    : null;

  return { success, fileType, compressed, encrypted, payloadLen, payload };
}
```

**Important:** Call `.slice()` on the payload to copy the bytes out of WASM memory. The underlying `ArrayBuffer` can be invalidated by subsequent WASM calls.

## processFile — Upload Path

### Signature

```
processFile(
  file_ptr:  number,  // offset of file bytes in WASM memory
  file_len:  number,  // length of file bytes
  key_ptr:   number,  // offset of encryption key string
  key_len:   number,  // length of key (0 = no encryption)
  out_ptr:   number,  // offset of output buffer
  out_len:   number   // size of output buffer
) → number            // total bytes written (header + payload)
```

### Usage

```javascript
async function uploadFile(file, encryptionKey = null) {
  const fileBytes = new Uint8Array(await file.arrayBuffer());
  const keyBytes = encryptionKey
    ? new TextEncoder().encode(encryptionKey)
    : new Uint8Array(0);

  const mem = new Uint8Array(wasmInstance.exports.memory.buffer);

  // Write inputs to WASM memory
  mem.set(fileBytes, FILE_OFFSET);
  if (keyBytes.length > 0) {
    mem.set(keyBytes, KEY_OFFSET);
  }

  // Process
  const totalLen = wasmInstance.exports.processFile(
    FILE_OFFSET, fileBytes.length,
    KEY_OFFSET,  keyBytes.length,
    OUT_OFFSET,  MAX_OUT
  );

  // Parse result
  const result = parseResult(wasmInstance, OUT_OFFSET);

  if (!result.success) {
    // File type not supported — show error to user
    return { error: 'Invalid file type' };
  }

  // result.payload contains the processed bytes — upload these to your backend
  return result;
}
```

### Processing pipeline

1. **Validate** — checks magic bytes to confirm the file is actually JPEG/PNG/PDF/CSV
2. **Strip metadata** (images only) — removes EXIF, XMP, comments from JPEG; removes non-essential chunks from PNG
3. **Encrypt** (if key provided) — ChaCha20-Poly1305 with PBKDF2-derived key

When no encryption key is provided, the output is the original file bytes (with metadata stripped if it's an image).

## decryptFile — Download/Preview Path

### Signature

```
decryptFile(
  file_ptr:  number,  // offset of encrypted bytes
  file_len:  number,  // length of encrypted bytes
  key_ptr:   number,  // offset of decryption key string
  key_len:   number,  // length of key
  out_ptr:   number,  // offset of output buffer
  out_len:   number   // size of output buffer
) → number            // total bytes written (header + payload)
```

### Usage

```javascript
function decryptAndPreview(encryptedBytes, encryptionKey, originalMimeType) {
  const keyBytes = new TextEncoder().encode(encryptionKey);
  const mem = new Uint8Array(wasmInstance.exports.memory.buffer);

  // Write inputs
  mem.set(encryptedBytes, FILE_OFFSET);
  mem.set(keyBytes, KEY_OFFSET);

  // Decrypt
  const totalLen = wasmInstance.exports.decryptFile(
    FILE_OFFSET, encryptedBytes.length,
    KEY_OFFSET,  keyBytes.length,
    OUT_OFFSET,  MAX_OUT
  );

  const result = parseResult(wasmInstance, OUT_OFFSET);

  if (!result.success) {
    // Decryption failed — wrong key or corrupted data
    return null;
  }

  // Create a blob for preview or download
  const blob = new Blob([result.payload], { type: originalMimeType });
  return URL.createObjectURL(blob);
}
```

### Preview by file type

```javascript
// Image preview
const url = decryptAndPreview(encryptedBytes, key, 'image/jpeg');
imgElement.src = url;

// PDF preview
const url = decryptAndPreview(encryptedBytes, key, 'application/pdf');
iframeElement.src = url;

// CSV preview
const result = parseResult(wasmInstance, OUT_OFFSET);
const csvText = new TextDecoder().decode(result.payload);
```

Use the mime type from your database (stored at upload time), not from the WASM header. The header's `file_type` field is for validation, not for determining the mime type.

### Download

```javascript
function downloadDecryptedFile(encryptedBytes, key, filename, mimeType) {
  const url = decryptAndPreview(encryptedBytes, key, mimeType);
  if (!url) return; // decryption failed

  const a = document.createElement('a');
  a.href = url;
  a.download = filename;
  a.click();
  URL.revokeObjectURL(url);
}
```

## Image Resizing (Optional Pre-step)

The WASM module strips metadata but does not resize images. If you want to reduce large images before processing, use the browser's native APIs before passing bytes to the WASM module:

```javascript
async function resizeImage(file, maxWidth = 1920) {
  const bitmap = await createImageBitmap(file);

  if (bitmap.width <= maxWidth) return file; // no resize needed

  const scale = maxWidth / bitmap.width;
  const canvas = new OffscreenCanvas(maxWidth, Math.round(bitmap.height * scale));
  const ctx = canvas.getContext('2d');
  ctx.drawImage(bitmap, 0, 0, canvas.width, canvas.height);

  const blob = await canvas.convertToBlob({ type: file.type, quality: 0.85 });
  return new File([blob], file.name, { type: file.type });
}

// Usage: resize first, then pass to WASM for validation + stripping + encryption
const resized = await resizeImage(file);
const result = await uploadFile(resized, encryptionKey);
```

## Encryption Details

- **Algorithm:** ChaCha20-Poly1305 (AEAD)
- **Key derivation:** PBKDF2-HMAC-SHA256, 50,000 iterations
- **Key input:** Customer passphrase string from company settings
- **Per-file randomness:** 16-byte salt + 12-byte nonce generated via `crypto.getRandomValues()`
- **Overhead:** 44 bytes added to each file (16 salt + 12 nonce + 16 auth tag)

Encrypted format: `[salt:16][nonce:12][ciphertext][tag:16]`

The authentication tag ensures tamper detection — if anyone modifies the encrypted bytes or the wrong key is used, `decryptFile` will return `success: false`.

## Error Cases

| Scenario | `success` | Notes |
|----------|-----------|-------|
| Valid image, no key | `true` | Metadata stripped, returned as-is |
| Valid image, with key | `true` | Metadata stripped, then encrypted |
| Valid PDF/CSV, no key | `true` | Returned as-is (no stripping) |
| Valid PDF/CSV, with key | `true` | Encrypted |
| Invalid file type (exe, zip, etc.) | `false` | Rejected immediately |
| Empty file | `false` | Rejected |
| Wrong decryption key | `false` | Authentication fails |
| Corrupted encrypted data | `false` | Authentication fails |
| File too large for output buffer | `false` | Increase MAX_OUT |

## Complete Integration Example

```javascript
// --- Setup (once at app init) ---

let wasmInstance = null;
let FILE_OFFSET, KEY_OFFSET, OUT_OFFSET, MAX_OUT;

export async function initFilePipeline(wasmUrl) {
  const result = await WebAssembly.instantiateStreaming(fetch(wasmUrl), {
    env: {
      jsGetRandomBytes: (ptr, len) => {
        const buf = new Uint8Array(wasmInstance.exports.memory.buffer, ptr, len);
        crypto.getRandomValues(buf);
      }
    }
  });

  wasmInstance = result.instance;

  const heapBase = wasmInstance.exports.getHeapBase();
  const align = 64 * 1024;
  const base = Math.ceil(heapBase / align) * align;

  FILE_OFFSET = base;
  KEY_OFFSET  = base + 4 * 1024 * 1024;
  OUT_OFFSET  = base + 4 * 1024 * 1024 + 64 * 1024;
  MAX_OUT     = 5 * 1024 * 1024;
}

function parseResult(outOffset) {
  const mem = new Uint8Array(wasmInstance.exports.memory.buffer);
  const view = new DataView(wasmInstance.exports.memory.buffer);

  const success    = mem[outOffset] === 1;
  const fileType   = mem[outOffset + 1];
  const compressed = mem[outOffset + 2] === 1;
  const encrypted  = mem[outOffset + 3] === 1;
  const payloadLen = view.getUint32(outOffset + 4, true);

  const payload = success
    ? new Uint8Array(wasmInstance.exports.memory.buffer, outOffset + 8, payloadLen).slice()
    : null;

  return { success, fileType, compressed, encrypted, payloadLen, payload };
}

// --- Upload ---

export async function processFile(file, encryptionKey = null) {
  // Optional: resize large images first
  // const file = await resizeImage(originalFile);

  const fileBytes = new Uint8Array(await file.arrayBuffer());
  const keyBytes = encryptionKey
    ? new TextEncoder().encode(encryptionKey)
    : new Uint8Array(0);

  const mem = new Uint8Array(wasmInstance.exports.memory.buffer);
  mem.set(fileBytes, FILE_OFFSET);
  if (keyBytes.length > 0) mem.set(keyBytes, KEY_OFFSET);

  wasmInstance.exports.processFile(
    FILE_OFFSET, fileBytes.length,
    KEY_OFFSET,  keyBytes.length,
    OUT_OFFSET,  MAX_OUT
  );

  return parseResult(OUT_OFFSET);
}

// --- Preview / Download ---

export function decryptFile(encryptedBytes, encryptionKey) {
  const keyBytes = new TextEncoder().encode(encryptionKey);
  const mem = new Uint8Array(wasmInstance.exports.memory.buffer);

  mem.set(encryptedBytes, FILE_OFFSET);
  mem.set(keyBytes, KEY_OFFSET);

  wasmInstance.exports.decryptFile(
    FILE_OFFSET, encryptedBytes.length,
    KEY_OFFSET,  keyBytes.length,
    OUT_OFFSET,  MAX_OUT
  );

  return parseResult(OUT_OFFSET);
}
```

## File Sizes

| File | Size |
|------|------|
| `file_pipeline.wasm` | ~18 KB |
| WASM linear memory | 16 MB |
| Max file size | ~4 MB (limited by memory layout) |
| Encryption overhead per file | 44 bytes |
