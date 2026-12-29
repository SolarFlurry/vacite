const std = @import("std");
const Stack = @This();

items: []align(std.heap.page_size_min) usize,

const max_stack_size = std.math.maxInt(u32) + 1;

var required_alignment: u32 = std.heap.page_size_max / @sizeOf(usize);

pub fn init() error{OutOfMemory}!Stack {
    required_alignment = std.heap.pageSize() / @sizeOf(usize);

    const allocated: []align(std.heap.page_size_min) usize = @ptrCast(std.posix.mmap(
        null,
        max_stack_size,
        .{ .READ = false, .WRITE = false },
        .{ .ANONYMOUS = true, .TYPE = .PRIVATE },
        -1,
        0,
    ) catch |err| switch (err) {
        error.LockedMemoryLimitExceeded,
        error.OutOfMemory,
        error.Unexpected,
        => return error.OutOfMemory,

        // File specific errors should not happen
        error.MemoryMappingNotSupported,
        error.MappingAlreadyExists,
        error.PermissionDenied,
        error.AccessDenied,
        error.ProcessFdQuotaExceeded,
        error.SystemFdQuotaExceeded,
        => unreachable,
    });

    return .{
        .items = allocated[0..0],
    };
}

pub fn deinit(s: *Stack) void {
    std.posix.munmap(@ptrCast(s.items));
}

/// Bumps up the length of the buffer and makes it available to use. Does not decrease
/// the length.
pub fn ensureLen(s: *Stack, len: u32) std.process.ProtectMemoryError!void {
    if (s.items.len >= len) return;

    const aligned_len = std.mem.alignForward(u32, len, required_alignment);
    try std.process.protectMemory(@ptrCast(@alignCast(s.items.ptr[s.items.len..aligned_len])), .{ .read = true, .write = true });
    s.items.len = aligned_len;
}

/// Decreases the length of the buffer to `len`.
pub fn decreaseToLen(s: *Stack, len: u32) std.process.ProtectMemoryError!void {
    if (s.items.len <= len) return;

    const aligned_len = std.mem.alignForward(u32, len, required_alignment);
    try std.process.protectMemory(@ptrCast(@alignCast(s.items.ptr[aligned_len..s.items.len])), .{ .read = false, .write = false });
    s.items.len = aligned_len;
}
