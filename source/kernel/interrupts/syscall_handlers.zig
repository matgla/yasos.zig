// Copyright (c) 2025 Mateusz Stadnik
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation, either version 3 of the License, or
// (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
// GNU General Public License for more details.
//
// You should have received a copy of the GNU General Public License
// along with this program. If not, see <https://www.gnu.org/licenses/>.

const std = @import("std");
const vfmt = @import("../vfmt.zig");
const process_manager = @import("../process_manager.zig");

const Semaphore = @import("../semaphore.zig").Semaphore;
const KernelSemaphore = @import("kernel_semaphore.zig").KernelSemaphore;

const FileType = @import("../fs/ifile.zig").FileType;
const IFile = @import("../fs/ifile.zig").IFile;

const fs = @import("../fs/vfs.zig");

const kernel = @import("../kernel.zig");
const log = std.log.scoped(.syscall);

const systick = @import("systick.zig");
const time = @import("../time.zig");

const config = @import("config");

const c = @import("libc_imports").c;

const dynamic_loader = @import("../modules.zig");
const yasld = @import("yasld");

const hal = @import("hal");
const arch = @import("arch");

var kernel_allocator: std.mem.Allocator = undefined;

const uaccess = kernel.uaccess;
const ErrnoSet = kernel.errno.ErrnoSet;

/// Landing size for a path copied out of user memory: twice the system PATH_MAX,
/// matching the symlink working buffer in fs/vfs.zig. Only decides when a caller
/// gets ENAMETOOLONG -- the safety comes from `strncpy_from_user`, which clamps
/// its scan to the region the pointer lands in.
const max_user_path = 256;

pub fn init(allocator: std.mem.Allocator) void {
    kernel_allocator = allocator;
}

/// True when the pointers in the current syscall came from an untrusted caller.
/// Mirrors `system_call.caller_is_untrusted`.
fn untrusted_caller() bool {
    if (comptime !uaccess.enabled) return false;
    if (!process_manager.is_initialized()) return false;
    return !process_manager.instance.get_current_process().is_privileged();
}

/// Validate a user buffer the kernel is about to write into.
fn user_out_slice(ptr: ?*anyopaque, len: usize) ![]u8 {
    const p = ptr orelse return ErrnoSet.InvalidArgument;
    if (untrusted_caller()) try uaccess.check(@intFromPtr(p), len, .write);
    return @as([*]u8, @ptrCast(p))[0..len];
}

/// Validate a user buffer the kernel is about to read from.
fn user_in_slice(ptr: ?*const anyopaque, len: usize) ![]const u8 {
    const p = ptr orelse return ErrnoSet.InvalidArgument;
    if (untrusted_caller()) try uaccess.check(@intFromPtr(p), len, .read);
    return @as([*]const u8, @ptrCast(p))[0..len];
}

/// Validate a user pointer the kernel is about to write a `T` through.
fn user_out(comptime T: type, ptr: ?*T) !*T {
    const p = ptr orelse return ErrnoSet.InvalidArgument;
    if (untrusted_caller()) try uaccess.check(@intFromPtr(p), @sizeOf(T), .write);
    return p;
}

/// Validate a user pointer the kernel is about to read a `T` from.
fn user_in(comptime T: type, ptr: ?*const T) !*const T {
    const p = ptr orelse return ErrnoSet.InvalidArgument;
    if (untrusted_caller()) try uaccess.check(@intFromPtr(p), @sizeOf(T), .read);
    return p;
}

/// Copy a NUL-terminated user string into `dst`, bounded.
fn user_string(dst: []u8, ptr: [*c]const u8) ![]u8 {
    if (ptr == null) return ErrnoSet.InvalidArgument;
    if (comptime !uaccess.enabled) {
        const span = std.mem.span(@as([*:0]const u8, @ptrCast(ptr)));
        if (span.len >= dst.len) return ErrnoSet.NameTooLong;
        @memcpy(dst[0..span.len], span);
        return dst[0..span.len];
    }
    if (!untrusted_caller()) {
        const span = std.mem.span(@as([*:0]const u8, @ptrCast(ptr)));
        if (span.len >= dst.len) return ErrnoSet.NameTooLong;
        @memcpy(dst[0..span.len], span);
        return dst[0..span.len];
    }
    return uaccess.strncpy_from_user(dst, ptr, dst.len);
}

/// Syscalls that hand the kernel a raw kernel-object or function pointer, so no
/// range validation can make them safe: `sys_create_process` calls through an
/// `entry` pointer and an `Allocator` vtable, and the semaphore pair increments
/// through a raw `*Semaphore`. None has a caller outside the kernel's own unused
/// mutex/semaphore code, so refusing them for unprivileged callers is free.
fn reject_if_unprivileged() !void {
    if (untrusted_caller()) return ErrnoSet.NotPermitted;
}

/// Caps on what execve will accept, so a malformed vector cannot be walked
/// forever. Both are far above anything real: the longest command line in the
/// tree is a tcc invocation of a couple of dozen arguments.
const max_argv_entries = 256;
const max_arg_length = 4096;

/// Validate a NULL-terminated array of C strings handed in by userspace.
/// `clone_exec_args` walks these with no bound of its own, so this proves the
/// terminator and every string are present and readable before it starts.
fn check_user_string_vector(vector: [*c]const [*c]const u8) !void {
    if (!untrusted_caller()) return;
    if (vector == null) return;
    var i: usize = 0;
    while (i < max_argv_entries) : (i += 1) {
        try uaccess.check(@intFromPtr(vector + i), @sizeOf([*c]u8), .read);
        const entry = vector[i];
        if (entry == null) return;
        _ = try uaccess.strnlen_user(entry, max_arg_length);
    }
    return ErrnoSet.ArgumentListTooLong;
}

// most stupid way to keep track of the last file
/// Write one directory entry into the caller's buffer, capped at `capacity`. The
/// record is variable-length, so without the cap a long enough name runs off the
/// end of a buffer the caller sized itself.
fn fill_dirent(entry: kernel.fs.DirectoryEntry, dirent_address: *anyopaque, capacity: usize) isize {
    const required_space = std.mem.alignForward(usize, @sizeOf(c.dirent) - 1 + entry.name.len, @alignOf(c.dirent));
    if (required_space > capacity) return -1;
    // skip files that were already traversed
    const dirp: *c.dirent = @as(*c.dirent, @ptrCast(@alignCast(dirent_address)));
    dirp.d_ino = 0xdead;
    dirp.d_off = 0xbeef;
    dirp.d_reclen = @intCast(required_space);
    std.mem.copyForwards(u8, dirp.d_name[0..entry.name.len], entry.name);
    dirp.d_name[entry.name.len] = 0;
    return @intCast(required_space);
}

/// The open file behind a user's descriptor. EBADF for one that is not open,
/// whatever its value (it is the user's number, not something already checked).
fn get_file_from_process(fd: i32) !kernel.fs.IFile {
    const process = process_manager.instance.get_current_process();
    const maybe_handle = process.get_file_handle(fd);
    if (maybe_handle) |handle| {
        const maybe_file = handle.node.as_file();
        if (maybe_file) |file| {
            return file;
        }
        return kernel.errno.ErrnoSet.IsADirectory;
    }
    return kernel.errno.ErrnoSet.BadFileDescriptor;
}

const DirentTraverseTracker = struct {
    dirp: *allowzero c.dirent,
    offset: usize,
    count: usize,
    skipuntil: ?IFile,
    lastfile: ?IFile,
};

pub const CreateProcessCall = struct {
    allocator: std.mem.Allocator,
    entry: *const anyopaque,
    stack_size: u32,
    arg: ?*const anyopaque,
};

pub const SemaphoreEvent = struct {
    object: *Semaphore,
};

pub const VForkContext = extern struct {
    lr: usize,
    result: *volatile c.pid_t,
};

extern fn switch_to_the_first_task(with_fpu: usize) void;
extern fn push_return_address() void;
extern fn switch_to_main_task(lr: usize, with_fpu: bool) void;
var main_process_stack_pointer_before_scheduler_started: usize = 0;

pub fn sys_start_root_process(arg: *const anyopaque) !i32 {
    // Apply the (signed, usually negative) register-frame offset to the stack
    // pointer in unsigned/wrapping space. Casting the pointer through `isize`
    // first overflows on targets whose stacks live at/above 0x80000000 (e.g.
    // the QEMU mps2 kernel stack), tripping the "integer does not fit" panic.
    const base: usize = @intFromPtr(arg);
    const offset: isize = kernel.process.get_offset_of_hardware_stored_registers(config.cpu.use_fpu);
    main_process_stack_pointer_before_scheduler_started = base +% @as(usize, @bitCast(offset));
    std.log.info("Starting root process with stack pointer: {x}", .{main_process_stack_pointer_before_scheduler_started});
    switch_to_the_first_task(if (config.cpu.use_fpu) 1 else 0);
    return 0;
}

pub fn sys_stop_root_process(arg: *const anyopaque) !i32 {
    _ = arg;
    hal.time.systick.disable();
    std.log.info("Stopping root process with stack pointer: {x}", .{main_process_stack_pointer_before_scheduler_started});
    switch_to_main_task(main_process_stack_pointer_before_scheduler_started, config.cpu.use_fpu);
    return 0;
}

pub fn sys_create_process(arg: *const anyopaque) !i32 {
    // `entry` is called and `allocator` is an interface with a vtable pointer:
    // both are taken from the caller verbatim, so this is arbitrary privileged
    // code execution if an unprivileged process is allowed in.
    try reject_if_unprivileged();
    const context: *const CreateProcessCall = @ptrCast(@alignCast(arg));
    process_manager.instance.create_process(context.stack_size, context.entry, context.arg, "/") catch |err| {
        return err;
    };
    return 0;
}

pub fn sys_semaphore_acquire(arg: *const anyopaque) !i32 {
    // `object` is a raw pointer to a kernel Semaphore, incremented through and
    // used to walk the process list. An arbitrary-write primitive if unprivileged
    // callers are allowed in.
    try reject_if_unprivileged();
    const context: *const SemaphoreEvent = @ptrCast(@alignCast(arg));
    return KernelSemaphore.acquire(context.object);
}

pub fn sys_semaphore_release(arg: *const anyopaque) !i32 {
    try reject_if_unprivileged();
    const context: *const SemaphoreEvent = @ptrCast(@alignCast(arg));
    return KernelSemaphore.release(context.object);
}

// Preemptible: see `sys_open`.
pub fn sys_getpid(arg: *const anyopaque) !i32 {
    const check_parent: *const u8 = @ptrCast(@alignCast(arg));
    const process = process_manager.instance.get_current_process();
    if (check_parent.* != 0) {
        const maybe_parent = process.get_parent();
        if (maybe_parent) |parent| {
            return @intCast(parent.pid);
        }
        return 0;
    }
    return @intCast(process.pid);
}

pub fn sys_mkdir(arg: *const anyopaque) !i32 {
    const context: *const c.mkdir_context = @ptrCast(@alignCast(arg));
    const path = try determine_path_for_file(kernel_allocator, context.path, context.fd);
    defer kernel_allocator.free(path);
    try fs.get_ivfs().interface.mkdir(path, @intCast(context.mode));
    return 0;
}

// Preemptible: see `sys_open`.
/// fstat of a pipe. A pipe has no path to stat -- its descriptor is named
/// "pipe:[read]" / "pipe:[write]" -- so it is described from the open node.
/// toysh on nommu hands each subshell its state over a pipe on fd 254 and the
/// child only accepts it when fstat says S_ISFIFO; failing here broke every
/// `$(...)`. Returns false for anything that is not an open pipe.
fn stat_open_fifo(fd: i32, out: *c.struct_stat) bool {
    if (fd < 0) return false;
    const process = process_manager.instance.get_current_process();
    const handle = process.get_file_handle(fd) orelse return false;
    const file = handle.node.as_file() orelse return false;
    if (file.interface.filetype() != FileType.Fifo) return false;
    out.* = std.mem.zeroes(c.struct_stat);
    out.st_mode = c.S_IFIFO | 0o600;
    out.st_nlink = 1;
    return true;
}

pub fn sys_fstat(arg: *const anyopaque) !i32 {
    const context: *const c.fstat_context = @ptrCast(@alignCast(arg));
    const out = try user_out(c.struct_stat, context.buf);
    if (stat_open_fifo(context.fd, out)) return 0;
    const path = try determine_path_for_file(kernel_allocator, null, context.fd);
    defer kernel_allocator.free(path);
    fs.get_ivfs().interface.stat(path, context.buf, true) catch |err| {
        return err;
    };
    return 0;
}

// Preemptible: see `sys_open`.
pub fn sys_isatty(arg: *const anyopaque) !i32 {
    const fd: *const c_int = @ptrCast(@alignCast(arg));
    const process = process_manager.instance.get_current_process();
    const maybe_handle = process.get_file_handle(@intCast(fd.*));
    if (maybe_handle) |handle| {
        if (handle.node.is_file()) {
            const maybe_file = handle.node.as_file();
            if (maybe_file) |file| {
                if (file.interface.filetype() == FileType.CharDevice) {
                    return 1;
                }
            }
        }
    }
    return 0;
}

/// Every syscall that takes a path comes through here, and its 256-byte copy of the
/// path has no business in their frames, under the lookup that follows.
fn determine_path_for_file(allocator: std.mem.Allocator, maybe_path: [*c]const u8, fd: i32) ![]const u8 {
    return @call(.never_inline, determine_path_for_file_impl, .{ allocator, maybe_path, fd });
}

fn determine_path_for_file_impl(allocator: std.mem.Allocator, maybe_path: [*c]const u8, fd: i32) ![]const u8 {
    var prefix: []const u8 = "";
    if (maybe_path) |cpath| {
        // Every path-taking syscall funnels through here, which is why this is
        // where the unbounded `std.mem.span` on a user pointer had to go.
        var path_storage: [max_user_path]u8 = undefined;
        const path = try user_string(&path_storage, cpath);
        if (path.len > 0 and path[0] == '/') {
            return try allocator.dupe(u8, path);
        }
        if (fd >= 0) {
            const current_process = process_manager.instance.get_current_process();
            prefix = current_process.get_current_directory();
            const maybe_handle = current_process.get_file_handle(@intCast(fd));
            if (maybe_handle) |handle| {
                if (handle.node.is_directory()) {
                    prefix = handle.path;
                }
            } else {
                return error.CannotDeterminePathForFd;
            }
            const full_path = try vfmt.allocPrint(allocator, "{s}/{s}", .{ prefix, path });
            defer allocator.free(full_path);
            const real = try std.fs.path.resolve(allocator, &.{full_path});
            return real;
        } else {
            if (path.len > 0) {
                const current_process = process_manager.instance.get_current_process();
                const pwd = current_process.get_current_directory();
                const full_path = try vfmt.allocPrint(allocator, "{s}/{s}/{s}", .{ pwd, prefix, path });
                defer allocator.free(full_path);
                const real = try std.fs.path.resolve(allocator, &.{full_path});
                return real;
            } else {
                return try allocator.dupe(u8, path);
            }
        }
    } else if (fd >= 0) {
        const current_process = process_manager.instance.get_current_process();
        const maybe_handle = current_process.get_file_handle(@intCast(fd));
        if (maybe_handle) |handle| {
            return try allocator.dupe(u8, handle.path);
        }
    }
    return error.CannotDeterminePath;
}

// Preemptible. Each job the old `block_context_switch()` window did has a named
// lock underneath it now: the kernel-heap allocations -> `kheap`, the VFS walk
// and filesystem work -> `mount`/`fs`/`dev`, and `get_current_process()` cannot
// change under its own syscall -- it masks interrupts across the `coreid()` and
// the per-CPU slot load, so a migration in that window cannot answer with the
// process the core it left is running now. The fd table needs no lock while
// there is one thread per process.
//
// Holding the window across filesystem I/O is also what made `fs_lock`
// deadlockable on a single core: `sys_read` released its window before touching
// the file, so it could park holding `fs_lock` while a `sys_open` contended for
// it with preemption disabled and could never be rescheduled. See
// `RankedMutex.lock`.
/// Apply the `open` flags that decide where in the file the first write lands.
/// Open-time positioning only -- real `O_APPEND` also forces every write to the
/// end, which needs the flag carried on the descriptor, and no caller needs that
/// yet since each `>>` opens afresh.
fn apply_open_position_flags(fd: i32, flags: i32) !void {
    if ((flags & (c.O_TRUNC | c.O_APPEND)) == 0) return;
    if (fd < 0) return;
    var file = try get_file_from_process(@intCast(fd));
    if ((flags & c.O_TRUNC) != 0) {
        try file.interface.truncate(0);
        _ = try file.interface.seek(0, c.SEEK_SET);
    }
    if ((flags & c.O_APPEND) != 0) {
        _ = try file.interface.seek(0, c.SEEK_END);
    }
}

/// O_CLOEXEC: the new descriptor is closed by a successful exec.
fn apply_open_cloexec(fd: i32, flags: i32) void {
    if ((flags & c.O_CLOEXEC) == 0 or fd < 0) return;
    const process = process_manager.instance.get_current_process();
    if (process.get_file_handle(fd)) |handle| handle.cloexec = true;
}

pub fn sys_open(arg: *const anyopaque) !i32 {
    const context: *const c.open_context = @ptrCast(@alignCast(arg));
    const t_resolve = if (perf.enabled) perf.read_cycles() else 0;
    const path = try determine_path_for_file(kernel_allocator, context.path, context.fd);
    defer kernel_allocator.free(path);
    const process = process_manager.instance.get_current_process();
    const t_lookup = if (perf.enabled) perf.read_cycles() else 0;
    perf.open_record(.resolve, t_lookup -% t_resolve);
    const maybe_node: ?kernel.fs.Node = fs.get_ivfs().interface.get(path) catch |err| blk: {
        break :blk switch (err) {
            error.NoEntry => null,
            else => {
                if (perf.enabled) {
                    perf.open_record(.lookup, perf.read_cycles() -% t_lookup);
                    perf.open_call(false);
                }
                return err;
            },
        };
    };
    const t_attach = if (perf.enabled) perf.read_cycles() else 0;
    perf.open_record(.lookup, t_attach -% t_lookup);
    // Writing is refused up front on a read-only mount. Creating is too, by
    // the VFS itself below.
    if ((context.flags & c.O_ACCMODE) != c.O_RDONLY and fs.get_vfs().is_read_only(path)) {
        if (maybe_node) |node| {
            var owned = node;
            owned.delete();
        }
        return ErrnoSet.ReadOnlyFileSystem;
    }
    if (maybe_node) |file| {
        const fd_result = try process.attach_file(path, file);
        try apply_open_position_flags(fd_result, context.flags);
        apply_open_cloexec(fd_result, context.flags);
        if (perf.enabled) {
            perf.open_record(.attach, perf.read_cycles() -% t_attach);
            perf.open_call(true);
        }
        return fd_result;
    } else if ((context.flags & c.O_CREAT) != 0) {
        try fs.get_ivfs().interface.create(path, context.mode);
        const ifile = try fs.get_ivfs().interface.get(path);
        const fd_result = try process.attach_file(path, ifile);
        try apply_open_position_flags(fd_result, context.flags);
        apply_open_cloexec(fd_result, context.flags);
        perf.open_call(true);
        return fd_result;
    }
    // Nothing there and no O_CREAT: a probe that walked the filesystem for
    // nothing. Library search is made of these, so they are counted apart.
    perf.open_call(false);
    // ENOENT, not a bare -1. The two are not the same to a caller: libc only
    // copies an errno out of the result block when the kernel reports an error
    // (syscalls.c `trigger_syscall`), so returning -1 as a *value* left errno
    // untouched at whatever it already held. open() then failed with errno 0,
    // and a runtime that reads errno to classify the failure -- as every
    // Linux-shaped one does -- saw "no error" or, worse, a stale one from an
    // unrelated call. POSIX requires ENOENT here.
    return kernel.errno.ErrnoSet.NoEntry;
}

fn close_fd(fd: i32) i32 {
    if (fd < 0) {
        return -1;
    }
    const process = process_manager.instance.get_current_process();
    process.release_file(@intCast(fd));
    return 0;
}

// Preemptible: see `sys_open`.
pub fn sys_close(arg: *const anyopaque) !i32 {
    const fd: *const c_int = @ptrCast(@alignCast(arg));
    return close_fd(fd.*);
}

pub fn sys_exit(arg: *const anyopaque) !i32 {
    // Not protecting data: this holds PendSV off until `delete_process` has
    // moved this process off the run queue and handed the core away. Closed
    // there, or by the assembly on the vfork path, hence no `defer`.
    preempt.preempt_disable();
    const context: *const c_int = @ptrCast(@alignCast(arg));
    const process = process_manager.instance.get_current_process();
    process.append_tty_newline_on_exit();
    // Report real execution time (load/relocate boundary → exit), separate from
    // the dynamic-load time emitted as `# tprof load`. Correlate by pid.
    if (perf.enabled and process.cold._exec_loaded_time != 0) {
        const run_us = hal.time.get_time_us() - process.cold._exec_loaded_time;
        perf.trace("run pid={d} us={d} code={d}", .{ process.pid, run_us, context.* });
        // The same syscall/IO totals tcc prints for itself under -bench, but
        // from the kernel at exit, so it works for every program -- ls, cat,
        // vi, a compiled test binary -- none of which can be asked to dump.
        // The window is this image's life (the counters were reset at exec);
        // for tcc it shows only what happened after its own dump reset them.
        const sys = perf.summary();
        // `cyc=` says whether the *_us figures mean anything: on a target
        // without a live DWT_CYCCNT (QEMU) they are all 0 while the call and
        // byte counts are still real.
        perf.trace("syscyc pid={d} cyc={s}", .{ process.pid, if (perf.has_cycle_counter()) "on" else "off" });
        perf.trace("sysprof pid={d} calls={d} us={d} handler_us={d} load_us={d} read={d}/{d} write={d}/{d} dropped={d} top={d}:{d}/{d},{d}:{d}/{d},{d}:{d}/{d}", .{
            process.pid,    sys.calls,        sys.total_us,
            sys.handler_us, process.cold._load_us, sys.read_bytes,
            sys.read_us,    sys.write_bytes,  sys.write_us,
            sys.dropped,    sys.top[0].id,    sys.top[0].calls,
            sys.top[0].us,  sys.top[1].id,    sys.top[1].calls,
            sys.top[1].us,  sys.top[2].id,    sys.top[2].calls,
            sys.top[2].us,
        });
        // Where write()/close() time goes: the card, or the filesystem above it.
        const disk_stats = perf.disk_summary();
        perf.dump_cache(process.pid);
        if (disk_stats.writes != 0 or disk_stats.reads != 0) {
            perf.trace("diskprof pid={d} writes={d}/{d}blk/{d}us cardwait={d}us reads={d}/{d}blk/{d}us", .{
                process.pid,
                disk_stats.writes,
                disk_stats.write_blocks,
                disk_stats.write_us,
                disk_stats.wait_us,
                disk_stats.reads,
                disk_stats.read_blocks,
                disk_stats.read_us,
            });
        }
        const open_stats = perf.open_summary();
        if (open_stats.calls != 0) {
            perf.trace("openprof pid={d} calls={d} misses={d} resolve_us={d} lookup_us={d} attach_us={d} rf_hdrs={d} rf_reads={d} rf_allocs={d} rf_hdr_us={d} kheap={d}/{d}us mount_us={d} fsget_us={d} walk_us={d} node_us={d}", .{
                process.pid,
                open_stats.calls,
                open_stats.misses,
                open_stats.us[@backingInt(perf.OpenPhase.resolve)],
                open_stats.us[@backingInt(perf.OpenPhase.lookup)],
                open_stats.us[@backingInt(perf.OpenPhase.attach)],
                open_stats.headers,
                open_stats.reads,
                open_stats.name_allocs,
                open_stats.header_us,
                open_stats.heap_calls,
                open_stats.heap_us,
                open_stats.mount_us,
                open_stats.fsget_us,
                open_stats.walk_us,
                open_stats.node_us,
            });
        }
        // Where mmap/munmap time actually goes. Printed next to sysprof so the
        // syscall total and its dominant contributor are read together.
        const pool_stats = perf.pool_summary();
        if (pool_stats.allocs != 0 or pool_stats.frees != 0) {
            perf.trace("poolclear pid={d} sram={d}B/{d}us psram={d}B/{d}us", .{
                process.pid,
                pool_stats.clear_bytes[0],
                pool_stats.clear_us[0],
                pool_stats.clear_bytes[1],
                pool_stats.clear_us[1],
            });
            perf.trace("poolprof pid={d} allocs={d} frees={d} pages={d} cleared={d} max={d} hits={d} misses={d} sram={d} psram={d} scan_us={d} mark_us={d} book_us={d} clear_us={d} flookup_us={d} fmark_us={d}", .{
                process.pid,                                            pool_stats.allocs,
                pool_stats.frees,                                       pool_stats.pages,
                pool_stats.cleared_bytes,                               pool_stats.max_bytes,
                pool_stats.cache_hits,                                  pool_stats.cache_misses,
                pool_stats.tier_allocs[0],                              pool_stats.tier_allocs[1],
                pool_stats.us[@backingInt(perf.PoolPhase.scan)],        pool_stats.us[@backingInt(perf.PoolPhase.mark)],
                pool_stats.us[@backingInt(perf.PoolPhase.book)],        pool_stats.us[@backingInt(perf.PoolPhase.clear)],
                pool_stats.us[@backingInt(perf.PoolPhase.free_lookup)], pool_stats.us[@backingInt(perf.PoolPhase.free_mark)],
            });
        }
        // Peak page usage per tier during this run: psram_pk > 0 means the
        // process spilled out of fast SRAM into slow PSRAM (a likely cause of
        // across-the-board slowness). Pages are 4 KiB.
        const pool = process_manager.instance.get_process_memory_pool();
        perf.trace("mem pid={d} sram_pk={d} sram_cap={d} psram_pk={d} psram_cap={d} kheap_now={d} kheap_pk={d} kheap_phys={d}", .{
            process.pid,
            pool.peak_used_pages(0),
            pool.region_page_count(0),
            pool.peak_used_pages(1),
            pool.region_page_count(1),
            kernel.memory.heap.malloc.get_usage(),
            kernel.memory.heap.malloc.get_peak_usage(),
            system_stubs.kernel_heap_physical_used(),
        });
        // Per-process footprint at this exit: attributes pool pages to each live
        // pid (the exiting process + any vfork-suspended parent shell still
        // resident) so toybox/tcc memory reductions are measurable per process.
        pool.dump_usage_by_pid();
    }
    // Encode in Linux wait-status format: normal exit = (code << 8)
    // so that WEXITSTATUS/WIFEXITED macros work correctly.
    // A tracee killed by its tracer (PTRACE_KILL) reports the signal instead:
    // WIFSIGNALED, WTERMSIG.
    const wait_status = if (process.kill_signal != 0) @as(i32, process.kill_signal) else @as(i32, context.*) << 8;
    if (process._parent) |parent| {
        parent.child_exit_code = wait_status;
    }
    process_manager.instance.delete_process(process.pid, wait_status);

    return context.*;
}

// Preemptible throughout. The window used to be released explicitly before the
// read, leaving the transfer preemptible while the rest of the file path held
// its window across the I/O -- the asymmetry that made `fs_lock` deadlockable on
// a single core. See `sys_open`.
pub fn sys_read(arg: *const anyopaque) !i32 {
    const context: *const c.read_context = @ptrCast(@alignCast(arg));
    const process = process_manager.instance.get_current_process();
    // The kernel is about to write `count` bytes of file data through `buf`
    // while running privileged. Unchecked, read(fd, &kernel_ram, n) overwrites
    // the kernel with attacker-chosen file contents.
    const destination = try user_out_slice(context.buf, context.count);
    const result_out = try user_out(isize, context.result);
    const maybe_handle = process.get_file_handle(context.fd);
    if (maybe_handle) |handle| {
        var maybe_file = handle.node.as_file();
        if (maybe_file) |*file| {
            result_out.* = file.interface.read(destination);
            // Safe, serialized point to flush the buffered kernel log to SD
            // (no-op unless CONFIG_INSTRUMENTATION_LOG_TO_SD and data pending).
            kernel.file_log.drain();
            // A blocking read a signal cut short (the console, a pipe).
            if (result_out.* < 0 and process.signal_pending()) return ErrnoSet.InterruptedSystemCall;
            return 0;
        }
    }
    return 0;
}
/// Upper bound on the descriptor set one `poll` may carry. The scan below is
/// linear and runs once per slice of the wait, so an unbounded `nfds` is a way
/// for a process to make the kernel walk an arbitrarily long user array with
/// preemption disabled nowhere but at its own mercy. 64 is well past what any
/// tool in this rootfs asks for.
const max_poll_fds: usize = 64;

/// How long the wait sleeps between readiness passes. `sleep_for_us` hands the
/// core back once the remaining time reaches a tick (1 ms), so two ticks is the
/// smallest slice that reliably yields rather than spinning out the tail.
const poll_slice_us: u64 = 2000;

/// POSIX `poll`. Readiness itself comes from `IFile.poll`, which every file type
/// answers without blocking; the waiting is here, so one sleeping process covers
/// the whole descriptor set instead of one wait per descriptor.
///
/// `timeout` is in milliseconds: negative waits indefinitely, 0 makes this a
/// pure readiness probe, positive bounds the wait. Between passes it sleeps
/// rather than parking on a wait queue -- no file type in this kernel has one a
/// poller could join, and `sleep_for_us` yields the core, so the cost of an idle
/// wait is a context switch per slice rather than a spin.
///
/// `revents` is written back through the caller's array in place, the same shape
/// `sys_read` uses for its buffer.
pub fn sys_poll(arg: *const anyopaque) !i32 {
    const context: *const c.poll_context = @ptrCast(@alignCast(arg));
    if (context.nfds > max_poll_fds) return ErrnoSet.InvalidArgument;
    const count: usize = @intCast(context.nfds);

    // `poll(NULL, 0, timeout)` is a legal sleep, so an empty set skips the
    // pointer check that would reject the null it is allowed to pass.
    var fds: []c.struct_pollfd = &.{};
    if (count != 0) {
        const bytes = try user_out_slice(@ptrCast(context.fds), count * @sizeOf(c.struct_pollfd));
        fds = @as([*]c.struct_pollfd, @ptrCast(@alignCast(bytes.ptr)))[0..count];
    }

    // Saturating, and read once: `get_time_us` on the qemu boards accumulates a
    // 32-bit timer non-atomically and can step backwards, so the deadline has to
    // be an absolute stamp rather than a running subtraction. See `sleep_for_us`.
    const deadline: ?u64 = if (context.timeout < 0)
        null
    else
        hal.time.get_time_us() +| (@as(u64, @intCast(context.timeout)) * 1000);

    while (true) {
        var ready: i32 = 0;
        for (fds) |*entry| {
            entry.revents = 0;
            // POSIX: a negative fd is skipped, and is not an error.
            if (entry.fd < 0) continue;
            if (entry.fd > std.math.maxInt(u16)) {
                entry.revents = c.POLLNVAL;
                ready += 1;
                continue;
            }
            var file = get_file_from_process(@intCast(entry.fd)) catch {
                // A descriptor the process does not hold counts towards the
                // return value; it is reported, not an error for the whole call.
                entry.revents = c.POLLNVAL;
                ready += 1;
                continue;
            };
            const revents = file.interface.poll(entry.events);
            if (revents != 0) {
                entry.revents = revents;
                ready += 1;
            }
        }
        if (ready != 0) return ready;

        var slice = poll_slice_us;
        if (deadline) |d| {
            const now = hal.time.get_time_us();
            if (now >= d) return 0;
            slice = @min(slice, d - now);
        }
        if (!process_manager.instance.get_current_process().sleep_for_us_interruptible(slice))
            return ErrnoSet.InterruptedSystemCall;
    }
}

/// kill(2).  Another process gets the signal through
/// `ProcessManager.send_signal`; the caller itself (pid 0 too: it is its own
/// process group) ends here and now unless it ignores or catches the signal,
/// its exit reporting the signal.
pub fn sys_kill(arg: *const anyopaque) !i32 {
    const context: *const c.kill_context = @ptrCast(@alignCast(arg));
    const process = process_manager.instance.get_current_process();
    if (context.pid < 0) return ErrnoSet.NotPermitted;
    if (context.pid != 0 and context.pid != process.pid) return process_manager.instance.send_signal(context.pid, context.sig);
    if (context.sig < 0 or context.sig > 31) return ErrnoSet.InvalidArgument;
    if (context.sig == 0) return 0;
    if (!process.signal_is_fatal(@intCast(context.sig))) return 0;
    // Same hand-off as `sys_exit`; closed by `delete_process`.
    preempt.preempt_disable();
    process_manager.instance.delete_process(process.pid, context.sig);
    return 0;
}

/// sigaction(2): what a signal does to the caller (libc signal.c).  There are
/// no handlers to run, so the kernel keeps only whether the signal is ignored,
/// caught (both: it does not end the process) or left to its default.
pub fn sys_sigaction(arg: *const anyopaque) !i32 {
    const context: *const c.sigaction_context = @ptrCast(@alignCast(arg));
    if (context.sig < 1 or context.sig > 31) return ErrnoSet.InvalidArgument;
    const process = process_manager.instance.get_current_process();
    const bit = @as(u32, 1) << @intCast(context.sig);
    if (context.old) |old| {
        const out = try user_out(c_int, old);
        out.* = if (process.sig_ignored & bit != 0) 1 else if (process.sig_handled & bit != 0) 2 else 0;
    }
    if (context.disposition < 0) return 0;
    if (context.sig == c.SIGKILL or context.sig == c.SIGSTOP) return ErrnoSet.InvalidArgument;
    process.sig_ignored &= ~bit;
    process.sig_handled &= ~bit;
    switch (context.disposition) {
        0 => {},
        1 => process.sig_ignored |= bit,
        else => process.sig_handled |= bit,
    }
    return 0;
}

// Preemptible throughout; see `sys_read` for why the old release-before-the-I/O
// shape was actively harmful rather than merely inconsistent.
pub fn sys_write(arg: *const anyopaque) !i32 {
    const context: *const c.write_context = @ptrCast(@alignCast(arg));
    const process = process_manager.instance.get_current_process();

    // Unchecked, write(fd, &kernel_ram, n) copies kernel memory out to a file.
    const data = try user_in_slice(context.buf, context.count);
    const result_out = try user_out(isize, context.result);

    const maybe_handle = process.get_file_handle(context.fd);
    if (maybe_handle) |handle| {
        var maybe_file = handle.node.as_file();
        if (maybe_file) |*file| {
            const is_tty = file.interface.filetype() == FileType.CharDevice;
            result_out.* = file.interface.write(data);
            if (result_out.* < 0 and process.signal_pending()) return ErrnoSet.InterruptedSystemCall;
            if (result_out.* == -1 and file.interface.filetype() == FileType.Fifo) {
                return file.as(kernel.fs.PipeFile).data().write_error();
            }
            // A file that knows why it failed returns -errno (RamFsFile);
            // plain -1 stays the "no reason given" it always was.
            if (result_out.* < -1) {
                const code: u16 = @intCast(@min(-result_out.*, std.math.maxInt(u16)));
                result_out.* = -1;
                return kernel.errno.from_errno(code);
            }
            if (is_tty and result_out.* > 0) {
                process.record_tty_output(context.fd, data[0..@intCast(result_out.*)]);
            }
        }
        // Safe, serialized point to flush the buffered kernel log to SD.
        kernel.file_log.drain();
        return 0;
    }
    // No such descriptor. EBADF rather than a bare -1: returning -1 as a value
    // leaves errno at whatever the last failing call set (see the note in
    // sys_open), so a caller that classifies failures by errno is told
    // something untrue about an unrelated call.
    return kernel.errno.ErrnoSet.BadFileDescriptor;
}

pub fn sys_vfork(arg: *const anyopaque) !i32 {
    const context: *const c.vfork_context = @ptrCast(@alignCast(arg));
    // The child's pid is written back through this pointer from inside vfork.
    _ = try user_out(c.pid_t, context.pid);
    return try process_manager.instance.vfork(context);
}

// Preemptible: see `sys_open`.
pub fn sys_unlink(arg: *const anyopaque) !i32 {
    const context: *const c.unlink_context = @ptrCast(@alignCast(arg));
    const path = try determine_path_for_file(kernel_allocator, context.pathname, context.dirfd);
    defer kernel_allocator.free(path);
    // unlinkat(2): a directory goes only with AT_REMOVEDIR (rmdir), anything else
    // only without it.  A filesystem's own unlink removes either, so this is where
    // unlink of a directory is EISDIR -- what callers such as Zig's deleteTree take
    // as "a directory, recurse" -- and not whatever the filesystem says about it.
    // Not following a symlink: a link to a directory is unlinked like a file.
    var st: c.struct_stat = undefined;
    try fs.get_ivfs().interface.stat(path, &st, false);
    const is_dir = (st.st_mode & c.S_IFMT) == c.S_IFDIR;
    const remove_dir = (context.flags & at_removedir) != 0;
    if (is_dir and !remove_dir) return kernel.errno.ErrnoSet.IsADirectory;
    if (!is_dir and remove_dir) return kernel.errno.ErrnoSet.NotADirectory;
    try fs.get_ivfs().interface.unlink(path);
    return 0;
}

/// unlinkat(2)'s AT_REMOVEDIR, Linux's value (libc fcntl.h, and what Zig passes).
const at_removedir = 0x200;
pub fn sys_link(arg: *const anyopaque) !i32 {
    const context: *const c.link_context = @ptrCast(@alignCast(arg));
    const old_path = try determine_path_for_file(kernel_allocator, context.oldpath, context.olddirfd);
    defer kernel_allocator.free(old_path);
    const new_path = try determine_path_for_file(kernel_allocator, context.newpath, context.newdirfd);
    defer kernel_allocator.free(new_path);
    try fs.get_ivfs().interface.link(old_path, new_path);
    return 0;
}

/// renameat2(2). The flags argument is accepted and ignored except for the one
/// value that changes the outcome: RENAME_NOREPLACE has to fail when the
/// destination exists, rather than silently replacing it.
pub fn sys_renameat2(arg: *const anyopaque) !i32 {
    const context: *const c.rename_context = @ptrCast(@alignCast(arg));
    const old_path = try determine_path_for_file(kernel_allocator, context.oldpath, context.olddirfd);
    defer kernel_allocator.free(old_path);
    const new_path = try determine_path_for_file(kernel_allocator, context.newpath, context.newdirfd);
    defer kernel_allocator.free(new_path);
    if ((context.flags & c.RENAME_NOREPLACE) != 0) {
        var existing = fs.get_ivfs().interface.get(new_path) catch |err| switch (err) {
            error.NoEntry => null,
            else => return err,
        };
        if (existing) |*node| {
            node.delete();
            return kernel.errno.ErrnoSet.FileExists;
        }
    }
    try fs.get_ivfs().interface.rename(old_path, new_path);
    return 0;
}

// Preemptible: see `sys_open`.
pub fn sys_stat(arg: *const anyopaque) !i32 {
    const context: *const c.stat_context = @ptrCast(@alignCast(arg));
    const out = try user_out(c.struct_stat, context.statbuf);
    // libc's fstat() is this call with no path.
    if (context.pathname == null and stat_open_fifo(context.fd, out)) return 0;
    const path = try determine_path_for_file(kernel_allocator, context.pathname, context.fd);
    defer kernel_allocator.free(path);
    fs.get_ivfs().interface.stat(path, context.statbuf, context.follow_links != 0) catch |err| {
        return err;
    };
    return 0;
}

pub fn sys_getentropy(arg: *const anyopaque) !i32 {
    _ = arg;
    return kernel.errno.ErrnoSet.NotImplemented;
}

// Preemptible: see `sys_open`.
pub fn sys_lseek(arg: *const anyopaque) !i32 {
    const context: *const c.lseek_context = @ptrCast(@alignCast(arg));
    const result_out = try user_out(c.off_t, context.result);
    var file = try get_file_from_process(context.fd);
    const position = try file.interface.seek(@intCast(context.offset), context.whence);
    // Past what a 32-bit off_t holds -- any seek towards the end of an SD
    // card over 2 GiB. EFBIG rather than the panic an @intCast would be;
    // lseek64 is the way to get there.
    result_out.* = std.math.cast(c.off_t, position) orelse return ErrnoSet.FileTooLarge;
    return 0;
}

/// symlinkat(2). The target is stored as given, relative or not.
pub fn sys_symlink(arg: *const anyopaque) !i32 {
    const context: *const c.symlink_context = @ptrCast(@alignCast(arg));
    var target_storage: [max_user_path]u8 = undefined;
    const target = try user_string(&target_storage, context.target);
    if (target.len == 0) return ErrnoSet.NoEntry;
    const linkpath = try determine_path_for_file(kernel_allocator, context.linkpath, context.dirfd);
    defer kernel_allocator.free(linkpath);
    try fs.get_ivfs().interface.symlink(target, linkpath);
    return 0;
}

/// fchmodat(2) and fchmod(2) (a null path names the open file `fd`).
pub fn sys_chmod(arg: *const anyopaque) !i32 {
    const context: *const c.chmod_context = @ptrCast(@alignCast(arg));
    const path = try determine_path_for_file(kernel_allocator, context.path, context.fd);
    defer kernel_allocator.free(path);
    const follow = (context.flags & c.AT_SYMLINK_NOFOLLOW) == 0;
    try fs.get_vfs().chmod(path, @intCast(context.mode & 0o7777), follow);
    return 0;
}

/// fchownat(2), fchown(2), lchown(2). An id of -1 (all ones in uid_t) is
/// left as it is.
pub fn sys_chown(arg: *const anyopaque) !i32 {
    const context: *const c.chown_context = @ptrCast(@alignCast(arg));
    const path = try determine_path_for_file(kernel_allocator, context.path, context.fd);
    defer kernel_allocator.free(path);
    const follow = (context.flags & c.AT_SYMLINK_NOFOLLOW) == 0;
    const unchanged = std.math.maxInt(u32);
    const uid: u32 = if (context.uid == std.math.maxInt(c.uid_t)) unchanged else context.uid;
    const gid: u32 = if (context.gid == std.math.maxInt(c.gid_t)) unchanged else context.gid;
    try fs.get_vfs().chown(path, uid, gid, follow);
    return 0;
}

/// ptrace(2): the requests and their limits are in libc sys/ptrace.h. The
/// work is in ProcessManager (`ptrace_*`), under `proctable_lock`; here only
/// the caller's pointers are checked and copied.
pub fn sys_ptrace(arg: *const anyopaque) !i32 {
    const context: *const c.ptrace_context = @ptrCast(@alignCast(arg));
    const pm = &process_manager.instance;
    const pid = context.pid;
    const address = @intFromPtr(context.addr);
    const Regs = arch.process.UserRegisters;
    const FpRegs = arch.process.FpRegisters;
    switch (context.request) {
        c.PTRACE_TRACEME => return pm.ptrace_traceme(),
        c.PTRACE_ATTACH => return pm.ptrace_attach(pid),
        c.PTRACE_CONT, c.PTRACE_DETACH, c.PTRACE_KILL, c.PTRACE_INTERRUPT => {
            return pm.ptrace_resume(context.request, pid, @intFromPtr(context.data));
        },
        c.PTRACE_PEEKTEXT, c.PTRACE_PEEKDATA => {
            const out = try user_out(u32, @ptrCast(@alignCast(context.data)));
            out.* = try pm.ptrace_peek(pid, address);
            return 0;
        },
        c.PTRACE_POKETEXT, c.PTRACE_POKEDATA => {
            try pm.ptrace_poke(pid, address, @truncate(@intFromPtr(context.data)));
            return 0;
        },
        c.PTRACE_GETREGS => {
            const out = try user_out(Regs, @ptrCast(@alignCast(context.data)));
            out.* = try pm.ptrace_get_registers(pid);
            return 0;
        },
        c.PTRACE_SETREGS => {
            const in = try user_in(Regs, @ptrCast(@alignCast(context.data)));
            const registers = in.*;
            try pm.ptrace_set_registers(pid, &registers);
            return 0;
        },
        // A word of `struct user_regs`, at a byte offset.
        c.PTRACE_PEEKUSER, c.PTRACE_POKEUSER => {
            if (address % 4 != 0 or address >= @sizeOf(Regs)) return kernel.errno.ErrnoSet.InputOutputError;
            var registers = try pm.ptrace_get_registers(pid);
            const words: *[@sizeOf(Regs) / 4]u32 = @ptrCast(&registers);
            if (context.request == c.PTRACE_PEEKUSER) {
                const out = try user_out(u32, @ptrCast(@alignCast(context.data)));
                out.* = words[address / 4];
                return 0;
            }
            words[address / 4] = @truncate(@intFromPtr(context.data));
            try pm.ptrace_set_registers(pid, &registers);
            return 0;
        },
        c.PTRACE_GETVFPREGS => {
            const out = try user_out(FpRegs, @ptrCast(@alignCast(context.data)));
            out.* = try pm.ptrace_get_fp_registers(pid);
            return 0;
        },
        c.PTRACE_SETVFPREGS => {
            const in = try user_in(FpRegs, @ptrCast(@alignCast(context.data)));
            const registers = in.*;
            try pm.ptrace_set_fp_registers(pid, &registers);
            return 0;
        },
        // Not there: a debugger steps with breakpoints.
        c.PTRACE_SINGLESTEP => return kernel.errno.ErrnoSet.NotImplemented,
        else => return kernel.errno.ErrnoSet.InputOutputError,
    }
}

/// lseek(2) with a 64-bit offset, for block devices bigger than 2 GiB.
pub fn sys_lseek64(arg: *const anyopaque) !i32 {
    const context: *const c.lseek64_context = @ptrCast(@alignCast(arg));
    const result_out = try user_out(c.off64_t, context.result);
    var file = try get_file_from_process(context.fd);
    result_out.* = try file.interface.seek(context.offset, context.whence);
    return 0;
}

pub fn sys_wait(arg: *const anyopaque) !i32 {
    _ = arg;
    return kernel.errno.ErrnoSet.NotImplemented;
}
pub fn sys_times(arg: *const anyopaque) !i32 {
    _ = arg;
    return kernel.errno.ErrnoSet.NotImplemented;
}

// Preemptible: see `sys_open`.
pub fn sys_getdents(arg: *const anyopaque) !i32 {
    const context: *const c.getdents_context = @ptrCast(@alignCast(arg));

    const result_out = try user_out(isize, context.result);
    result_out.* = -1;
    if (context.dirp == null) return -1;
    // `fill_dirent` writes a variable-length record whose size depends on the
    // entry name, so the caller's buffer has to be good for all `count` bytes
    // and the write has to be capped to them.
    _ = try user_out_slice(@ptrCast(context.dirp), context.count);

    const process = process_manager.instance.get_current_process();
    const maybe_handle = process.get_file_handle(context.fd);
    if (maybe_handle) |handle| {
        // if iterator not exists create one
        const diriter: ?*kernel.fs.IDirectoryIterator = handle.get_iterator() catch null;
        // still can be null if path not exists or is not a directory
        if (diriter) |it| {
            const maybe_entry = it.interface.next();
            if (maybe_entry) |entry| {
                result_out.* = fill_dirent(entry, context.dirp, context.count);
            } else {
                handle.remove_iterator();
            }
        }
        return 0;
    }
    return -1;
}

/// Validate the pointer an ioctl op carries in its integer-or-pointer `arg`. The
/// set of pointer-taking ops is small and closed, so it is enumerated here next
/// to the dispatch; anything not listed takes an integer.
fn check_ioctl_arg(op: i32, raw: isize) !void {
    if (!untrusted_caller()) return;
    const ptr: usize = @bitCast(raw);
    const access: uaccess.Access, const size: usize = switch (op) {
        c.TCGETS => .{ .write, @sizeOf(c.termios) },
        c.TCSETS, c.TCSETSW, c.TCSETSF => .{ .read, @sizeOf(c.termios) },
        c.TIOCGWINSZ => .{ .write, @sizeOf(c.struct_winsize) },
        c.FIONREAD => .{ .write, @sizeOf(c_int) },
        @backingInt(kernel.fs.IoctlCommonCommands.GetMemoryMappingStatus) => .{ .write, @sizeOf(kernel.fs.FileMemoryMapAttributes) },
        else => return,
    };
    switch (access) {
        .read => try uaccess.check(ptr, size, .read),
        .write => try uaccess.check(ptr, size, .write),
    }
}

pub fn sys_ioctl(arg: *const anyopaque) !i32 {
    const context: *const c.ioctl_context = @ptrCast(@alignCast(arg));
    try check_ioctl_arg(context.op, context.arg);
    var file = try get_file_from_process(context.fd);
    // arg is a signed ssize_t carrying "int or void*"; a user pointer at/above
    // 0x80000000 is negative as ssize_t, so reinterpret the bits (@bitCast)
    // rather than @intCast (which would trip "integer does not fit").
    return file.interface.ioctl(context.op, @ptrFromInt(@as(usize, @bitCast(context.arg))));
}

pub fn sys_gettimeofday(arg: *const anyopaque) !i32 {
    const context: *const c.gettimeofday_context = @ptrCast(@alignCast(arg));
    // The wall clock, not the boot counter: `gettimeofday` is what `date`, the
    // filesystems and every timestamp in userspace read. It is still the boot
    // counter underneath, just shifted by whatever `settimeofday` was told, so
    // a caller timing a duration across two of these gets the same answer it
    // always did.
    const now_us = time.realtime_us();

    if (context.tv) |tv| {
        const out = try user_out(c.struct_timeval, tv);
        out.tv_sec = @intCast(@divTrunc(now_us, 1_000_000));
        out.tv_usec = @intCast(@mod(now_us, 1_000_000));
    }

    if (context.tz) |tz| {
        const out = try user_out(c.struct_timezone, tz);
        out.tz_minuteswest = 0;
        out.tz_dsttime = 0;
    }

    return 0;
}

/// Move the wall clock. `tz` is accepted and ignored, exactly as Linux does:
/// there is no kernel timezone here, and userspace does its own conversion.
///
/// Unprivileged callers are allowed. There is no capability model to check
/// against on this system, and the practical caller is the smoke harness
/// handing the board the host's clock over a serial shell that does not run as
/// root.
pub fn sys_settimeofday(arg: *const anyopaque) !i32 {
    const context: *const c.settimeofday_context = @ptrCast(@alignCast(arg));
    const tv = context.tv orelse return ErrnoSet.InvalidArgument;
    const in = try user_in(c.struct_timeval, tv);
    if (in.tv_sec < 0 or in.tv_usec < 0 or in.tv_usec >= 1_000_000) {
        return ErrnoSet.InvalidArgument;
    }
    const seconds: u64 = @intCast(in.tv_sec);
    const micros: u64 = @intCast(in.tv_usec);
    time.set_realtime_us(seconds * 1_000_000 + micros);
    return 0;
}

/// Resolve one `utimensat` timespec against the current time.
///
/// UTIME_NOW and UTIME_OMIT live in `tv_nsec` and are resolved here rather than
/// in each filesystem: they are a syscall-ABI detail, and a filesystem that had
/// to know them would be one more place to get the sentinel comparison wrong.
fn resolve_utimens_stamp(entry: c.struct_timespec, now: c.struct_timespec) !?c.struct_timespec {
    if (entry.tv_nsec == c.UTIME_OMIT) return null;
    if (entry.tv_nsec == c.UTIME_NOW) return now;
    if (entry.tv_nsec < 0 or entry.tv_nsec >= 1_000_000_000) return ErrnoSet.InvalidArgument;
    return entry;
}

// Preemptible: see `sys_open`.
pub fn sys_utimensat(arg: *const anyopaque) !i32 {
    const context: *const c.utimensat_context = @ptrCast(@alignCast(arg));
    const now = time.now_timespec();

    // A null `times` means "both timestamps to now", which is plain `touch`.
    var stamps = kernel.fs.TimeStamps.now(now);
    if (context.times) |times| {
        // Both entries are validated as one two-element read: they are adjacent
        // in the caller's array, and checking them separately would let the
        // second be swapped out between the check and the use.
        const in = try user_in([2]c.struct_timespec, @ptrCast(@alignCast(times)));
        stamps = .{
            .accessed = try resolve_utimens_stamp(in[0], now),
            .modified = try resolve_utimens_stamp(in[1], now),
        };
    }

    // Even a request that omits both timestamps goes through the lookup: it
    // still has to fail on a path that does not exist, and it still moves the
    // change time, which is the one `utimens` can never be asked to leave.
    const path = try determine_path_for_file(kernel_allocator, context.pathname, context.fd);
    defer kernel_allocator.free(path);
    try fs.get_ivfs().interface.utimens(path, stamps, (context.flags & c.AT_SYMLINK_NOFOLLOW) == 0);
    return 0;
}

// Preemptible: see `sys_open`.
pub fn sys_readlink(arg: *const anyopaque) !i32 {
    const context: *const c.readlink_context = @ptrCast(@alignCast(arg));
    if (context.bufsiz == 0) return ErrnoSet.InvalidArgument;
    const buffer = try user_out_slice(context.buf, context.bufsiz);
    const path = try determine_path_for_file(kernel_allocator, context.pathname, context.fd);
    defer kernel_allocator.free(path);
    // No terminator and no error on truncation, which is readlink(2)'s contract:
    // the caller sizes the buffer from `st_size` and terminates it itself.
    const written = try fs.get_ivfs().interface.readlink(path, buffer);
    return @intCast(written);
}

pub fn sys_waitpid(arg: *const anyopaque) !i32 {
    const context: *const c.waitpid_context = @ptrCast(@alignCast(arg));
    if (context.status) |status| _ = try user_out(c_int, status);
    // A caller that does not want the status still needs somewhere for the
    // handler to put it; the local is discarded.
    var discarded: c_int = 0;
    const out = context.status orelse &discarded;
    return process_manager.instance.waitpid(context.pid, out, context.options);
}

/// exec(2) follows a symbolic link to the program, and the only links this
/// kernel has are procfs's /proc/<pid>/exe (see ProcFs.readlink). toysh on a
/// nommu system re-enters itself for every subshell with
/// execv("/proc/self/exe", ...); without this that exec failed, so every
/// `$(...)` and backquote in a script killed the shell. Takes ownership of
/// `path` and returns the path to load (the link's target, or `path` itself).
fn resolve_exec_link(path: []const u8) ![]const u8 {
    if (!std.mem.startsWith(u8, path, "/proc/")) return path;
    var buffer: [max_user_path]u8 = undefined;
    const length = fs.get_ivfs().interface.readlink(path, buffer[0..]) catch return path;
    const target = try kernel_allocator.dupe(u8, buffer[0..length]);
    kernel_allocator.free(path);
    return target;
}

/// A `#!` script turned into an exec of its interpreter.
const ShebangExec = struct {
    interpreter: []const u8, // kernel_allocator, handed to prepare_exec as its path
    argv: [*c][*c]u8, // points into `block`
    block: []usize, // pointer array + strings, freed by prepare_exec
};

/// `#!interpreter [argument]` on a script's first line: exec runs the
/// interpreter with argv = { interpreter, [argument,] script, argv[1..] }, as
/// Linux does (the rest of the line after the interpreter is one argument).
/// Every autoconf `configure` starts with `#! /bin/sh`; without this the
/// loader rejected them as a bad image. Null for anything that is not a `#!`
/// file; ENOEXEC for a `#!` line it cannot use.
///
/// The head bytes come from the file's mapping when it has one -- every romfs
/// image does -- so sniffing a YAFF binary costs no I/O at all, and a script
/// that is resident pays no read either. Ownership: the caller's node is
/// retained by the caller on every result. On a non-script, the caller
/// hands it to the loader instead
/// of looking the same path up a second time. `path` names the script for the
/// rewritten argv; nothing is looked up with it.
fn shebang_exec(node: *kernel.fs.Node, path: []const u8, argv: [*c][*c]u8) !?ShebangExec {
    var file = node.as_file() orelse return null;
    var attr: kernel.fs.FileMemoryMapAttributes = .{
        .is_memory_mapped = false,
        .mapped_address_r = null,
        .mapped_address_w = null,
    };
    _ = file.interface.ioctl(@backingInt(kernel.fs.IoctlCommonCommands.GetMemoryMappingStatus), &attr);
    var head: [128]u8 = undefined;
    const text: []const u8 = if (attr.mapped_address_r) |address| blk: {
        // The mapping is the file's bytes in XIP; only the first line is
        // wanted, so the length is clamped rather than read from the file.
        const bytes: [*]const u8 = @ptrCast(address);
        const size = file.interface.size();
        const keep: usize = if (size > head.len) head.len else @intCast(size);
        break :blk bytes[0..keep];
    } else blk: {
        var filled: usize = 0;
        while (filled < head.len) {
            const got = file.interface.read(head[filled..]);
            if (got < 0) return ErrnoSet.InputOutputError;
            if (got == 0) break;
            const count: usize = @intCast(got);
            if (count > head.len - filled) return ErrnoSet.InputOutputError;
            filled += count;
            if (filled >= 2 and (head[0] != '#' or head[1] != '!')) break;
            if (std.mem.indexOfScalar(u8, head[0..filled], '\n') != null) break;
        }
        break :blk head[0..filled];
    };
    if (text.len < 3 or text[0] != '#' or text[1] != '!') return null;
    const line_end = std.mem.indexOfScalar(u8, text, '\n') orelse return ErrnoSet.ExecFormatError;
    const line = std.mem.trim(u8, text[2..line_end], " \t\r");
    const split = std.mem.indexOfAny(u8, line, " \t");
    const interpreter = if (split) |i| line[0..i] else line;
    const argument: ?[]const u8 = if (split) |i| blk: {
        const rest = std.mem.trim(u8, line[i..], " \t");
        break :blk if (rest.len > 0) rest else null;
    } else null;
    if (interpreter.len == 0 or interpreter[0] != '/') return ErrnoSet.ExecFormatError;

    var argc: usize = 0;
    while (argv[argc] != null) : (argc += 1) {}
    const new_argc = 1 + @as(usize, if (argument != null) 1 else 0) + 1 + (if (argc > 0) argc - 1 else 0);
    const ptr_bytes = (new_argc + 1) * @sizeOf([*c]u8);
    const str_bytes = interpreter.len + 1 + (if (argument) |a| a.len + 1 else 0) + path.len + 1;
    const words = try kernel_allocator.alloc(usize, (ptr_bytes + str_bytes + @sizeOf(usize) - 1) / @sizeOf(usize));
    errdefer kernel_allocator.free(words);
    const bytes = std.mem.sliceAsBytes(words);
    const ptrs: [*][*c]u8 = @ptrCast(words.ptr);
    var offset: usize = ptr_bytes;
    var slot: usize = 0;
    for ([_]?[]const u8{ interpreter, argument, path }) |maybe| {
        const s = maybe orelse continue;
        @memcpy(bytes[offset .. offset + s.len], s);
        bytes[offset + s.len] = 0;
        ptrs[slot] = @ptrCast(&bytes[offset]);
        slot += 1;
        offset += s.len + 1;
    }
    var i: usize = 1;
    while (i < argc) : (i += 1) {
        ptrs[slot] = argv[i];
        slot += 1;
    }
    ptrs[slot] = null;
    return .{
        .interpreter = try kernel_allocator.dupe(u8, interpreter),
        .argv = @ptrCast(ptrs),
        .block = words,
    };
}

pub fn sys_execve(arg: *const anyopaque) !i32 {
    const context: *const c.execve_context = @ptrCast(@alignCast(arg));
    if (context.argv == null) return ErrnoSet.InvalidArgument;
    // prepare_exec -> clone_exec_args walks both vectors and spans every entry,
    // so they have to be proven well-formed before it starts.
    try check_user_string_vector(context.argv);
    try check_user_string_vector(context.envp);
    // libc declares them read-only at every level; the exec path only reads
    // them too, but takes the C `char **` shape.
    const user_argv: [*c][*c]u8 = @ptrCast(@constCast(context.argv));
    const user_envp: [*c][*c]u8 = @ptrCast(@constCast(context.envp));
    // These hold 256-byte buffers, and the load below runs on this same stack.
    var path = try @call(.never_inline, resolve_exec_link, .{try determine_path_for_file(kernel_allocator, context.filename, -1)});
    var argv = user_argv;
    var scratch: ?[]usize = null;
    // One path resolution per exec: this node is what the `#!` sniff reads and
    // what the loader installs, so a filesystem without a lookup cache (FAT,
    // MMC) pays one walk per exec instead of two. A script swaps in its
    // interpreter's node -- the script's own is released first, and the
    // interpreter is looked up here rather than inside the loader, so a `#!`
    // exec costs two lookups (script, interpreter) and not three. The node is
    // released inside `load_executable_node` on every exit, including the ones
    // that install no image, and `prepare_exec` reaches that load before
    // anything of its own can fail -- the vfork handoff that skips defers
    // happens after it.
    const resolve_start_us = hal.time.get_time_us();
    var to_load = fs.get_ivfs().interface.get(path) catch |err| {
        kernel_allocator.free(path);
        return err;
    };
    const maybe_script = @call(.never_inline, shebang_exec, .{ &to_load, path, user_argv }) catch |err| {
        to_load.delete();
        kernel_allocator.free(path);
        return err;
    };
    if (maybe_script) |script| {
        to_load.delete();
        kernel_allocator.free(path);
        path = script.interpreter;
        argv = script.argv;
        scratch = script.block;
        to_load = fs.get_ivfs().interface.get(path) catch |err| {
            kernel_allocator.free(path);
            kernel_allocator.free(scratch.?);
            return err;
        };
    }
    // Path is freed inside prepare_exec after load_executable, because
    // prepare_exec may not return normally (vfork context switch bypasses defers).
    // The same goes for the `#!` argument block, once it has been copied.
    //
    // Neither vector is unwrapped: `execve(path, argv, NULL)` is allowed, and
    // `clone_exec_args` reads a null envp as an empty environment.
    return process_manager.instance.prepare_exec(path, argv, user_envp, kernel_allocator, &scratch, &to_load, resolve_start_us) catch |err| {
        if (scratch) |block| kernel_allocator.free(block);
        return err;
    };
}

/// `pipe(2)` / `pipe2(2)`. Both descriptors are installed before either is
/// reported, and the first is taken back if the second cannot be: a caller that
/// sees -1 must not be left owning half a pipe it cannot name and close.
pub fn sys_pipe(arg: *const anyopaque) !i32 {
    const context: *const c.pipe_context = @ptrCast(@alignCast(arg));
    const out = try uaccess_slice_i32(context.fds);
    const process = process_manager.instance.get_current_process();

    const nonblocking = (context.flags & c.O_NONBLOCK) != 0;
    // Its 4 KB ring does not need SRAM.
    var ends = try kernel.fs.create_pipe(kernel.memory.heap.slow.allocator_or(kernel_allocator), nonblocking);

    // `attach_file` takes the node over, so each end is this handler's to
    // release only until the descriptor for it exists -- after that the
    // descriptor owns it and releasing both would be a double free.
    var read_end_owned = true;
    var write_end_owned = true;
    errdefer {
        if (read_end_owned) ends.read.delete();
        if (write_end_owned) ends.write.delete();
    }

    const read_fd = try process.attach_file("pipe:[read]", ends.read);
    read_end_owned = false;
    errdefer _ = close_fd(read_fd);

    const write_fd = try process.attach_file("pipe:[write]", ends.write);
    write_end_owned = false;

    if ((context.flags & c.O_CLOEXEC) != 0) {
        process.get_file_handle(read_fd).?.cloexec = true;
        process.get_file_handle(write_fd).?.cloexec = true;
    }
    out[0] = read_fd;
    out[1] = write_fd;
    return 0;
}

/// The two-int array `pipe()` reports its descriptors through.
fn uaccess_slice_i32(ptr: [*c]c_int) ![]c_int {
    if (ptr == null) return ErrnoSet.InvalidArgument;
    if (untrusted_caller()) {
        try uaccess.check(@intFromPtr(ptr), 2 * @sizeOf(c_int), .write);
    }
    return @as([*]c_int, @ptrCast(ptr))[0..2];
}

pub fn sys_nanosleep(arg: *const anyopaque) !i32 {
    const context: *const c.nanosleep_context = @ptrCast(@alignCast(arg));
    if (context.req) |req| {
        const in = try user_in(c.struct_timespec, req);
        const seconds = in.tv_sec;
        const nanoseconds = in.tv_nsec;
        // `> 0`, not `!= 0`: a negative field is out of spec, and the casts
        // below are to unsigned.
        // Interruptible: a signal for this process ends the sleep (EINTR).
        const process = process_manager.instance.get_current_process();
        if (seconds > 0 and !process.sleep_for_us_interruptible(@as(u64, @intCast(seconds)) * 1_000_000)) {
            return ErrnoSet.InterruptedSystemCall;
        }
        if (nanoseconds > 0) {
            // Rounded up. Truncating made every request under a microsecond a
            // no-op, the same way `us / 1000` in `sleep_for_us` did for every
            // request under a millisecond.
            if (!process.sleep_for_us_interruptible(@intCast(@divFloor(nanoseconds + 999, 1000))))
                return ErrnoSet.InterruptedSystemCall;
        }
    }
    return 0;
}
// Preemptible: the page pool is behind `pagepool_lock`, and the heap/loader
// accounting tag that used to require serialisation is an argument now
// rather than a one-shot flag on the pool (`allocate_pages_from`).
pub fn sys_mmap(arg: *const anyopaque) !i32 {
    const context: *const c.mmap_context = @ptrCast(@alignCast(arg));
    const process = process_manager.instance.get_current_process();
    const result_out = try user_out(?*anyopaque, context.result);
    result_out.* = process.mmap(context.addr, context.length, context.prot, context.flags, context.fd, context.offset) catch {
        result_out.* = c.MAP_FAILED;
        return -1;
    };
    return 0;
}

// Preemptible: the page pool is behind `pagepool_lock`, and the heap/loader
// accounting tag that used to require serialisation is an argument now
// rather than a one-shot flag on the pool (`allocate_pages_from`).
pub fn sys_munmap(arg: *const anyopaque) !i32 {
    const context: *const c.munmap_context = @ptrCast(@alignCast(arg));
    const process = process_manager.instance.get_current_process();
    process.munmap(context.addr, context.length);
    return 0;
}

// Preemptible: the page pool is behind `pagepool_lock`, and the heap/loader
// accounting tag that used to require serialisation is an argument now
// rather than a one-shot flag on the pool (`allocate_pages_from`).
pub fn sys_mremap(arg: *const anyopaque) !i32 {
    const context: *const c.mremap_context = @ptrCast(@alignCast(arg));
    const process = process_manager.instance.get_current_process();
    const result_out = try user_out(?*anyopaque, context.result);
    result_out.* = process.mremap(context.addr.?, context.old_length, context.new_length, context.flags) catch {
        result_out.* = c.MAP_FAILED;
        return -1;
    };
    return 0;
}

// Preemptible: see `sys_open`.
pub fn sys_getcwd(arg: *const anyopaque) !i32 {
    const context: *const c.getcwd_context = @ptrCast(@alignCast(arg));
    if (context.size == 0) return ErrnoSet.InvalidArgument;
    const buffer = try user_out_slice(@ptrCast(context.buf), context.size);
    const result_out = try user_out([*c]u8, context.result);

    const current_process = process_manager.instance.get_current_process();
    const cwd = current_process.get_current_directory();
    // Leave room for the terminator: `cwd_len` was previously allowed to reach
    // `size`, and the NUL then went to buf[size] -- one past the end of the
    // caller's buffer.
    const cwd_len = @min(cwd.len, context.size - 1);
    std.mem.copyForwards(u8, buffer[0..cwd_len], cwd[0..cwd_len]);
    buffer[cwd_len] = 0;
    result_out.* = context.buf;
    return 0;
}

// Preemptible: see `sys_open`.
pub fn sys_chdir(arg: *const anyopaque) !i32 {
    const context: *const c.chdir_context = @ptrCast(@alignCast(arg));
    const process = process_manager.instance.get_current_process();
    var slice_allocated = false;
    var path_slice: []const u8 = std.mem.span(@as([*:0]const u8, @ptrCast(context.path.?)));
    if (path_slice[0] != '/') {
        if (process.cold.cwd[process.cold.cwd.len - 1] == '/') {
            path_slice = try vfmt.allocPrint(kernel_allocator, "{s}{s}", .{ process.cold.cwd, path_slice });
            slice_allocated = true;
        }
    }
    defer if (slice_allocated) kernel_allocator.free(path_slice);

    const resolved_path = try std.fs.path.resolve(kernel_allocator, &.{ process.cold.cwd, path_slice });
    defer kernel_allocator.free(resolved_path);

    if (resolved_path.len == 0) {
        return kernel.errno.ErrnoSet.InvalidArgument;
    }

    var node = try fs.get_ivfs().interface.get(resolved_path);
    defer node.delete();
    if (node.is_directory()) {
        try process.change_directory(resolved_path);
        return 0;
    }
    return kernel.errno.ErrnoSet.NotADirectory;
}

/// fchdir(2): make the directory `fd` is open on the working directory. A
/// descriptor remembers the absolute path it was opened by, so this is a chdir
/// to that path. toybox `find -exec`/`-execdir` returns to its start directory
/// this way.
pub fn sys_fchdir(arg: *const anyopaque) !i32 {
    const context: *const c.fchdir_context = @ptrCast(@alignCast(arg));
    if (context.fd < 0) {
        return kernel.errno.ErrnoSet.BadFileDescriptor;
    }
    const process = process_manager.instance.get_current_process();
    const handle = process.get_file_handle(context.fd) orelse return kernel.errno.ErrnoSet.BadFileDescriptor;
    if (!handle.node.is_directory()) {
        return kernel.errno.ErrnoSet.NotADirectory;
    }
    const resolved_path = try std.fs.path.resolve(kernel_allocator, &.{handle.path});
    defer kernel_allocator.free(resolved_path);
    try process.change_directory(resolved_path);
    return 0;
}

/// mount(2). `data` is the fstab option string ("nofail,spill=/var/tmp"); the
/// flags that have a meaning here (MS_RDONLY, MS_BIND) are folded into it, so
/// the backend sees one description of the request whichever way it came.
pub fn sys_mount(arg: *const anyopaque) !i32 {
    const context: *const c.mount_context = @ptrCast(@alignCast(arg));
    // On the heap: a mount needs all the stack the caller has.
    const Storage = struct {
        source: [max_user_path]u8,
        fstype: [32]u8,
        options: [max_user_path]u8,
        combined: [max_user_path + 4]u8,
    };
    const slow_allocator = kernel.memory.heap.slow.allocator_or(kernel_allocator);
    const storage = try slow_allocator.create(Storage);
    defer slow_allocator.destroy(storage);

    const target = try determine_path_for_file(kernel_allocator, context.target, -1);
    defer kernel_allocator.free(target);

    const flags: u32 = @truncate(context.mountflags);
    const is_bind = (flags & c.MS_BIND) != 0;
    var fstype: []const u8 = if (is_bind) "bind" else "";
    if (!is_bind) {
        if (context.filesystemtype == null) return ErrnoSet.InvalidArgument;
        fstype = try user_string(&storage.fstype, context.filesystemtype);
    }

    var source: []const u8 = "none";
    var resolved_source: ?[]const u8 = null;
    defer if (resolved_source) |resolved| kernel_allocator.free(resolved);
    if (context.source != null) {
        source = try user_string(&storage.source, context.source);
        // A bind source is a directory, and may be given relative to the
        // working directory like any other path.
        if (std.mem.eql(u8, fstype, "bind") and source.len > 0 and source[0] != '/') {
            resolved_source = try determine_path_for_file(kernel_allocator, context.source, -1);
            source = resolved_source.?;
        }
    }

    var options: []const u8 = "";
    if (context.data != null) {
        options = try user_string(&storage.options, @ptrCast(context.data));
    }
    if ((flags & c.MS_RDONLY) != 0 and !kernel.fs.fstab.has_option_in(options, "ro")) {
        options = std.fmt.bufPrint(&storage.combined, "{s}{s}ro", .{ options, if (options.len == 0) "" else "," }) catch return ErrnoSet.NameTooLong;
    }
    try kernel.fs.mount_api.mount(.{ .source = source, .target = target, .fstype = fstype, .flags = flags, .options = options });
    return 0;
}

/// umount2(2). MNT_FORCE and MNT_DETACH are accepted and ignored: nothing here
/// can be detached lazily, so a busy mount stays busy.
pub fn sys_umount(arg: *const anyopaque) !i32 {
    const context: *const c.umount_context = @ptrCast(@alignCast(arg));
    const target = try determine_path_for_file(kernel_allocator, context.target, -1);
    defer kernel_allocator.free(target);
    try kernel.fs.mount_api.umount(target);
    return 0;
}

/// sync(2). The kernel log's ring first, so its file is among what gets
/// written. Errors are logged by the walk; sync(2) has no way to report them.
pub fn sys_sync(arg: *const anyopaque) !i32 {
    _ = arg;
    kernel.file_log.drain();
    _ = fs.get_ivfs().interface.sync();
    return 0;
}

/// reboot(2), with Linux's command values (`sys/reboot.h`). Every command that
/// stops the machine syncs first: a caller that forgot to cannot lose what the
/// filesystems hold back, and a second sync costs nothing.
///
/// What it does not do is stop the other processes first -- there is no init
/// to ask them -- so a file a process still has open can lose what it has not
/// yet written, as at a power cut. The mounts stay mounted: unmounting ext4
/// under a process on the other core would leave its next call reading a
/// superblock that is gone, and a reset needs nothing more than the sync.
pub fn sys_reboot(arg: *const anyopaque) !i32 {
    const context: *const c.reboot_context = @ptrCast(@alignCast(arg));
    // No EPERM yet: every process is uid 0 (`sys_getuid`). `is_privileged` is
    // the CPU's privilege, which only the kernel's own processes run with, so
    // it would refuse every command typed at the shell.
    const Command = enum { reset, halt, power_off };
    const command: Command = switch (@as(u32, @bitCast(context.cmd))) {
        c.RB_AUTOBOOT => .reset,
        c.RB_HALT_SYSTEM => .halt,
        c.RB_POWER_OFF => .power_off,
        c.RB_ENABLE_CAD, c.RB_DISABLE_CAD => return 0,
        else => return ErrnoSet.InvalidArgument,
    };
    kernel.log.info("{s}: syncing filesystems", .{@tagName(command)});
    // Released rather than only drained: the log file is closed, so nothing
    // logged from here on starts a new write to a card about to lose power.
    kernel.file_log.release() catch {};
    _ = fs.get_ivfs().interface.sync();
    // Through the console driver, not the log: info lines are kept off the
    // serial console, and this is the line a person at it is waiting for.
    kernel.stdout.write_bytes(switch (command) {
        .reset => "\r\nRebooting.\r\n",
        .halt => "\r\nSystem halted.\r\n",
        .power_off => "\r\nPower down.\r\n",
    });
    _ = arch.sync.save_and_disable_interrupts();
    switch (command) {
        .reset => hal.cpu.reset(),
        .halt => hal.cpu.halt(),
        .power_off => hal.cpu.power_off(),
    }
}

/// statvfs(2) / fstatvfs(2): `path`, or the file `fd` is open on when `path`
/// is null.
pub fn sys_statvfs(arg: *const anyopaque) !i32 {
    const context: *const c.statvfs_context = @ptrCast(@alignCast(arg));
    const out = try user_out(c.struct_statvfs, context.buf);
    const path = try determine_path_for_file(kernel_allocator, context.path, context.fd);
    defer kernel_allocator.free(path);
    // Existence first: statvfs of a missing path is ENOENT, not the figures of
    // whatever filesystem would have held it.
    var probe: c.struct_stat = undefined;
    try fs.get_ivfs().interface.stat(path, &probe, true);
    const stats = try fs.get_vfs().statvfs_path(path);
    const clamp = struct {
        fn f(value: u64) c_ulong {
            return @intCast(@min(value, std.math.maxInt(c_ulong)));
        }
    }.f;
    out.* = std.mem.zeroes(c.struct_statvfs);
    out.f_bsize = stats.block_size;
    out.f_frsize = stats.block_size;
    out.f_blocks = clamp(stats.total_blocks);
    out.f_bfree = clamp(stats.free_blocks);
    out.f_bavail = clamp(stats.free_blocks);
    out.f_files = clamp(stats.total_files);
    out.f_ffree = clamp(stats.free_files);
    out.f_favail = clamp(stats.free_files);
    out.f_namemax = stats.name_max;
    if (stats.read_only) out.f_flag |= c.ST_RDONLY;
    return 0;
}

pub fn sys_time(arg: *const anyopaque) !i32 {
    const context: *const c.time_context = @ptrCast(@alignCast(arg));
    const now_seconds: c.time_t = @intCast(time.realtime_seconds());
    if (context.timep) |timep| {
        (try user_out(c.time_t, timep)).* = now_seconds;
    }
    (try user_out(c.time_t, context.result)).* = now_seconds;
    return 0;
}
// Preemptible: see `sys_open`.
pub fn sys_fcntl(arg: *const anyopaque) !i32 {
    const context: *const c.fcntl_context = @ptrCast(@alignCast(arg));
    // Descriptor flags belong to the descriptor table, not the open file.
    if (context.op == c.F_GETFD or context.op == c.F_SETFD) {
        if (context.fd < 0) return ErrnoSet.BadFileDescriptor;
        const process = process_manager.instance.get_current_process();
        const handle = process.get_file_handle(context.fd) orelse return ErrnoSet.BadFileDescriptor;
        if (context.op == c.F_GETFD) return if (handle.cloexec) c.FD_CLOEXEC else 0;
        handle.cloexec = (context.arg & c.FD_CLOEXEC) != 0;
        return 0;
    }
    var file = try get_file_from_process(context.fd);
    // See sys_ioctl: arg is a signed ssize_t that may hold a high user pointer.
    return file.interface.fcntl(context.op, @ptrFromInt(@as(usize, @bitCast(context.arg))));
}
pub fn sys_remove(arg: *const anyopaque) !i32 {
    _ = arg;
    return -1;
}
pub fn sys_realpath(arg: *const anyopaque) !i32 {
    _ = arg;
    return -1;
}
pub fn sys_mprotect(arg: *const anyopaque) !i32 {
    _ = arg;
    return -1;
}

/// dlopen. Errors are the cause (ENOENT, EISDIR, ENOEXEC, ENOMEM, EINVAL
/// for the mode...): libc turns them into dlerror()'s message.
pub fn sys_dlopen(arg: *const anyopaque) !i32 {
    const context: *const c.dlopen_context = @ptrCast(@alignCast(arg));
    const process = process_manager.instance.get_current_process();
    // POSIX: exactly one of RTLD_LAZY and RTLD_NOW (both bind at load here),
    // RTLD_GLOBAL or not; this system defines no other bit.
    const mode = context.flags;
    const binding = mode & (c.RTLD_LAZY | c.RTLD_NOW);
    if (binding != c.RTLD_LAZY and binding != c.RTLD_NOW) return ErrnoSet.InvalidArgument;
    if (mode & ~@as(c_int, c.RTLD_LAZY | c.RTLD_NOW | c.RTLD_GLOBAL) != 0) return ErrnoSet.InvalidArgument;
    const result_out = try user_out(?*anyopaque, context.result);
    if (context.path == null) {
        result_out.* = try dynamic_loader.global_handle(process.pid);
        return 0;
    }
    var path_storage: [max_user_path]u8 = undefined;
    const path = try user_string(&path_storage, context.path);
    const library = try dynamic_loader.open_dl_library(path, process.get_process_memory_allocator(), process.pid, mode & c.RTLD_GLOBAL != 0);
    result_out.* = library;
    return 0;
}

/// dlclose. EINVAL for a handle this process does not have open: it comes
/// straight from userspace, and releasing an unowned one would unlink a list
/// node at an address the caller chose.
pub fn sys_dlclose(arg: *const anyopaque) !i32 {
    const context: *const c.dlclose_context = @ptrCast(@alignCast(arg));
    const process = process_manager.instance.get_current_process();
    try dynamic_loader.close_dl_handle(process.pid, context.handle);
    return 0;
}

/// dlsym. ENOENT when the symbol is not there, EINVAL for a handle that is
/// not open; a null handle is RTLD_DEFAULT.
pub fn sys_dlsym(arg: *const anyopaque) !i32 {
    const context: *const c.dlsym_context = @ptrCast(@alignCast(arg));
    const process = process_manager.instance.get_current_process();
    var symbol_storage: [max_user_path]u8 = undefined;
    const symbol_name = try user_string(&symbol_storage, context.symbol);
    const result_out = try user_out(?*anyopaque, context.result);
    const address = try dynamic_loader.find_dl_symbol(process.pid, context.handle, symbol_name);
    result_out.* = @ptrFromInt(address);
    return 0;
}

pub fn sys_getuid(arg: *const anyopaque) !i32 {
    _ = arg;
    // we are always root until we implement user management
    return 0;
}

pub fn sys_geteuid(arg: *const anyopaque) !i32 {
    _ = arg;
    // we are always root until we implement user management
    return 0;
}

// User and group ids are not kept yet: ENOSYS (libc covers getgid & co).
pub fn sys_getgid(arg: *const anyopaque) !i32 {
    _ = arg;
    return ErrnoSet.NotImplemented;
}

pub fn sys_getegid(arg: *const anyopaque) !i32 {
    _ = arg;
    return ErrnoSet.NotImplemented;
}

pub fn sys_setgid(arg: *const anyopaque) !i32 {
    _ = arg;
    return ErrnoSet.NotImplemented;
}

pub fn sys_setegid(arg: *const anyopaque) !i32 {
    _ = arg;
    return ErrnoSet.NotImplemented;
}

pub fn sys_getgroups(arg: *const anyopaque) !i32 {
    _ = arg;
    return ErrnoSet.NotImplemented;
}

pub fn sys_setgroups(arg: *const anyopaque) !i32 {
    _ = arg;
    return ErrnoSet.NotImplemented;
}

pub fn sys_setuid(arg: *const anyopaque) !i32 {
    _ = arg;
    return ErrnoSet.NotImplemented;
}

pub fn sys_seteuid(arg: *const anyopaque) !i32 {
    _ = arg;
    return ErrnoSet.NotImplemented;
}

// Preemptible: the heap guards itself now -- `__malloc_lock` is a ranked
// recursive spinlock and the allocator wrapper's accounting is under it too --
// and the fd table this walks is per-process.
pub fn sys_dup(arg: *const anyopaque) !i32 {
    const context: *const c.dup_context = @ptrCast(@alignCast(arg));
    const process = process_manager.instance.get_current_process();
    const maybe_handle = process.get_file_handle(context.fd);
    if (maybe_handle) |handle| {
        // dup2(fd, fd) on an open fd is a no-op that returns fd (POSIX).
        // Falling through instead closed newfd first, which here IS the handle
        // we are about to copy from: release_file frees its path and drops the
        // node's last reference, so the share() below incremented an already
        // freed refcount cell. That cell is by then a chunk on malloc's free
        // list, and the increment lands on its `next` pointer -- the kernel
        // free list ends up with a next of <chunk>+1 and the next unrelated
        // free() faults walking it. toybox does exactly this dup2(0, 0) on
        // every shell redirection, so `echo x > file` corrupted the kernel heap
        // every single time.
        if (context.newfd == context.fd) {
            return context.fd;
        }
        // Take our own reference before releasing anything, so the acquire can
        // never be ordered after a release of the same object.
        var shared = handle.node.share();
        errdefer shared.delete();
        var fd: i32 = 0;
        if (context.newfd >= 0) {
            if (context.newfd > std.math.maxInt(i16)) return ErrnoSet.BadFileDescriptor;
            fd = context.newfd;
            _ = close_fd(fd);
        } else {
            fd = process.get_free_fd() orelse return kernel.errno.ErrnoSet.TooManyOpenFiles;
        }
        return try process.attach_file_with_fd(@intCast(fd), handle.path, shared);
    }
    return -1;
}

pub fn sys_sysinfo(arg: *const anyopaque) !i32 {
    const context: *const c.sysinfo_context = @ptrCast(@alignCast(arg));
    const info = try user_out(c.struct_sysinfo, context.info);
    info.uptime = @intCast(systick.get_system_ticks());
    info.totalram = 1;
    info.freeram = 0;
    info.procs = @intCast(process_manager.instance.processes.len());
    return 0;
}

/// What uname(2) reports. None of it changes while the kernel runs, so it is
/// settled at build time rather than assembled on every call.
const utsname = struct {
    const sysname = "YasOS";
    /// There is no network for this machine to have a name on, so it is called
    /// what it is: the board the kernel was configured for.
    const nodename = config.board.board;
    const machine = config.cpu.arch;
};

/// `git describe` of the checkout the kernel was built from (0.9.0,
/// 0.9.0-2-g293b22dc51, ...-dirty), NUL-terminated. Data in the generated
/// release.S (build.zig), so a new commit does not change the kernel's C.
extern const __yasos_release: u8;

/// The release uname(2) reports; "unknown" in host unit tests, which link no
/// release.S.
fn release() []const u8 {
    if (@import("builtin").is_test) return "unknown";
    return std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&__yasos_release)), 0);
}

/// "YYYY-MM-DD" for `seconds` since the Unix epoch, "unknown" when it is not
/// positive. `buf` holds the result; the image's build time is read at run
/// time (see `time.build_epoch_seconds`), so the kernel's own code does not
/// change with the image.
fn build_date(seconds: i64, buf: *[10]u8) []const u8 {
    if (seconds <= 0) return "unknown";
    const epoch = std.time.epoch.EpochSeconds{ .secs = @intCast(seconds) };
    const year_day = epoch.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}", .{
        year_day.year,
        month_day.month.numeric(),
        @as(u8, month_day.day_index) + 1,
    }) catch "unknown";
}

/// Copy `value` into a fixed utsname field, truncated to leave room for the
/// terminator, and clear the rest so nothing the caller left there shows through.
fn fill_utsname_field(field: []u8, value: []const u8) void {
    const n = @min(value.len, field.len - 1);
    @memcpy(field[0..n], value[0..n]);
    @memset(field[n..], 0);
}

pub fn sys_uname(arg: *const anyopaque) !i32 {
    const context: *const c.uname_context = @ptrCast(@alignCast(arg));
    const buf = try user_out(c.struct_utsname, context.buf);
    fill_utsname_field(&buf.sysname, utsname.sysname);
    fill_utsname_field(&buf.nodename, utsname.nodename);
    fill_utsname_field(&buf.release, release());
    var date: [10]u8 = undefined;
    fill_utsname_field(&buf.version, build_date(kernel.time.build_epoch_seconds(), &date));
    fill_utsname_field(&buf.machine, utsname.machine);
    return 0;
}

pub fn sys_sysconf(arg: *const anyopaque) !i32 {
    const context: *const c.sysconf_context = @ptrCast(@alignCast(arg));
    switch (context.name) {
        c._SC_CLK_TCK => {
            (try user_out(c_long, context.result)).* = 1000;
            return 0;
        },
        else => {
            return kernel.errno.ErrnoSet.InvalidArgument;
        },
    }
}

// Preemptible: see `sys_open`.
pub fn sys_prlimit(arg: *const anyopaque) !i32 {
    const context: *const c.prlimit_context = @ptrCast(@alignCast(arg));
    if (context.pid < 0) {
        return kernel.errno.ErrnoSet.InvalidArgument;
    }

    const process = if (context.pid == 0)
        process_manager.instance.get_current_process()
    else
        process_manager.instance.get_process_for_pid(context.pid) orelse return kernel.errno.ErrnoSet.NoSuchProcess;

    if (context.old_limit) |old_limit| {
        (try user_out(c.struct_rlimit, old_limit)).* = try process.get_resource_limit(context.resource);
    }

    if (context.new_limit) |new_limit| {
        const limit = try user_in(c.struct_rlimit, new_limit);
        try process.set_resource_limit(context.resource, limit.*);
        if (context.resource == c.RLIMIT_STACK) process.stack_limit_from_image = false;
    }

    return 0;
}

// Preemptible: see `sys_open`.
pub fn sys_access(arg: *const anyopaque) !i32 {
    const context: *const c.access_context = @ptrCast(@alignCast(arg));
    const path = try determine_path_for_file(kernel_allocator, context.pathname, context.dirfd);
    defer kernel_allocator.free(path);
    try fs.get_ivfs().interface.access(path, context.mode, context.flags);
    return 0;
}

pub fn sys_klog_ctl(arg: *const anyopaque) !i32 {
    const context: *const c.klog_ctl_context = @ptrCast(@alignCast(arg));
    kernel.stdout.suppress(context.enable == 0);
    return 0;
}

// Preemptible: see `sys_open`.
pub fn sys_ftruncate(arg: *const anyopaque) !i32 {
    const context: *const c.ftruncate_context = @ptrCast(@alignCast(arg));
    var file = try get_file_from_process(context.fd);
    try file.interface.truncate(@intCast(context.length));
    return 0;
}

const perf = @import("perf_profile.zig");
const preempt = @import("../sync/preempt.zig");
const system_stubs = @import("system_stubs.zig");

pub fn sys_perf_dump(arg: *const anyopaque) !i32 {
    // The caller owns the struct and expects the summary fields written back
    // into it, so the const on `arg` (shared by every syscall handler) is not
    // the contract here.
    const context: *volatile c.perf_dump_context = @ptrCast(@alignCast(@constCast(arg)));
    // Deliberately excluded from the copy-in table in system_call.zig (the
    // caller expects the summary fields written back into its own struct), so
    // this handler is the one that has to validate its own arguments.
    if (untrusted_caller()) {
        try uaccess.check(@intFromPtr(context), @sizeOf(c.perf_dump_context), .write);
        if (context.max_entries < 0) return ErrnoSet.InvalidArgument;
        _ = try user_out(c_int, context.num_entries);
        _ = try user_out_slice(
            @ptrCast(context.entries),
            @as(usize, @intCast(context.max_entries)) * @sizeOf(c.perf_syscall_entry),
        );
    }
    if (!perf.enabled) {
        context.num_entries.* = 0;
        return 0;
    }
    // A process cannot time its own dynamic load -- it does not run until the
    // load is over -- so the kernel hands it back here, which is what lets the
    // smoke harness separate loader time from compile time without an extra
    // serial round trip.
    const process = process_manager.instance.get_current_process();
    perf.dump(context, process.cold._load_us);
    if (context.reset != 0) {
        // yasc -bench resets before exit. Preserve this window's cache traffic
        // in the transcript before the ordinary exit report covers the tail.
        perf.dump_cache(process.pid);
        perf.reset();
    }
    return 0;
}

fn test_process_entry() void {}

test "DeterminePathForFile.ShouldResolveRelativePathAgainstCurrentWorkingDirectory" {
    process_manager.initialize_process_manager(std.testing.allocator);
    defer process_manager.deinitialize_process_manager();

    init(std.testing.allocator);
    try process_manager.instance.create_root_process(4096, &test_process_entry, null, "/mnt/bin");

    const path = try std.testing.allocator.dupeSentinel(u8, "./a.out", 0);
    defer std.testing.allocator.free(path);

    const resolved_path = try determine_path_for_file(std.testing.allocator, path.ptr, -1);
    defer std.testing.allocator.free(resolved_path);

    try std.testing.expectEqualStrings("/mnt/bin/a.out", resolved_path);
}

test "DeterminePathForFile.ShouldKeepAbsolutePathUnchanged" {
    process_manager.initialize_process_manager(std.testing.allocator);
    defer process_manager.deinitialize_process_manager();

    init(std.testing.allocator);
    try process_manager.instance.create_root_process(4096, &test_process_entry, null, "/mnt/bin");

    const path = try std.testing.allocator.dupeSentinel(u8, "/usr/bin/a.out", 0);
    defer std.testing.allocator.free(path);

    const resolved_path = try determine_path_for_file(std.testing.allocator, path.ptr, -1);
    defer std.testing.allocator.free(resolved_path);

    try std.testing.expectEqualStrings("/usr/bin/a.out", resolved_path);
}

test "Fchdir.RejectsDescriptorsTheProcessDoesNotHave" {
    process_manager.initialize_process_manager(std.testing.allocator);
    defer process_manager.deinitialize_process_manager();

    init(std.testing.allocator);
    try process_manager.instance.create_root_process(4096, &test_process_entry, null, "/mnt/bin");

    const negative = c.fchdir_context{ .fd = -1 };
    try std.testing.expectError(ErrnoSet.BadFileDescriptor, sys_fchdir(&negative));
    const unopened = c.fchdir_context{ .fd = 42 };
    try std.testing.expectError(ErrnoSet.BadFileDescriptor, sys_fchdir(&unopened));
    try std.testing.expectEqualStrings("/mnt/bin", process_manager.instance.get_current_process().get_current_directory());
}

test "Uname.FillsEveryFieldTerminated" {
    var buf: c.struct_utsname = undefined;
    @memset(std.mem.asBytes(&buf), 0xaa);
    const context = c.uname_context{ .buf = &buf };
    try std.testing.expectEqual(@as(i32, 0), try sys_uname(&context));
    try std.testing.expectEqualStrings("YasOS", std.mem.sliceTo(&buf.sysname, 0));
    try std.testing.expectEqualStrings(config.board.board, std.mem.sliceTo(&buf.nodename, 0));
    try std.testing.expectEqualStrings("unknown", std.mem.sliceTo(&buf.release, 0));
    try std.testing.expectEqualStrings("unknown", std.mem.sliceTo(&buf.version, 0));
    try std.testing.expectEqualStrings(config.cpu.arch, std.mem.sliceTo(&buf.machine, 0));
    // Nothing of what the caller left in the buffer survives past a terminator.
    for (std.mem.asBytes(&buf)) |byte| try std.testing.expect(byte != 0xaa);
}

test "Uname.RefusesANullBuffer" {
    const context = c.uname_context{ .buf = null };
    try std.testing.expectError(ErrnoSet.InvalidArgument, sys_uname(&context));
}

test "Uname.FieldsAreEqualWidth" {
    // toybox's uname (and plenty of other portable code) walks the struct in
    // steps of sizeof(sysname); fields of different widths print the wrong bytes.
    const width = @sizeOf(@FieldType(c.struct_utsname, "sysname"));
    try std.testing.expectEqual(@as(usize, 1 * width), @offsetOf(c.struct_utsname, "nodename"));
    try std.testing.expectEqual(@as(usize, 2 * width), @offsetOf(c.struct_utsname, "release"));
    try std.testing.expectEqual(@as(usize, 3 * width), @offsetOf(c.struct_utsname, "version"));
    try std.testing.expectEqual(@as(usize, 4 * width), @offsetOf(c.struct_utsname, "machine"));
}

test "Uname.TruncatesALongValue" {
    var field: [4]u8 = .{ 1, 1, 1, 1 };
    fill_utsname_field(&field, "YasOS");
    try std.testing.expectEqualSlices(u8, "Yas\x00", &field);
}

test "Uname.BuildDateIsCalendarDate" {
    var buf: [10]u8 = undefined;
    try std.testing.expectEqualStrings("2026-09-21", build_date(1790000000, &buf));
    try std.testing.expectEqualStrings("unknown", build_date(0, &buf));
}

test "Exec.SniffCompletesPartialShebangAndPreservesOneOptionalArgument" {
    init(std.testing.allocator);
    const FileMock = @import("../fs/tests/file_mock.zig").FileMock;
    const mock_api = @import("interface");
    var mock = try FileMock.create(std.testing.allocator);
    var node = kernel.fs.Node.create_file(mock.get_interface());
    defer node.delete();
    _ = mock.expectCall("ioctl").willReturn(0);
    const Reader = struct {
        pos: usize = 0,
        const text = "#!/bin/sh --arg one\nbody";
        pub fn call(ctx: ?*const anyopaque, args: @Tuple(&.{[]u8})) anyerror!isize {
            const self: *@This() = @ptrCast(@alignCast(@constCast(ctx.?)));
            const n = @min(@min(args[0].len, 2), text.len - self.pos);
            @memcpy(args[0][0..n], text[self.pos..][0..n]);
            self.pos += n;
            return @intCast(n);
        }
    };
    var reader: Reader = .{};
    _ = mock.expectCall("read").times(mock_api.mock.any{}).invoke(&Reader.call, &reader);
    var args = [_]?[*:0]const u8{ "ignored-argv0", "kept", null };
    const script = (try shebang_exec(&node, "/tmp/script", @ptrCast(@constCast(&args)))).?;
    defer std.testing.allocator.free(script.interpreter);
    defer std.testing.allocator.free(script.block);
    try std.testing.expectEqualStrings("/bin/sh", script.interpreter);
    for ([_][]const u8{ "/bin/sh", "--arg one", "/tmp/script", "kept" }, 0..) |expected, i| {
        try std.testing.expectEqualStrings(expected, std.mem.span(script.argv[i]));
    }
    try std.testing.expect(script.argv[4] == null);
}

test "Exec.MappedSniffBoundsShortFilesAndDoesNotRead" {
    init(std.testing.allocator);
    const FileMock = @import("../fs/tests/file_mock.zig").FileMock;
    var mock = try FileMock.create(std.testing.allocator);
    var node = kernel.fs.Node.create_file(mock.get_interface());
    defer node.delete();
    const mapped = [_]u8{'#'};
    const Map = struct {
        pub fn call(ctx: ?*const anyopaque, args: @Tuple(&.{ i32, ?*anyopaque })) anyerror!i32 {
            const attr: *kernel.fs.FileMemoryMapAttributes = @ptrCast(@alignCast(args[1].?));
            attr.is_memory_mapped = true;
            attr.mapped_address_r = ctx;
            return 0;
        }
    };
    _ = mock.expectCall("ioctl").invoke(&Map.call, &mapped);
    _ = mock.expectCall("size").willReturn(@as(u64, 1));
    var args = [_]?[*:0]const u8{ "short", null };
    try std.testing.expect(try shebang_exec(&node, "/short", @ptrCast(@constCast(&args))) == null);
}
