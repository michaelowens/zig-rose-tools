const std = @import("std");
const RoseTools = @import("rosetools");

const debug = std.debug;
const RoseFile = RoseTools.RoseFile;
const IDX = RoseTools.IDX;

pub fn main() !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var args = try std.process.argsWithAllocator(allocator);
    _ = args.skip();
    const path = args.next();

    if (path == null) {
        debug.print("no path argument given", .{});
        return;
    }

    const abs_file_path = try std.fs.realpathAlloc(allocator, path.?);
    const file = try std.fs.openFileAbsolute(abs_file_path, .{ .mode = .read_write });
    defer file.close();

    const rosefile = try RoseFile.init(allocator, file, .{});

    var idx = IDX.init();
    try idx.read(allocator, rosefile);

    debug.print("base version: {}\n", .{idx.base_version});
    debug.print("current version: {}\n", .{idx.current_version});
    debug.print("encrypted: {}  hashed paths: {}\n", .{ idx.encrypted, idx.hashed_paths });
    debug.print("file systems: {}\n\n", .{idx.file_systems.len});

    for (idx.file_systems) |vfs| {
        debug.print("path: {s}\n", .{vfs.filename});
        debug.print("files: {}\n", .{vfs.files.len});
        if (vfs.files.len > 0) {
            printEntry("1st ", vfs.files[0], idx.hashed_paths);
            printEntry("last", vfs.files[vfs.files.len - 1], idx.hashed_paths);
        }
        debug.print("\n", .{});
    }

    //try idx.write(allocator, rosefile);
}

fn printEntry(label: []const u8, f: IDX.VFSFileMetadata, hashed: bool) void {
    if (hashed) {
        debug.print("{s} file: {} (offset={} size={} enc={})\n", .{
            label, std.fmt.fmtSliceHexLower(&f.path_hash), f.offset, f.size, f.is_encrypted,
        });
    } else {
        debug.print("{s} file: {s} (offset={} size={})\n", .{ label, f.filepath, f.offset, f.size });
    }
}
