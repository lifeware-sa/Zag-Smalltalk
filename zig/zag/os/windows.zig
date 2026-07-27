// Windows counterpart to unix.zig, implemented on VirtualAlloc/VirtualFree.
//
// The unix version relies on mmap being able to reserve a large region and then
// hand back the unwanted head/tail with munmap. Windows cannot trim a
// reservation (MEM_RELEASE only accepts the base address of a whole
// reservation), so instead of over-allocating and trimming we reserve directly
// at an already-aligned address and probe upwards when that address is taken.
const std = @import("std");
const assert = std.debug.assert;
const mem = std.mem;
const windows = std.os.windows;
const os = std.posix;
pub const page_size = std.heap.page_size_min;
const trace = @import("../config.zig").trace;

pub fn MemoryAllocator(comptime Block: type) type {
    return struct {
        prealloc: []align(@sizeOf(Block)) Block,
        const Self = @This();
        pub fn new(baseAddress: usize) Self {
            return .{ .prealloc = @as([*]Block, @ptrFromInt(baseAddress))[0..0] };
        }
        fn reset(self: *Self) void {
            self.prealloc = &[0]Block{};
        }
        pub fn allocBlock(self: *Self) !*align(@sizeOf(Block)) Block {
            // this whole funtion should be locked
            if (self.prealloc.len == 0) {
                const newAlloc = try reserve(Block, @ptrCast(self.prealloc.ptr));
                self.prealloc = newAlloc;
            }
            const next = &self.prealloc[0];
            self.prealloc = self.prealloc[1..];
            return next;
        }
        pub fn allocBlockAtAddress(self: *Self, address: usize) !*align(@sizeOf(Block)) Block {
            // Unlike mmap there is no MAP_FIXED to emulate, so ask for the exact
            // address directly instead of discarding blocks until one matches.
            _ = self;
            const size = @sizeOf(Block);
            assert(address % size == 0); // a Block must be reserved at its own alignment
            const ptr = commit(@ptrFromInt(address), size) catch |err| {
                std.log.err("cannot reserve block at address 0x{x}: {}\n", .{ address, err });
                return err;
            };
            return @alignCast(@as(*Block, @ptrCast(@alignCast(ptr))));
        }
        pub fn map(_: *Self, size: usize, alignment: ?u32) ![]u8 { // aligned to alignment
            if (alignment) |a|
                return alignedMap(size, a);
            const ptr = try commit(null, size);
            return @as([*]u8, @ptrCast(ptr))[0..size];
        }
        pub fn mapFile(_: *Self, size: usize, fd: os.fd_t) ![]align(page_size) u8 {
            // Windows needs CreateFileMapping/MapViewOfFile rather than mmap of
            // an fd. Nothing in the runtime calls this yet, so fail loudly
            // instead of pretending to map the file.
            _ = .{ size, fd };
            return error.FileMappingUnsupportedOnWindows;
        }
        pub fn unmap(_: *Self, slice: []align(page_size) u8) void {
            // A Block is a sub-range of a larger reservation, and MEM_RELEASE
            // cannot free part of one, so decommit the pages instead. That
            // returns the physical memory and leaves the address range reserved.
            windows.VirtualFree(@ptrCast(slice.ptr), slice.len, windows.MEM_DECOMMIT);
        }
    };
}
const allocMultiple = 16;
// VirtualAlloc rounds reservation base addresses down to the allocation
// granularity (64 KiB), so every address we ask for must be a multiple of it.
const allocationGranularity = 64 * 1024;
// Bound the probe so an exhausted address space fails instead of looping.
const maxProbes = 1024;

fn commit(address: ?windows.LPVOID, size: usize) !windows.LPVOID {
    return windows.VirtualAlloc(address, size, windows.MEM_RESERVE | windows.MEM_COMMIT, windows.PAGE_READWRITE);
}
fn reserve(comptime T: type, hint: [*]align(page_size) u8) ![]align(@sizeOf(T)) T {
    const size = @sizeOf(T);
    const supersize = size * allocMultiple;
    assert(size % allocationGranularity == 0); // Block size must be a multiple of the allocation granularity
    var address = mem.alignForward(usize, @intFromPtr(hint), size);
    var probes: usize = 0;
    while (probes < maxProbes) : (probes += 1) {
        if (commit(@ptrFromInt(address), supersize)) |ptr| {
            trace("reserved 0x{x} bytes at 0x{x}\n", .{ supersize, address });
            return @alignCast(@as([*]T, @ptrCast(@alignCast(ptr)))[0 .. supersize / size]);
        } else |_| {
            // Something already owns that range; step to the next aligned slot.
            address += supersize;
        }
    }
    return error.OutOfMemory;
}
fn alignedMap(size: usize, alignment: usize) ![]u8 {
    assert(@as(usize, alignment) >> @as(u6, @intCast(@ctz(alignment))) == 1); // alignedMap must have a power-of-2 alignment
    assert(alignment >= page_size); // alignedMap must have a alignment >= than page_size
    // Reserve a scratch region only to learn where there is room, release it,
    // then take the aligned sub-range. Nothing else in this process competes
    // for the address space between the two calls.
    const scratch = try windows.VirtualAlloc(null, size + alignment, windows.MEM_RESERVE, windows.PAGE_READWRITE);
    const first = mem.alignForward(usize, @intFromPtr(scratch), alignment);
    windows.VirtualFree(scratch, 0, windows.MEM_RELEASE);
    const ptr = try commit(@ptrFromInt(first), size);
    return @as([*]u8, @ptrCast(ptr))[0..size];
}

test "aligned allocation is aligned and writable" {
    const alignment = 1 << 20;
    const slice = try alignedMap(alignment, alignment);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(slice.ptr) % alignment);
    slice[0] = 42;
    slice[slice.len - 1] = 43;
    try std.testing.expectEqual(@as(u8, 42), slice[0]);
}
