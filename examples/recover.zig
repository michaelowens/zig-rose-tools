// Extract a modern (hashed) ROSE VFS, recovering original file names from a
// wordlist of known paths.
//
// The modern data.idx stores 32-byte BLAKE3 path hashes instead of names. Given
// a "wordlist" index that still has plaintext paths (e.g. an older data.idx),
// this hashes each known path and matches it against the encrypted index, so
// matched entries are written to their real (lowercased) path and the rest go
// to _unmapped/<hash>.
//
//   recover <encrypted-data.idx> <wordlist-data.idx> <output-dir>

const std = @import("std");
const RoseTools = @import("rosetools");
const RoseFile = RoseTools.RoseFile;
const IDX = RoseTools.IDX;
const crypto = RoseTools.crypto;

pub fn main() !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const page = std.heap.page_allocator;
    var args = try std.process.argsWithAllocator(a);
    _ = args.skip();
    const enc_idx = args.next() orelse return error.MissingEncryptedIdx;
    const wordlist_idx = args.next() orelse return error.MissingWordlistIdx;
    const out_path = args.next() orelse return error.MissingOutputDir;

    const abs_enc = try std.fs.realpathAlloc(a, enc_idx);
    const abs_dir = std.fs.path.dirname(abs_enc).?;

    // hash -> known path (lowercased, forward slashes)
    var map = std.AutoHashMap([32]u8, []const u8).init(a);
    {
        const f = try std.fs.cwd().openFile(wordlist_idx, .{});
        defer f.close();
        var idx = IDX.init();
        try idx.read(a, try RoseFile.init(a, f, .{}));
        for (idx.file_systems) |vfs| for (vfs.files) |fi| {
            if (fi.filepath.len == 0) continue;
            try map.put(crypto.vfsPathHash(fi.filepath), try lower(a, fi.filepath));
        };
        std.debug.print("wordlist: {} path hashes\n", .{map.count()});
    }

    var idx = IDX.init();
    const enc_file = try std.fs.openFileAbsolute(abs_enc, .{});
    defer enc_file.close();
    try idx.read(a, try RoseFile.init(a, enc_file, .{}));

    try std.fs.cwd().makePath(out_path);
    var out_dir = try std.fs.cwd().openDir(out_path, .{});
    defer out_dir.close();

    var named: usize = 0;
    var unmapped: usize = 0;
    for (idx.file_systems) |vfs| {
        const vfs_path = try std.fs.path.join(a, &[_][]const u8{ abs_dir, vfs.filename });
        const vfs_file = try std.fs.openFileAbsolute(vfs_path, .{});
        defer vfs_file.close();
        for (vfs.files) |f| {
            const buf = try page.alloc(u8, f.size);
            defer page.free(buf);
            try vfs_file.seekTo(f.offset);
            try vfs_file.reader().readNoEof(buf);
            if (f.is_encrypted) crypto.decryptVfsEntry(buf);

            var hexbuf: [80]u8 = undefined;
            const rel: []const u8 = if (map.get(f.path_hash)) |known| blk: {
                named += 1;
                break :blk known;
            } else blk: {
                unmapped += 1;
                break :blk std.fmt.bufPrint(&hexbuf, "_unmapped/{}", .{std.fmt.fmtSliceHexLower(&f.path_hash)}) catch unreachable;
            };

            if (std.fs.path.dirname(rel)) |d| try out_dir.makePath(d);
            const of = try out_dir.createFile(rel, .{});
            defer of.close();
            try of.writeAll(buf);
        }
    }
    std.debug.print("done: {} named, {} unmapped (-> _unmapped/)\n", .{ named, unmapped });
}

fn lower(a: std.mem.Allocator, p: []const u8) ![]u8 {
    const out = try a.alloc(u8, p.len);
    for (p, 0..) |c, i| out[i] = if (c == '\\') '/' else std.ascii.toLower(c);
    return out;
}
