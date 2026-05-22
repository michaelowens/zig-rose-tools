// VFS asset (de)obfuscation — ChaCha20 stream cipher.
//
// The modern ROSE Online client (rose-online / `trose`) stores selected VFS
// entries ChaCha20-encrypted. The key, nonce and block counter are ALL
// hard-coded in the client binary's .rodata, so in practice this is asset
// obfuscation rather than real cryptography: every encrypted entry is XOR'd
// with the same keystream (fixed key + fixed nonce + counter 0).
//
// Reverse-engineered from the Linux client `trose`:
//   - cipher : ChaCha20, IETF / RFC 8439 (96-bit nonce + 32-bit counter,
//              "expand 32-byte k" sigma, 20 rounds)
//   - usage  : keystream XOR'd over an entry's stored bytes, in place, with
//              the block counter reset to 0 for each entry.

const std = @import("std");

// std.crypto.stream.chacha.ChaCha20IETF: 32-byte key, 12-byte nonce, u32 counter.
const ChaCha20 = std.crypto.stream.chacha.ChaCha20IETF;

// ---------------------------------------------------------------------------
// data.idx index encryption.
//
// The WHOLE data.idx is ChaCha20-encrypted (counter 0 over the whole file).
// trose decrypts it in place right after reading, before parsing
// (chacha20_xor_idx @ .text:0x018177a0, via vfs_idx_decrypt @ 0x01814090,
//  called from vfs_archive_load_idx; error string "VFS Index decryption failed").
// This key is DISTINCT from the per-entry key below.
// ---------------------------------------------------------------------------

/// 256-bit idx key. Embedded in the client at .rodata:0x004521c0.
pub const idx_key = [32]u8{
    0xC2, 0x16, 0xEE, 0x60, 0x93, 0x5B, 0x2D, 0x0C,
    0x3E, 0x5C, 0x38, 0xE7, 0x8D, 0xE8, 0xDC, 0xD4,
    0x27, 0xCF, 0xEE, 0xA2, 0x65, 0x81, 0x61, 0x64,
    0xB9, 0xAB, 0x0F, 0x9D, 0xC0, 0xD6, 0x83, 0xED,
};

/// 96-bit idx nonce = ChaCha state words 13..15, each little-endian.
/// word13=0x2DCC13B5, word14=0x35A2352E, word15=0xFCD28D02
/// (from client constants 0x35A2352E2DCC13B5 and 0xFCD28D02).
pub const idx_nonce = [12]u8{
    0xB5, 0x13, 0xCC, 0x2D,
    0x2E, 0x35, 0xA2, 0x35,
    0x02, 0x8D, 0xD2, 0xFC,
};

/// Decrypt the entire data.idx in place. Call this on the raw file bytes
/// before parsing the IDX. Verified against the live rose-online client.
pub fn decryptIdx(buf: []u8) void {
    ChaCha20.xor(buf, buf, 0, idx_key, idx_nonce);
}

// ---------------------------------------------------------------------------
// Per-entry VFS content encryption (only entries with is_encrypted set).
// chacha20_xor_inplace @ 0x01817b30, via vfs_decrypt_buffer @ 0x018140d0.
// Most assets (e.g. ZMS meshes) are stored in the clear; only flagged
// entries use this. Key is DISTINCT from the idx key above.
// ---------------------------------------------------------------------------

/// 256-bit per-entry key. Embedded in the client at .rodata:0x004524c0.
pub const vfs_key = [32]u8{
    0xD2, 0x31, 0xA8, 0x99, 0xEF, 0x0B, 0x2D, 0x1B,
    0x90, 0x8A, 0x7A, 0x1D, 0xF9, 0xE7, 0xCF, 0xDF,
    0x4D, 0x44, 0xBA, 0xC4, 0x00, 0xD3, 0xFC, 0x08,
    0x0B, 0xA1, 0x10, 0x76, 0xE3, 0x66, 0x91, 0x6B,
};

/// 96-bit per-entry nonce (client constants 0xAD9B2C7657F83918 and 0x7331BE51).
pub const vfs_nonce = [12]u8{
    0x18, 0x39, 0xF8, 0x57,
    0x76, 0x2C, 0x9B, 0xAD,
    0x51, 0xBE, 0x31, 0x73,
};

/// Decrypt one encrypted VFS entry's bytes in place (only when is_encrypted).
pub fn decryptVfsEntry(buf: []u8) void {
    ChaCha20.xor(buf, buf, 0, vfs_key, vfs_nonce);
}

// ---------------------------------------------------------------------------
// VFS path hashing.
//
// The modern (hashed) index keys each entry by a 32-byte hash of its path
// rather than storing the path. The client computes it as
// BLAKE3( path.lowercased().replace('\\','/') ) — see vfs_path_hash_blake3 /
// vfs_archive_find_entry in the trose binary. Hashing a wordlist of known
// ROSE paths and matching against the index recovers the original names.
// ---------------------------------------------------------------------------

/// 32-byte VFS key hash of `path` (BLAKE3 over the lowercased, forward-slashed path).
pub fn vfsPathHash(path: []const u8) [32]u8 {
    var h = std.crypto.hash.Blake3.init(.{});
    for (path) |c| h.update(&[_]u8{if (c == '\\') @as(u8, '/') else std.ascii.toLower(c)});
    var out: [32]u8 = undefined;
    h.final(&out);
    return out;
}

test "chacha20 decrypt is symmetric (round-trips)" {
    const original = "Rose.Net.Packet test payload!!!".*;
    var buf = original;
    decryptVfsEntry(&buf); // "decrypt" arbitrary bytes...
    try std.testing.expect(!std.mem.eql(u8, &buf, &original)); // ...changes them
    decryptVfsEntry(&buf); // applying the same keystream again restores them
    try std.testing.expectEqualSlices(u8, &original, &buf);
}

test "vfsPathHash normalizes case and separators" {
    try std.testing.expectEqual(
        vfsPathHash("3DDATA\\AVATAR\\ARM.DDS"),
        vfsPathHash("3ddata/avatar/arm.dds"),
    );
}
