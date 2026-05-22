// Virtual File System Index

const std = @import("std");
const RoseFile = @import("../rosetools.zig").RoseFile;
const crypto = @import("../crypto.zig");
const fs = std.fs;
const testing = std.testing;

pub const IDX = struct {
    const Self = @This();

    base_version: i32 = undefined,
    current_version: i32 = undefined,
    // True when the on-disk data.idx was ChaCha20-encrypted (modern client).
    encrypted: bool = false,
    // True when file entries store a 32-byte path hash instead of a plaintext
    // path (newer modern client). Determines which VFSFileMetadata fields are
    // meaningful.
    hashed_paths: bool = false,
    file_systems: []VFSMetadata = undefined,

    pub const VFSFile = struct {
        path: []u8,
        files: u32,
    };

    pub const VFSMetadata = struct {
        filename: []u8,
        files: []VFSFileMetadata,
    };

    pub const VFSFileMetadata = struct {
        // Named (older) format: plaintext path. Empty when hashed.
        filepath: []u8 = &[_]u8{},
        // Hashed (newer) format: 32-byte path hash. Zeroed when named.
        path_hash: [32]u8 = [_]u8{0} ** 32,
        offset: u32 = 0,
        size: u32 = 0,
        block_size: u32 = 0,
        // Newer format only: modification time (seconds, as stored on disk).
        mtime: u64 = 0,
        // Older named format only.
        version: u32 = 0,
        checksum: u32 = 0,
        is_deleted: bool = false,
        is_compressed: bool = false,
        // Per-entry content is ChaCha20-encrypted in the .vfs (decrypt with
        // crypto.decryptVfsEntry). Only set by the newer format.
        is_encrypted: bool = false,
    };

    pub fn init() Self {
        return .{};
    }

    pub fn read(self: *Self, allocator: std.mem.Allocator, file: RoseFile) !void {
        // The whole index is loaded into memory because the modern client
        // ChaCha20-encrypts the entire data.idx; we decrypt in place (mirroring
        // trose's vfs_idx_decrypt) before parsing.
        try file.file.seekTo(0);
        const raw = try file.file.readToEndAlloc(allocator, 512 * 1024 * 1024);

        if (!headerLooksValid(raw)) {
            crypto.decryptIdx(raw);
            self.encrypted = true;
            if (!headerLooksValid(raw)) return error.InvalidOrUndecryptableIdx;
        }

        var fbs = std.io.fixedBufferStream(raw);
        const r = fbs.reader();

        self.base_version = try r.readIntLittle(i32);
        self.current_version = try r.readIntLittle(i32);

        const vfs_count = try r.readIntLittle(u32);
        self.file_systems = try allocator.alloc(VFSMetadata, vfs_count);

        // Read all container headers first (name + offset to its file table),
        // then visit each table, so multi-container indexes parse correctly.
        const data_offsets = try allocator.alloc(u32, vfs_count);
        defer allocator.free(data_offsets);
        for (self.file_systems, 0..) |*vfs, i| {
            vfs.filename = try readString(allocator, r, u16);
            data_offsets[i] = try r.readIntLittle(u32);
        }

        for (self.file_systems, 0..) |*vfs, i| {
            try fbs.seekTo(data_offsets[i]);
            const file_count = try r.readIntLittle(u32);

            // The file-table header that follows file_count differs by format:
            //   - named (older):  +8 bytes  -> entries start at data_offset+12
            //   - hashed (newer): +4 bytes  -> entries start at data_offset+8
            // Probe the named position: a plausible length-prefixed printable
            // path means named; otherwise treat entries as 32-byte hashes.
            const after_count = fbs.pos; // data_offset + 4
            const named_start = after_count + 8;
            const hashed_start = after_count + 4;
            self.hashed_paths = !looksLikePath(raw, named_start);
            try fbs.seekTo(if (self.hashed_paths) hashed_start else named_start);

            vfs.files = try allocator.alloc(VFSFileMetadata, file_count);

            for (vfs.files) |*f| {
                f.* = .{};
                if (self.hashed_paths) {
                    try r.readNoEof(&f.path_hash);
                    f.offset = try r.readIntLittle(u32);
                    f.size = try r.readIntLittle(u32);
                    f.mtime = try r.readIntLittle(u64);
                    f.block_size = try r.readIntLittle(u32);
                    f.is_encrypted = (try r.readByte()) == 1;
                } else {
                    f.filepath = try readString(allocator, r, u16);
                    f.offset = try r.readIntLittle(u32);
                    f.size = try r.readIntLittle(u32);
                    f.block_size = try r.readIntLittle(u32);
                    f.is_deleted = (try r.readByte()) == 1;
                    f.is_compressed = (try r.readByte()) == 1;
                    f.is_encrypted = (try r.readByte()) == 1;
                    f.version = try r.readIntLittle(u32);
                    f.checksum = try r.readIntLittle(u32);
                }
            }
        }
    }

    pub fn write(self: *Self, allocator: std.mem.Allocator, file: RoseFile) !void {
        // Writing the encrypted / hashed modern format is not implemented:
        // hashed entries cannot be reconstructed without the path-hash inputs.
        if (self.encrypted or self.hashed_paths) return error.ModernIdxWriteUnsupported;

        try file.writer.context.seekTo(0);
        try file.writer.context.setEndPos(0);
        try file.writeInt(i32, self.base_version);
        try file.writeInt(i32, self.current_version);
        try file.writeInt(u32, @as(u32, @intCast(self.file_systems.len)));

        var file_system_offsets = try allocator.alloc(u64, self.file_systems.len);
        defer allocator.free(file_system_offsets);

        for (self.file_systems, 0..) |vfs, i| {
            try file.writeString(u16, vfs.filename);
            file_system_offsets[i] = try file.writer.context.getPos();
            try file.writeInt(u32, 0);
        }

        for (self.file_systems, 0..) |vfs, i| {
            const file_offset = try file.writer.context.getPos();

            try file.writer.context.seekTo(file_system_offsets[i]);
            try file.writeInt(u32, @as(u32, @intCast(file_offset)));
            try file.writer.context.seekTo(file_offset);

            var deleted_count: u32 = 0;
            for (vfs.files) |f| {
                if (f.is_deleted) {
                    deleted_count += 1;
                }
            }

            try file.writeInt(u32, @as(u32, @intCast(vfs.files.len)));
            try file.writeInt(u32, deleted_count);
            try file.writeInt(u32, vfs.files[0].offset);

            for (vfs.files) |f| {
                try file.writeString(u16, f.filepath);
                try file.writeInt(u32, f.offset);
                try file.writeInt(u32, f.size);
                try file.writeInt(u32, f.block_size);
                try file.writeBool(f.is_deleted);
                try file.writeBool(f.is_compressed);
                try file.writeBool(f.is_encrypted);
                try file.writeInt(u32, f.version);
                try file.writeInt(u32, f.checksum);
            }
        }
    }
};

fn readString(allocator: std.mem.Allocator, reader: anytype, comptime LenT: type) ![]u8 {
    const len = try reader.readIntLittle(LenT);
    const buf = try allocator.alloc(u8, len);
    try reader.readNoEof(buf);
    return buf;
}

// A plaintext header has small versions, a small container count and a
// plausible first container-name length. Encrypted data starts with random
// bytes that fail these checks.
fn headerLooksValid(buf: []const u8) bool {
    if (buf.len < 14) return false;
    const vfs_count = std.mem.readIntSliceLittle(u32, buf[8..12]);
    if (vfs_count == 0 or vfs_count > 64) return false;
    const name_len = std.mem.readIntSliceLittle(u16, buf[12..14]);
    if (name_len == 0 or name_len > 256) return false;
    return true;
}

// True if `off` looks like a length-prefixed plaintext path: a small u16
// length followed by printable bytes. Used to tell the older named entry
// format from the newer 32-byte-hash format.
fn looksLikePath(buf: []const u8, off: usize) bool {
    if (off + 2 > buf.len) return false;
    const path_len = std.mem.readIntSliceLittle(u16, buf[off .. off + 2]);
    if (path_len == 0 or path_len > 1024) return false;
    const sample_end = @min(off + 2 + @min(@as(usize, path_len), 8), buf.len);
    var i: usize = off + 2;
    while (i < sample_end) : (i += 1) {
        const c = buf[i];
        if (c < 0x20 or c >= 0x7f) return false;
    }
    return true;
}

test "reading IDX file (named/plaintext)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const file = try fs.cwd().openFile("test_files/data.idx", .{});
    defer file.close();

    const rosefile = try RoseFile.init(allocator, file, .{});
    const filesize = try rosefile.file.getEndPos();

    var idx = IDX.init();
    try idx.read(allocator, rosefile);

    try testing.expect(filesize == try rosefile.file.getPos());
    try testing.expect(1 == idx.file_systems.len);
    try testing.expect(!idx.encrypted);
    try testing.expect(!idx.hashed_paths);
    try testing.expect(idx.file_systems[0].files[0].filepath.len > 0);
}

test "reading an encrypted, hashed-entry IDX" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // Build a minimal plaintext modern (hashed-entry) index in memory.
    var plain = std.ArrayList(u8).init(allocator);
    const w = plain.writer();
    try w.writeIntLittle(i32, 0); // base_version
    try w.writeIntLittle(i32, 0); // current_version
    try w.writeIntLittle(u32, 1); // vfs_count
    try w.writeIntLittle(u16, 8); // container name length
    try w.writeAll("rose.vfs");
    try w.writeIntLittle(u32, 26); // data_offset (header is exactly 26 bytes)
    try w.writeIntLittle(u32, 1); // file_count
    try w.writeIntLittle(u16, 0); // delete_count
    try w.writeIntLittle(u16, 0); // start_offset
    const hash = [_]u8{0xAB} ** 32;
    try w.writeAll(&hash); // 32-byte path hash
    try w.writeIntLittle(u32, 0); // offset
    try w.writeIntLittle(u32, 5170); // size
    try w.writeIntLittle(u64, 1772169199); // mtime
    try w.writeIntLittle(u32, 0); // block_size
    try w.writeByte(1); // is_encrypted

    // Encrypt it the way the client stores it (ChaCha20 is symmetric).
    crypto.decryptIdx(plain.items);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try tmp.dir.createFile("enc.idx", .{ .read = true });
    defer f.close();
    try f.writeAll(plain.items);

    const rosefile = try RoseFile.init(allocator, f, .{});
    var idx = IDX.init();
    try idx.read(allocator, rosefile);

    try testing.expect(idx.encrypted);
    try testing.expect(idx.hashed_paths);
    try testing.expectEqual(@as(usize, 1), idx.file_systems.len);
    const entry = idx.file_systems[0].files[0];
    try testing.expectEqual(@as(u32, 0), entry.offset);
    try testing.expectEqual(@as(u32, 5170), entry.size);
    try testing.expectEqual(@as(u64, 1772169199), entry.mtime);
    try testing.expect(entry.is_encrypted);
    try testing.expectEqualSlices(u8, &hash, &entry.path_hash);
}

test "writing IDX file (named round-trip)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const read_file = try fs.cwd().openFile("test_files/data.idx", .{});
    defer read_file.close();
    const read_rosefile = try RoseFile.init(allocator, read_file, .{});
    var read_idx = IDX.init();
    try read_idx.read(allocator, read_rosefile);

    var write_file = try tmp.dir.createFile("data.idx", .{ .read = true });
    defer write_file.close();
    const write_rosefile = try RoseFile.init(allocator, write_file, .{});
    try read_idx.write(allocator, write_rosefile);

    var written_idx = IDX.init();
    try written_idx.read(allocator, write_rosefile);

    try testing.expect(written_idx.base_version == read_idx.base_version);
    try testing.expect(written_idx.current_version == read_idx.current_version);
    try testing.expect(written_idx.file_systems.len == read_idx.file_systems.len);

    for (read_idx.file_systems, 0..) |vfs, i| {
        try testing.expectEqualStrings(written_idx.file_systems[i].filename, vfs.filename);

        for (vfs.files, 0..) |f, fi| {
            try testing.expectEqualStrings(written_idx.file_systems[i].files[fi].filepath, f.filepath);
            try testing.expect(written_idx.file_systems[i].files[fi].offset == f.offset);
            try testing.expect(written_idx.file_systems[i].files[fi].size == f.size);
            try testing.expect(written_idx.file_systems[i].files[fi].block_size == f.block_size);
            try testing.expect(written_idx.file_systems[i].files[fi].version == f.version);
            try testing.expect(written_idx.file_systems[i].files[fi].checksum == f.checksum);
        }
    }
}
