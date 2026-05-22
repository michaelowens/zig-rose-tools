const std = @import("std");
const RoseTools = @import("rosetools");

const debug = std.debug;
const RoseFile = RoseTools.RoseFile;
const IDX = RoseTools.IDX;
const crypto = RoseTools.crypto;

pub fn main() !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var args = try std.process.argsWithAllocator(allocator);
    _ = args.skip();
    const idx_path = args.next();
    const output_path = args.next();
    // Optional: pass `--decrypt` to ChaCha20-decrypt every extracted entry,
    // regardless of the per-entry flag. Useful for the modern (rose-online)
    // client where the whole archive is encrypted but `idx.read` does not
    // currently populate `is_encrypted`.
    const force_decrypt = blk: {
        const flag = args.next() orelse break :blk false;
        break :blk std.mem.eql(u8, flag, "--decrypt");
    };

    if (idx_path == null or output_path == null) {
        debug.print("no paths argument given, expected input idx path and output path", .{});
        return;
    }

    const abs_idx_file_path = try std.fs.realpathAlloc(allocator, idx_path.?);
    const file = try std.fs.openFileAbsolute(abs_idx_file_path, .{ .mode = .read_write });
    defer file.close();

    const abs_idx_dir = std.fs.path.dirname(abs_idx_file_path);
    const rosefile = try RoseFile.init(allocator, file, .{});

    var idx = IDX.init();
    try idx.read(allocator, rosefile);

    try std.fs.makeDirAbsolute(output_path.?);
    var dir = try std.fs.openDirAbsolute(output_path.?, .{ .no_follow = true });
    defer dir.close();

    for (idx.file_systems) |vfs| {
        debug.print("path: {s}\n", .{vfs.filename});
        debug.print("files: {}\n", .{vfs.files.len});
        debug.print("1st file: {s}\n", .{vfs.files[0].filepath});
        debug.print("last file: {s}\n\n", .{vfs.files[vfs.files.len - 1].filepath});

        const vfs_file_path = try std.fs.path.join(allocator, &[_][]const u8{ abs_idx_dir.?, vfs.filename });
        const vfs_file = try std.fs.openFileAbsolute(vfs_file_path, .{});
        defer vfs_file.close();
        const vfs_file_reader = vfs_file.reader();

        for (vfs.files) |vfs_file_metadata| {
            try vfs_file_reader.context.seekTo(vfs_file_metadata.offset);
            var file_contents = try allocator.alloc(u8, vfs_file_metadata.size);
            _ = try vfs_file_reader.read(file_contents);

            if (force_decrypt or vfs_file_metadata.is_encrypted) {
                crypto.decryptVfsEntry(file_contents);
            }

            // Older indexes carry a plaintext path; the modern (hashed) format
            // only has a 32-byte hash, so name those files by their hash hex.
            const name: []const u8 = if (vfs_file_metadata.filepath.len > 0)
                vfs_file_metadata.filepath
            else
                try std.fmt.allocPrint(allocator, "{}", .{std.fmt.fmtSliceHexLower(&vfs_file_metadata.path_hash)});

            const abs_filepath = try std.fs.path.join(allocator, &[_][]const u8{ output_path.?, name });
            const abs_filepath_dir = std.fs.path.dirname(abs_filepath);

            try dir.makePath(abs_filepath_dir.?);
            const newFile = try std.fs.createFileAbsolute(abs_filepath, .{});
            defer newFile.close();
            _ = try newFile.write(file_contents);
        }
    }
}
