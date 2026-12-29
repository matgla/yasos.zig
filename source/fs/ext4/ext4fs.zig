//
// ext4fs.zig
//
// Copyright (C) 2026 Mateusz Stadnik <matgla@live.com>
//
// This program is free software: you can redistribute it and/or
// modify it under the terms of the GNU General Public License
// as published by the Free Software Foundation, either version
// 3 of the License, or (at your option) any later version.
//
// This program is distributed in the hope that it will be
// useful, but WITHOUT ANY WARRANTY; without even the implied
// warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR
// PURPOSE. See the GNU General Public License for more details.
//
// You should have received a copy of the GNU General
// Public License along with this program. If not, see
// <https://www.gnu.org/licenses/>.
//

// ext4 through lwext4 (libs/lwext4, built by source/fs/ext4/build.zig).
//
// lwext4 is one global library: a table of registered block devices and a
// table of mount points, addressed by name. Each `Ext4Fs` takes a slot N and
// registers its device as "eN" and mounts it at "/eN/"; every path it is
// handed is rewritten under that prefix. One lock serialises every call into
// the library, as `fs_lock` does for FatFs -- lwext4's own per-mount-point
// locks would not cover the shared tables.
//
// The device is read and written in 512-byte sectors through the kernel IFile
// it was mounted from (an SD partition), under `dev_lock` like FatFs's disk
// wrapper, so the two can share a card.
//
// What the format holds is what stat reports: mode, owner, link count, and
// three timestamps, which lwext4 keeps current through the clock hook this
// module installs (ext4_set_clock). Symbolic links are real; the VFS resolves
// them, so `get` and following `stat` refuse a link rather than open it.

const std = @import("std");
const builtin = @import("builtin");

const oop = @import("interface");
const kernel = @import("kernel");
const c = @import("libc_imports").c;
pub const lwext4 = @import("lwext4");

const Ext4File = @import("ext4_file.zig").Ext4File;
const Ext4Directory = @import("ext4_directory.zig").Ext4Directory;

const log = std.log.scoped(.@"fs/ext4");

/// Every call into lwext4 holds this. Rank `fs`, like FatFs's; the two never
/// nest.
/// A lookup that reads a cold directory block from the card goes about 1.7 KB below
/// this lock on the board, 280 bytes more than on QEMU. See
/// scripts/stack_overflow_sweep.py and /proc/faultstat.
pub var lock: kernel.sync.RankedMutex(.fs) = .{ .stack_needed = 2048 };

/// Small write() calls are gathered per open file (Ext4File) and handed to
/// lwext4 as one: an ext4_fwrite costs about 1.4 ms on the board whatever its
/// length (extent lookup, block cache, inode update, all in PSRAM), so a
/// reader of the tty writing a line at a time put 45 KB/s on the card, a
/// tenth of the console's line rate, and the receive ring overflowed.
///
/// Like a page cache, the bytes have to be there for everyone else at once:
/// every entry point except a file's own write() first hands the gathered
/// bytes of every file to lwext4 (`lock_settled`), so another handle, a stat,
/// a rename or a directory listing never sees a file without its latest
/// writes. The list is under `lock`.
pub const PendingWrites = struct {
    /// Hands the bytes to lwext4 and takes the entry off the list.
    flush: *const fn (*PendingWrites) void,
    next: ?*PendingWrites = null,
    queued: bool = false,
};

var pending_head: ?*PendingWrites = null;

/// The caller holds `lock`.
pub fn queue_pending(entry: *PendingWrites) void {
    if (entry.queued) return;
    entry.next = pending_head;
    pending_head = entry;
    entry.queued = true;
}

/// The caller holds `lock`.
pub fn unqueue_pending(entry: *PendingWrites) void {
    if (!entry.queued) return;
    var link = &pending_head;
    while (link.*) |current| : (link = &current.next) {
        if (current == entry) {
            link.* = current.next;
            break;
        }
    }
    entry.next = null;
    entry.queued = false;
}

/// Hand every file's gathered bytes but `except`'s to lwext4. The caller
/// holds `lock`.
pub fn settle_pending(except: ?*PendingWrites) void {
    var cursor = pending_head;
    while (cursor) |entry| {
        const next = entry.next;
        if (entry != except) entry.flush(entry);
        cursor = next;
    }
}

/// `lock`, then every gathered write handed to lwext4: what each entry point
/// but a file's own write() takes.
pub fn lock_settled() void {
    lock.lock();
    settle_pending(null);
}

// ── Open files ────────────────────────────────────────────────────────────
//
// lwext4 knows nothing of open files: ext4_fremove frees the inode and its
// blocks at once, an open handle keeps naming the inode by number, and the next
// file created gets that number and those blocks -- the two then read and write
// each other's data. POSIX keeps the file until its last handle closes. So a
// file that is open when its last name goes (unlink, or a rename over it) is
// renamed out of the way instead, to a name in the volume's root that directory
// listings leave out, and removed for good at the last close. A power cut in
// between leaves that name behind; the next mount removes it.

/// One per open inode, however many handles it has. The list is under `lock`.
pub const OpenInode = struct {
    volume: u8,
    inode: u32,
    handles: u32,
    /// Its last name is gone: it lives under its `SetAsideName`.
    unlinked: bool,
    next: ?*OpenInode,
};

var open_head: ?*OpenInode = null;

fn find_open(volume: u8, inode: u32) ?*OpenInode {
    var cursor = open_head;
    while (cursor) |entry| : (cursor = entry.next) {
        if (entry.volume == volume and entry.inode == inode) return entry;
    }
    return null;
}

/// `mount_point` is "/eN/" and `max_volumes` keeps N one digit.
fn volume_of(mount_point: [*:0]const u8) u8 {
    return mount_point[2] - '0';
}

/// Count one more handle on `inode`. The caller holds `lock`.
pub fn note_open(allocator: std.mem.Allocator, mount_point: [*:0]const u8, inode: u32) !*OpenInode {
    const volume = volume_of(mount_point);
    if (find_open(volume, inode)) |entry| {
        entry.handles += 1;
        return entry;
    }
    const entry = try allocator.create(OpenInode);
    entry.* = .{ .volume = volume, .inode = inode, .handles = 1, .unlinked = false, .next = open_head };
    open_head = entry;
    return entry;
}

/// One handle closed; the last one on an unlinked file removes it. The caller
/// holds `lock` and has closed the lwext4 file.
pub fn note_close(allocator: std.mem.Allocator, entry: *OpenInode) void {
    entry.handles -= 1;
    if (entry.handles != 0) return;
    var link = &open_head;
    while (link.*) |current| : (link = &current.next) {
        if (current == entry) {
            link.* = entry.next;
            break;
        }
    }
    if (entry.unlinked) {
        const aside = SetAsideName.of(entry.volume, entry.inode);
        const rc = lwext4.ext4_fremove(&aside.path);
        if (rc != 0) log.warn("{s}: removing an unlinked file at its last close: errno {d}", .{ &aside.path, rc });
    }
    allocator.destroy(entry);
}

/// "/eN/.unlinked-XXXXXXXX", the inode number in hex.
const SetAsideName = struct {
    const prefix = ".unlinked-";
    const name_length = prefix.len + 8;
    path: [4 + name_length:0]u8,

    fn of(volume: u8, inode: u32) SetAsideName {
        var self: SetAsideName = .{ .path = @splat(0) };
        self.path[0..4].* = .{ '/', 'e', '0' + volume, '/' };
        self.path[4..][0..prefix.len].* = prefix.*;
        for (self.path[4 + prefix.len ..][0..8], 0..) |*digit, i| {
            digit.* = "0123456789abcdef"[(inode >> @intCast(28 - 4 * i)) & 0xf];
        }
        return self;
    }

    fn is(entry_name: []const u8) bool {
        if (entry_name.len != name_length or !std.mem.startsWith(u8, entry_name, prefix)) return false;
        for (entry_name[prefix.len..]) |ch| {
            if (std.mem.indexOfScalar(u8, "0123456789abcdef", ch) == null) return false;
        }
        return true;
    }
};

/// A set-aside file's name; only a volume's root holds them. Not for listings.
pub fn is_set_aside(entry_name: []const u8) bool {
    return SetAsideName.is(entry_name);
}

/// `full`, an lwext4 path, is the mount point itself.
pub fn is_volume_root(full: []const u8) bool {
    return std.mem.trim(u8, full, "/").len == "eN".len;
}

/// Drop the name `full` of a file that is not a directory, `inode` as it is on
/// the volume now. The caller holds `lock`.
fn remove_name(full: [:0]const u8, number: u32, inode: *lwext4.struct_ext4_inode) !void {
    const volume = volume_of(full.ptr);
    if (lwext4.ext4_inode_get_links_cnt(inode) == 1) {
        if (find_open(volume, number)) |entry| {
            const aside = SetAsideName.of(volume, number);
            try check(lwext4.ext4_frename(full.ptr, &aside.path));
            entry.unlinked = true;
            return;
        }
    }
    try check(lwext4.ext4_fremove(full.ptr));
}

/// Files a power cut left set aside. The caller holds `lock`; nothing on the
/// volume is open yet.
fn remove_set_aside(mount_point: [*:0]const u8) void {
    while (true) {
        var dir: lwext4.ext4_dir = undefined;
        if (lwext4.ext4_dir_open(&dir, mount_point) != 0) return;
        var found: ?SetAsideName = null;
        while (lwext4.ext4_dir_entry_next(&dir)) |entry| {
            const entry_name = entry.*.name[0..entry.*.name_length];
            if (!SetAsideName.is(entry_name)) continue;
            found = SetAsideName.of(volume_of(mount_point), 0);
            @memcpy(found.?.path[4..], entry_name);
            break;
        }
        _ = lwext4.ext4_dir_close(&dir);
        const aside = found orelse return;
        if (lwext4.ext4_fremove(&aside.path) != 0) return;
    }
}

/// CONFIG_EXT4_MOUNTPOINTS_COUNT in build.zig.
pub const max_volumes = 4;
var slot_in_use: [max_volumes]bool = @splat(false);

pub const sector_size = 512;

/// Called only by a profiling lwext4 build, under the filesystem lock. The
/// aggregate atomics live in the kernel's SRAM, never in a volume's PSRAM.
export fn ext4_user_block_stats(event: c_uint, value: u32) void {
    const counter: kernel.perf.CacheCounter = switch (event) {
        lwext4.EXT4_STATS_CACHE_HIT => .ext4_hits,
        lwext4.EXT4_STATS_CACHE_MISS => .ext4_misses,
        lwext4.EXT4_STATS_READ_REQUEST => .ext4_read_requests,
        lwext4.EXT4_STATS_READ_SECTORS => .ext4_read_sectors,
        lwext4.EXT4_STATS_CACHED_SECTORS => .ext4_cached_sectors,
        else => return,
    };
    kernel.perf.cache_record(counter, value);
}

/// lwext4's error codes are errno values.
pub fn to_error(rc: c_int) anyerror {
    return kernel.errno.from_errno(@intCast(rc));
}

pub fn check(rc: c_int) anyerror!void {
    if (rc != 0) return to_error(rc);
}

// ── Allocation ────────────────────────────────────────────────────────────
//
// lwext4 is built with CONFIG_USE_USER_MALLOC, so every allocation comes here
// and lands on the kernel allocator (counted, and under its lock) rather than
// on the C library's malloc underneath it. A header in front of each block
// remembers its size, which the Zig allocator needs back at free.

var c_allocator: ?std.mem.Allocator = null;
const header_size = 16;
const alignment: std.mem.Alignment = .@"16";

fn allocate(size: usize) ?[*]u8 {
    const allocator = c_allocator orelse return null;
    const block = allocator.alignedAlloc(u8, alignment, size + header_size) catch return null;
    std.mem.writeInt(usize, block[0..@sizeOf(usize)], size, .little);
    return block.ptr + header_size;
}

fn block_of(pointer: *anyopaque) []align(16) u8 {
    const base: [*]align(16) u8 = @alignCast(@as([*]u8, @ptrCast(pointer)) - header_size);
    const size = std.mem.readInt(usize, base[0..@sizeOf(usize)], .little);
    return base[0 .. size + header_size];
}

export fn ext4_user_malloc(size: usize) ?*anyopaque {
    return @ptrCast(allocate(size));
}

export fn ext4_user_calloc(count: usize, size: usize) ?*anyopaque {
    const total = std.math.mul(usize, count, size) catch return null;
    const memory = allocate(total) orelse return null;
    @memset(memory[0..total], 0);
    return @ptrCast(memory);
}

export fn ext4_user_free(pointer: ?*anyopaque) void {
    const allocator = c_allocator orelse return;
    allocator.free(block_of(pointer orelse return));
}

export fn ext4_user_realloc(pointer: ?*anyopaque, size: usize) ?*anyopaque {
    const old = pointer orelse return ext4_user_malloc(size);
    const old_block = block_of(old);
    const fresh = allocate(size) orelse return null;
    const keep = @min(size, old_block.len - header_size);
    @memcpy(fresh[0..keep], old_block[header_size..][0..keep]);
    ext4_user_free(old);
    return @ptrCast(fresh);
}

// ── Block cache buffers ───────────────────────────────────────────────────
//
// lwext4 is built with CONFIG_BLOCK_DEV_CACHE_USER_ALLOC, so each block cache
// buffer -- descriptor and one filesystem block in a single piece -- comes from
// here. Until `use_cache_memory` is called that is the kernel allocator above,
// and the cache stays at its build-time 8 blocks a volume. The kernel calls it
// at boot when the board has PSRAM: the buffers then come from the process
// pool's slow end and the cache grows to fit, so the walks every path lookup
// and allocation make (inode table, htree root and leaf, bitmaps, group
// descriptors) stop re-reading the card, at no cost to the kernel heap.
//
// The backing is taken in chunks and carved into equal slots, one size class
// per filesystem block size in use. Freed slots go back on their class's list;
// chunks are never returned, so what the cache holds is its high-water mark,
// bounded by the limits handed to lwext4.

const buffer_header = 16;
const buffer_alignment: std.mem.Alignment = .@"16";
const buffer_chunk_size = 16 * 1024;
/// Header tag of a buffer that came from the kernel allocator.
const heap_buffer: u8 = 0xff;

var cache_backing: ?std.mem.Allocator = null;
var buffer_classes: [2]BufferClass = .{ .{}, .{} };

const BufferClass = struct {
    const FreeSlot = struct { next: ?*FreeSlot };

    slot_size: usize = 0,
    free: ?*FreeSlot = null,

    fn take(self: *BufferClass, backing: std.mem.Allocator) ?[*]u8 {
        if (self.free == null) self.grow(backing);
        const slot = self.free orelse return null;
        self.free = slot.next;
        return @ptrCast(slot);
    }

    fn grow(self: *BufferClass, backing: std.mem.Allocator) void {
        const chunk = backing.alignedAlloc(u8, buffer_alignment, @max(buffer_chunk_size, self.slot_size)) catch return;
        var offset: usize = 0;
        while (offset + self.slot_size <= chunk.len) : (offset += self.slot_size) {
            self.give(chunk.ptr + offset);
        }
    }

    fn give(self: *BufferClass, memory: [*]u8) void {
        const slot: *FreeSlot = @ptrCast(@alignCast(memory));
        slot.next = self.free;
        self.free = slot;
    }
};

/// lwext4's mount points, about 2 KB each: where the block cache is when the board
/// has PSRAM, since nothing in them is an atomic and they are read a few times per
/// operation at most. Never freed; a host test's allocator would call that a leak.
fn ensure_mount_table(allocator: std.mem.Allocator) !void {
    if (lwext4.ext4_mount_table_is_set()) return;
    const backing = if (builtin.is_test) std.heap.page_allocator else cache_backing orelse allocator;
    const table = try backing.alloc(u8, lwext4.ext4_mount_table_size());
    @memset(table, 0);
    lwext4.ext4_mount_table_set(table.ptr);
}

/// Give the block cache its own memory and let it grow: `cache_blocks` per
/// mounted volume, `idle_blocks` unreferenced ones across all of them. Call
/// before mounting -- a volume sizes its cache when it mounts.
pub fn use_cache_memory(backing: std.mem.Allocator, cache_blocks: u32, idle_blocks: u32) void {
    lock.lock();
    defer lock.unlock();
    cache_backing = backing;
    lwext4.ext4_bcache_set_limits(cache_blocks, idle_blocks);
}

/// Back to the kernel heap and the build-time sizes, forgetting the slots
/// carved from the old backing. Only with nothing mounted (the host tests).
pub fn release_cache_memory() void {
    lock.lock();
    defer lock.unlock();
    cache_backing = null;
    buffer_classes = .{ .{}, .{} };
    lwext4.ext4_bcache_set_limits(0, 0);
}

fn buffer_class_for(slot_size: usize) ?u8 {
    for (&buffer_classes, 0..) |*class, index| {
        if (class.slot_size == slot_size) return @intCast(index);
    }
    for (&buffer_classes, 0..) |*class, index| {
        if (class.slot_size == 0) {
            class.slot_size = slot_size;
            return @intCast(index);
        }
    }
    return null;
}

export fn ext4_user_bcache_alloc(size: usize) ?*anyopaque {
    const slot_size = std.mem.alignForward(usize, size + buffer_header, buffer_alignment.toByteUnits());
    var tag: u8 = heap_buffer;
    var memory: ?[*]u8 = null;
    if (cache_backing) |backing| {
        if (buffer_class_for(slot_size)) |index| {
            memory = buffer_classes[index].take(backing);
            if (memory != null) tag = index;
        }
    }
    // No backing, a third block size, or the backing is full: the kernel heap,
    // which is where every buffer came from before.
    const base = memory orelse allocate(slot_size) orelse return null;
    base[0] = tag;
    return @ptrCast(base + buffer_header);
}

export fn ext4_user_bcache_free(pointer: ?*anyopaque) void {
    const base = @as([*]u8, @ptrCast(pointer orelse return)) - buffer_header;
    if (base[0] == heap_buffer) {
        ext4_user_free(base);
    } else {
        buffer_classes[base[0]].give(base);
    }
}

/// Hold (or release) write-back on the volume mounted at `mount_point`. lwext4
/// counts holders; dirty blocks are written when the last one lets go, or by a
/// flush. The caller holds `lock`.
pub fn hold_write_back(mount_point: [*:0]const u8, on: bool) void {
    const WriteBack = @typeInfo(@TypeOf(lwext4.ext4_cache_write_back)).@"fn".param_types[1].?;
    _ = lwext4.ext4_cache_write_back(mount_point, c_bool(WriteBack, on));
}

/// lwext4's clock: the kernel's wall clock, in the 32-bit seconds ext4 keeps.
fn wall_clock_seconds() callconv(.c) u32 {
    return @intCast(@min(kernel.time.realtime_seconds(), std.math.maxInt(u32)));
}

// ── Block device ──────────────────────────────────────────────────────────

/// What lwext4 holds a pointer to while mounted, so it lives on the heap and
/// never moves: the `ext4_blockdev` and its interface, and the device behind
/// them.
const Volume = struct {
    iface: lwext4.struct_ext4_blockdev_iface,
    bdev: lwext4.struct_ext4_blockdev,
    buffer: [sector_size]u8 align(4),
    device: kernel.fs.IFile,
    slot: u8,
    mounted: bool,
    device_name: [8:0]u8,
    mount_point: [8:0]u8,

    fn from_bdev(bdev: [*c]lwext4.struct_ext4_blockdev) *Volume {
        return @ptrCast(@alignCast(bdev.*.bdif.*.p_user));
    }

    fn transfer(self: *Volume, write: bool, buffer: ?*anyopaque, block: u64, count: u32) c_int {
        const length: usize = @as(usize, count) * sector_size;
        const bytes: [*]u8 = @ptrCast(buffer orelse return c.EINVAL);
        kernel.driver.dev_lock.acquire();
        defer kernel.driver.dev_lock.release();
        _ = self.device.interface.seek(@intCast(block * sector_size), c.SEEK_SET) catch return c.EIO;
        const done = if (write) self.device.interface.write(bytes[0..length]) else self.device.interface.read(bytes[0..length]);
        return if (done == @as(isize, @intCast(length))) 0 else c.EIO;
    }
};

fn bdev_open(bdev: [*c]lwext4.struct_ext4_blockdev) callconv(.c) c_int {
    _ = bdev;
    return 0;
}

fn bdev_close(bdev: [*c]lwext4.struct_ext4_blockdev) callconv(.c) c_int {
    _ = bdev;
    return 0;
}

fn bdev_read(bdev: [*c]lwext4.struct_ext4_blockdev, buffer: ?*anyopaque, block: u64, count: u32) callconv(.c) c_int {
    return Volume.from_bdev(bdev).transfer(false, buffer, block, count);
}

fn bdev_write(bdev: [*c]lwext4.struct_ext4_blockdev, buffer: ?*const anyopaque, block: u64, count: u32) callconv(.c) c_int {
    return Volume.from_bdev(bdev).transfer(true, @constCast(buffer), block, count);
}

fn initialize_stat_identity(data: *c.struct_stat, slot: u8) void {
    data.* = std.mem.zeroes(c.struct_stat);
    data.st_dev = @truncate(std.hash.Wyhash.hash(slot, "ext4") | 1);
}

/// A C `bool` for lwext4: `_Bool`, or an unsigned char when the C library's
/// stdbool.h spells it that way (yasos libc's did).
fn c_bool(comptime T: type, value: bool) T {
    return if (T == bool) value else @intFromBool(value);
}

fn timespec(seconds: u32) c.struct_timespec {
    return .{ .tv_sec = @intCast(seconds), .tv_nsec = 0 };
}

pub const Ext4Fs = oop.DeriveFromBase(kernel.fs.IFileSystem, struct {
    const Self = @This();
    _allocator: std.mem.Allocator,
    _volume: *Volume,

    pub fn init(allocator: std.mem.Allocator, device: kernel.fs.IFile) !Ext4Fs {
        lock_settled();
        defer lock.unlock();
        c_allocator = allocator;
        lwext4.ext4_set_clock(&wall_clock_seconds);

        const slot: u8 = for (&slot_in_use, 0..) |*taken, index| {
            if (!taken.*) {
                taken.* = true;
                break @intCast(index);
            }
        } else return kernel.errno.ErrnoSet.DeviceOrResourceBusy;
        errdefer slot_in_use[slot] = false;

        const volume = try allocator.create(Volume);
        errdefer allocator.destroy(volume);
        volume.* = .{
            .iface = std.mem.zeroes(lwext4.struct_ext4_blockdev_iface),
            .bdev = std.mem.zeroes(lwext4.struct_ext4_blockdev),
            .buffer = undefined,
            .device = try device.clone(),
            .slot = slot,
            .mounted = false,
            .device_name = @splat(0),
            .mount_point = @splat(0),
        };
        _ = std.fmt.bufPrint(&volume.device_name, "e{d}", .{slot}) catch unreachable;
        _ = std.fmt.bufPrint(&volume.mount_point, "/e{d}/", .{slot}) catch unreachable;
        volume.iface.open = &bdev_open;
        volume.iface.bread = &bdev_read;
        volume.iface.bwrite = &bdev_write;
        volume.iface.close = &bdev_close;
        volume.iface.ph_bsize = sector_size;
        volume.iface.ph_bcnt = device.interface.size() / sector_size;
        volume.iface.ph_bbuf = &volume.buffer;
        volume.iface.p_user = volume;
        volume.bdev.bdif = &volume.iface;
        volume.bdev.part_offset = 0;
        volume.bdev.part_size = volume.iface.ph_bcnt * sector_size;

        return Ext4Fs.init(.{
            ._allocator = allocator,
            ._volume = volume,
        });
    }

    /// `path` under this volume's mount point, NUL terminated, as lwext4 wants
    /// it. The root is the mount point itself, trailing slash included.
    pub fn full_path(self: *const Self, path: []const u8) ![:0]u8 {
        const relative = std.mem.trim(u8, path, "/");
        // By hand: a formatter's writer is on the stack of every call under this
        // lock, for two concatenated strings.
        const prefix: []const u8 = std.mem.sliceTo(&self._volume.mount_point, 0);
        // lwext4 takes an empty component for the end of the path, and `cp file
        // dir/` opens dir//file: any number of slashes is one.
        var repeats: usize = 0;
        for (relative, 0..) |ch, i| {
            if (ch == '/' and relative[i - 1] == '/') repeats += 1;
        }
        const full = try self._allocator.allocSentinel(u8, prefix.len + relative.len - repeats, 0);
        @memcpy(full[0..prefix.len], prefix);
        var to = prefix.len;
        for (relative, 0..) |ch, i| {
            if (ch == '/' and relative[i - 1] == '/') continue;
            full[to] = ch;
            to += 1;
        }
        return full;
    }

    fn mount_point(self: *const Self) [*:0]const u8 {
        return &self._volume.mount_point;
    }

    pub fn mount(self: *Self) i32 {
        lock_settled();
        defer lock.unlock();
        const volume = self._volume;
        if (volume.mounted) return 0;
        ensure_mount_table(self._allocator) catch return -1;
        if (lwext4.ext4_device_register(&volume.bdev, &volume.device_name) != 0) return -1;
        const ReadOnly = @typeInfo(@TypeOf(lwext4.ext4_mount)).@"fn".param_types[2].?;
        const rc = lwext4.ext4_mount(&volume.device_name, &volume.mount_point, c_bool(ReadOnly, false));
        if (rc != 0) {
            log.info("no ext4 filesystem on the device ({d})", .{rc});
            _ = lwext4.ext4_device_unregister(&volume.device_name);
            return -1;
        }
        volume.mounted = true;
        @call(.never_inline, remove_set_aside, .{self.mount_point()});
        return 0;
    }

    pub fn umount(self: *Self) i32 {
        lock_settled();
        defer lock.unlock();
        return self.umount_locked();
    }

    /// Dirty blocks in lwext4's cache, should a write-back hold be open.
    pub fn sync(self: *Self) i32 {
        lock_settled();
        defer lock.unlock();
        if (!self._volume.mounted) return 0;
        return if (lwext4.ext4_cache_flush(self.mount_point()) == 0) 0 else -1;
    }

    fn umount_locked(self: *Self) i32 {
        const volume = self._volume;
        if (!volume.mounted) return 0;
        _ = lwext4.ext4_cache_flush(&volume.mount_point);
        const rc = lwext4.ext4_umount(&volume.mount_point);
        _ = lwext4.ext4_device_unregister(&volume.device_name);
        volume.mounted = false;
        return if (rc == 0) 0 else -1;
    }

    pub fn delete(self: *Self) void {
        lock_settled();
        defer lock.unlock();
        _ = self.umount_locked();
        const volume = self._volume;
        slot_in_use[volume.slot] = false;
        volume.device.interface.delete();
        self._allocator.destroy(volume);
    }

    pub fn name(self: *const Self) []const u8 {
        _ = self;
        return "ext4";
    }

    /// The inode behind `path`, without following a final symbolic link.
    fn inode_of(self: *Self, full: [:0]const u8, number: *u32, inode: *lwext4.struct_ext4_inode) !void {
        _ = self;
        try check(lwext4.ext4_raw_inode_fill(full.ptr, number, inode));
    }

    fn superblock(self: *Self) ?*lwext4.struct_ext4_sblock {
        var sb: [*c]lwext4.struct_ext4_sblock = null;
        if (lwext4.ext4_get_sblock(self.mount_point(), &sb) != 0) return null;
        return sb;
    }

    /// Not through `inode_of`: an inode is 160 bytes of stack, under the whole
    /// of the lookup, for one field.
    fn mode_at(self: *Self, full: [:0]const u8) !u32 {
        _ = self;
        var mode: u32 = 0;
        try check(lwext4.ext4_mode_get(full.ptr, &mode));
        return mode;
    }

    fn mode_of(self: *Self, inode: *lwext4.struct_ext4_inode) u32 {
        return lwext4.ext4_inode_get_mode(self.superblock(), inode);
    }

    pub fn create(self: *Self, path: []const u8, mode: i32) anyerror!void {
        lock_settled();
        defer lock.unlock();
        const full = try self.full_path(path);
        defer self._allocator.free(full);
        // One flush for the lot: each call below otherwise writes the new
        // inode's table block (and the group descriptor) on its own.
        hold_write_back(self.mount_point(), true);
        defer hold_write_back(self.mount_point(), false);
        var file: lwext4.ext4_file = undefined;
        try check(lwext4.ext4_fopen(&file, full.ptr, "a"));
        _ = lwext4.ext4_fclose(&file);
        if (mode != 0) _ = lwext4.ext4_mode_set(full.ptr, @intCast(mode & 0o7777));
    }

    pub fn mkdir(self: *Self, path: []const u8, mode: i32) anyerror!void {
        lock_settled();
        defer lock.unlock();
        const full = try self.full_path(path);
        defer self._allocator.free(full);
        if (lwext4.ext4_inode_exist(full.ptr, lwext4.EXT4_DE_UNKNOWN) == 0) {
            return kernel.errno.ErrnoSet.FileExists;
        }
        try check(lwext4.ext4_dir_mk(full.ptr));
        _ = lwext4.ext4_mode_set(full.ptr, @intCast(if (mode != 0) mode & 0o7777 else 0o755));
    }

    /// True when the directory at `full` holds nothing but "." and "..".
    fn directory_is_empty(full: [:0]const u8) !bool {
        var dir: lwext4.ext4_dir = undefined;
        try check(lwext4.ext4_dir_open(&dir, full.ptr));
        defer _ = lwext4.ext4_dir_close(&dir);
        while (lwext4.ext4_dir_entry_next(&dir)) |entry| {
            const entry_name = entry.*.name[0..entry.*.name_length];
            if (!std.mem.eql(u8, entry_name, ".") and !std.mem.eql(u8, entry_name, "..")) return false;
        }
        return true;
    }

    /// unlink(2) and rmdir(2): lwext4's ext4_dir_rm deletes a whole tree, so an
    /// occupied directory is refused here first, as POSIX has it.
    pub fn unlink(self: *Self, path: []const u8) anyerror!void {
        lock_settled();
        defer lock.unlock();
        const full = try self.full_path(path);
        defer self._allocator.free(full);
        var number: u32 = 0;
        var inode: lwext4.struct_ext4_inode = undefined;
        try self.inode_of(full, &number, &inode);
        if ((self.mode_of(&inode) & 0xF000) == lwext4.EXT4_INODE_MODE_DIRECTORY) {
            if (!try directory_is_empty(full)) return kernel.errno.ErrnoSet.DirectoryNotEmpty;
            try check(lwext4.ext4_dir_rm(full.ptr));
            return;
        }
        try remove_name(full, number, &inode);
    }

    pub fn get(self: *Self, path: []const u8) anyerror!kernel.fs.Node {
        lock_settled();
        defer lock.unlock();
        const full = try self.full_path(path);
        defer self._allocator.free(full);
        const mode = @call(.never_inline, mode_at, .{ self, full }) catch return kernel.errno.ErrnoSet.NoEntry;
        switch (mode & 0xF000) {
            // Out of line, or their frames sit under the lookup above for nothing.
            lwext4.EXT4_INODE_MODE_DIRECTORY => return @call(.never_inline, Ext4Directory.InstanceType.create_node, .{ self._allocator, full }),
            lwext4.EXT4_INODE_MODE_FILE => return @call(.never_inline, Ext4File.InstanceType.create_node, .{ self._allocator, full }),
            // A link is the VFS's to follow: it resolves through readlink.
            else => return kernel.errno.ErrnoSet.NoEntry,
        }
    }

    pub fn link(self: *Self, old_path: []const u8, new_path: []const u8) anyerror!void {
        lock_settled();
        defer lock.unlock();
        const old_full = try self.full_path(old_path);
        defer self._allocator.free(old_full);
        const new_full = try self.full_path(new_path);
        defer self._allocator.free(new_full);
        try check(lwext4.ext4_flink(old_full.ptr, new_full.ptr));
    }

    /// rename(2): an existing destination is replaced, as POSIX asks --
    /// lwext4 itself refuses one. A directory may only replace an empty one.
    pub fn rename(self: *Self, old_path: []const u8, new_path: []const u8) anyerror!void {
        lock_settled();
        defer lock.unlock();
        const old_full = try self.full_path(old_path);
        defer self._allocator.free(old_full);
        const new_full = try self.full_path(new_path);
        defer self._allocator.free(new_full);
        var old_number: u32 = 0;
        var number: u32 = 0;
        var inode: lwext4.struct_ext4_inode = undefined;
        // First, so that a missing source leaves the destination alone.
        try self.inode_of(old_full, &old_number, &inode);
        if (self.inode_of(new_full, &number, &inode)) |_| {
            // Two names of one file: rename(2) does nothing.
            if (number == old_number) return;
            if ((self.mode_of(&inode) & 0xF000) == lwext4.EXT4_INODE_MODE_DIRECTORY) {
                if (!try directory_is_empty(new_full)) return kernel.errno.ErrnoSet.DirectoryNotEmpty;
                try check(lwext4.ext4_dir_rm(new_full.ptr));
            } else {
                try remove_name(new_full, number, &inode);
            }
        } else |_| {}
        try check(lwext4.ext4_frename(old_full.ptr, new_full.ptr));
    }

    /// Everything is owned by root and yasos runs as root, so existence is
    /// the whole question -- except execute, which the mode bits answer.
    pub fn access(self: *Self, path: []const u8, mode: i32, flags: i32) anyerror!void {
        _ = flags;
        lock_settled();
        defer lock.unlock();
        const full = try self.full_path(path);
        defer self._allocator.free(full);
        var number: u32 = 0;
        var inode: lwext4.struct_ext4_inode = undefined;
        self.inode_of(full, &number, &inode) catch return kernel.errno.ErrnoSet.NoEntry;
        if ((mode & c.X_OK) != 0 and (self.mode_of(&inode) & 0o111) == 0) {
            return kernel.errno.ErrnoSet.PermissionDenied;
        }
    }

    /// A fresh ext4 over the whole device: 1 KiB blocks, no journal -- what
    /// mkfs.ext4 makes. Unmounts first; mount again to use it.
    pub fn format(self: *Self) anyerror!void {
        lock_settled();
        defer lock.unlock();
        _ = self.umount_locked();
        const fs = try self._allocator.create(lwext4.struct_ext4_fs);
        defer self._allocator.destroy(fs);
        fs.* = std.mem.zeroes(lwext4.struct_ext4_fs);
        var info = std.mem.zeroes(lwext4.struct_ext4_mkfs_info);
        info.len = self._volume.bdev.part_size;
        info.block_size = 1024; // `journal` stays zero: no journal
        try check(lwext4.ext4_mkfs(fs, &self._volume.bdev, &info, lwext4.F_SET_EXT4));
    }

    pub fn stat(self: *Self, path: []const u8, data: *c.struct_stat, follow_links: bool) anyerror!void {
        lock_settled();
        defer lock.unlock();
        const full = try self.full_path(path);
        defer self._allocator.free(full);
        var number: u32 = 0;
        var inode: lwext4.struct_ext4_inode = undefined;
        self.inode_of(full, &number, &inode) catch return kernel.errno.ErrnoSet.NoEntry;
        const sb = self.superblock();
        const mode = lwext4.ext4_inode_get_mode(sb, &inode);
        // Following a link is the VFS's job; refusing sends it there.
        if (follow_links and (mode & 0xF000) == lwext4.EXT4_INODE_MODE_SOFTLINK) {
            return kernel.errno.ErrnoSet.NoEntry;
        }
        initialize_stat_identity(data, self._volume.slot);
        data.st_ino = number;
        data.st_mode = @intCast(mode);
        data.st_nlink = @intCast(lwext4.ext4_inode_get_links_cnt(&inode));
        data.st_uid = @intCast(lwext4.ext4_inode_get_uid(&inode));
        data.st_gid = @intCast(lwext4.ext4_inode_get_gid(&inode));
        const size = lwext4.ext4_inode_get_size(sb, &inode);
        data.st_size = @intCast(@min(size, std.math.maxInt(c.off_t)));
        data.st_blksize = @intCast(if (sb) |s| @as(u32, 1024) << @intCast(s.log_block_size) else 1024);
        data.st_blocks = @intCast(lwext4.ext4_inode_get_blocks_count(sb, &inode));
        data.st_atim = timespec(lwext4.ext4_inode_get_access_time(&inode));
        data.st_mtim = timespec(lwext4.ext4_inode_get_modif_time(&inode));
        data.st_ctim = timespec(lwext4.ext4_inode_get_change_inode_time(&inode));
    }

    pub fn utimens(self: *Self, path: []const u8, times: kernel.fs.TimeStamps, follow_links: bool) anyerror!void {
        _ = follow_links;
        lock_settled();
        defer lock.unlock();
        const full = try self.full_path(path);
        defer self._allocator.free(full);
        if (times.accessed) |accessed| try check(lwext4.ext4_atime_set(full.ptr, @intCast(accessed.tv_sec)));
        if (times.modified) |modified| try check(lwext4.ext4_mtime_set(full.ptr, @intCast(modified.tv_sec)));
        try check(lwext4.ext4_ctime_set(full.ptr, wall_clock_seconds()));
    }

    pub fn readlink(self: *Self, path: []const u8, buffer: []u8) anyerror!usize {
        lock_settled();
        defer lock.unlock();
        const full = try self.full_path(path);
        defer self._allocator.free(full);
        var number: u32 = 0;
        var inode: lwext4.struct_ext4_inode = undefined;
        self.inode_of(full, &number, &inode) catch return kernel.errno.ErrnoSet.NoEntry;
        if ((self.mode_of(&inode) & 0xF000) != lwext4.EXT4_INODE_MODE_SOFTLINK) {
            return kernel.errno.ErrnoSet.InvalidArgument; // not a symbolic link
        }
        var count: usize = 0;
        try check(lwext4.ext4_readlink(full.ptr, buffer.ptr, buffer.len, &count));
        return count;
    }

    pub fn symlink(self: *Self, target: []const u8, linkpath: []const u8) anyerror!void {
        lock_settled();
        defer lock.unlock();
        const full = try self.full_path(linkpath);
        defer self._allocator.free(full);
        const target_z = try self._allocator.dupeSentinel(u8, target, 0);
        defer self._allocator.free(target_z);
        try check(lwext4.ext4_fsymlink(target_z.ptr, full.ptr));
    }

    /// A final link, when following, is the VFS's to resolve -- refused with
    /// NoEntry as in `stat`.
    fn refuse_link_when_following(self: *Self, full: [:0]const u8, follow_links: bool) !void {
        var number: u32 = 0;
        var inode: lwext4.struct_ext4_inode = undefined;
        self.inode_of(full, &number, &inode) catch return kernel.errno.ErrnoSet.NoEntry;
        if (follow_links and (self.mode_of(&inode) & 0xF000) == lwext4.EXT4_INODE_MODE_SOFTLINK) {
            return kernel.errno.ErrnoSet.NoEntry;
        }
    }

    pub fn chmod(self: *Self, path: []const u8, mode: u32, follow_links: bool) anyerror!void {
        lock_settled();
        defer lock.unlock();
        const full = try self.full_path(path);
        defer self._allocator.free(full);
        try self.refuse_link_when_following(full, follow_links);
        try check(lwext4.ext4_mode_set(full.ptr, mode & 0o7777));
        try check(lwext4.ext4_ctime_set(full.ptr, wall_clock_seconds()));
    }

    pub fn chown(self: *Self, path: []const u8, uid: u32, gid: u32, follow_links: bool) anyerror!void {
        lock_settled();
        defer lock.unlock();
        const full = try self.full_path(path);
        defer self._allocator.free(full);
        try self.refuse_link_when_following(full, follow_links);
        var old_uid: u32 = 0;
        var old_gid: u32 = 0;
        try check(lwext4.ext4_owner_get(full.ptr, &old_uid, &old_gid));
        const unchanged = std.math.maxInt(u32);
        try check(lwext4.ext4_owner_set(full.ptr, if (uid == unchanged) old_uid else uid, if (gid == unchanged) old_gid else gid));
        try check(lwext4.ext4_ctime_set(full.ptr, wall_clock_seconds()));
    }

    pub fn supports_symlinks(self: *const Self) bool {
        _ = self;
        return true;
    }

    pub fn statvfs(self: *Self) anyerror!kernel.fs.FsStats {
        lock_settled();
        defer lock.unlock();
        var stats: lwext4.struct_ext4_mount_stats = undefined;
        try check(lwext4.ext4_mount_point_stats(self.mount_point(), &stats));
        return .{
            .block_size = stats.block_size,
            .total_blocks = stats.blocks_count,
            .free_blocks = stats.free_blocks_count,
            .total_files = stats.inodes_count,
            .free_files = stats.free_inodes_count,
            .name_max = 255,
        };
    }
});
