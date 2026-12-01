//
// process_manager.zig
//
// Copyright (C) 2025 Mateusz Stadnik <matgla@live.com>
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
const stackuse_file = @import("process/stackuse_file.zig");
const std = @import("std");
const builtin = @import("builtin");

const hal = @import("hal");

const config = @import("config");
const kernel = @import("kernel.zig");
const process = kernel.process;
const VForkContext = process.VForkContext;
const Process = process.Process;
const log = std.log.scoped(.process_manager);
const dynamic_loader = @import("modules.zig");
const SymbolEntry = @import("yasld").SymbolEntry;
const system_call = @import("interrupts/system_call.zig");
const c = @import("libc_imports").c;
const handlers = @import("interrupts/syscall_handlers.zig");
const perf = @import("interrupts/perf_profile.zig");
const preempt = @import("sync/preempt.zig");
const sync_locks = @import("sync/locks.zig");
const sync_mutex = @import("sync/mutex.zig");
const stdout = @import("stdout.zig");
const smp = @import("smp.zig");

/// Rank 70, a leaf. `spin_irq` rather than a sleeping mutex because
/// `release_pid` is called from `schedule_next`, which runs in PendSV.
var pidmap_lock: kernel.sync.Ranked(.pidmap) = .{};

/// Rank 50: the process table itself -- `processes`, `terminate_list`, and the
/// scheduler's cursor into them. `spin_irq`, since PendSV walks the list on
/// every context switch. Outside `pidmap`, `pagepool` and `kheap`, so a reap can
/// hold the table; inside `fs` and `dev`, which keeps filesystem work off it.
var proctable_lock: kernel.sync.Ranked(.proctable) = .{};

const arch = @import("arch");

const Scheduler = if (config.scheduler.round_robin)
    @import("scheduler/round_robin.zig").RoundRobin
else if (config.scheduler.osthread)
    @import("scheduler/osthread.zig").OSThread
else if (config.scheduler.stub)
    @import("scheduler/stub.zig").StubScheduler
else
    @compileError("Unsupported scheduler type");

extern fn switch_to_next_task() void;
extern fn switch_to_the_first_task(with_fpu: usize) void;
extern fn call_main(argc: i32, argv: [*c][*c]u8, address: usize, got: usize) i32;
extern fn arch_push_hardware_registers_on_stack(lr: usize, pc: usize) void;

extern fn process_vfork_child(sp: usize, got: usize, lr: usize, is_fpu_used: usize) i32;
extern fn process_get_back_to_parent_vfork(pid: i32, sp: usize, lr: usize, stack_bottom: usize) i32;

/// Size of the register frame `libs/libc/arm/vfork.yc` leaves for the kernel:
/// `push {r4-r11, lr}`, plus `vpush {s0-s31}` when `is_fpu_used`. `context.sp`
/// points at its base, so the caller's own stack pointer is just past the top.
const vfork_frame_bytes: usize = 9 * @sizeOf(usize);
const vfork_fpu_frame_bytes: usize = 32 * @sizeOf(u32);

/// Headroom between this kernel frame and the point the child is released from
/// (`process_vfork_child`, one call deeper). The only guessed part of the
/// reservation; a ReleaseSafe build saves 848 B into the 1064 B reserved here,
/// and `save_vfork_stack` refuses rather than overrun if that is ever too tight.
const vfork_stack_slack: usize = 256;

/// `WNOHANG` from `libs/libc/include/sys/wait.h`. Spelled out because it is a macro
/// there, so it does not survive into the imported declarations.
const wnohang: i32 = 0x1;

/// Stack for a core's idle process. It holds exactly one context switch and
/// `reap_terminated`, which by then only frees: `delete_process` closed the files
/// on the exiting process's own stack, and a fault runs on MSP. 684 B measured
/// with rp2350_timing's watch= under a shell workload; idle is two of these out
/// of the process SRAM, and PSPLIM turns any mistake here into a clean fault.
/// The reap path's log lines format on this stack, so a logging kernel keeps 8 KB.
const idle_stack_size: u32 = if (builtin.mode == .debug or config.instrumentation.log_info or config.instrumentation.log_debug) 8 * 1024 else 2 * 1024;

/// A YAFF image's stack_size when it declares none: run with the OS default.
const no_stack_hint: u32 = 0xFFFFFFFF;

/// The RLIMIT_STACK an exec'd image starts with, or null to keep `cur`.
///
/// An explicit limit -- raised or lowered via setrlimit/ulimit -- is inherited
/// across exec and wins, so the tcc suite's deep-recursion tests still get
/// their raise. Anything else is replaced by the new image's hint, or by the
/// default when it has none. That includes a limit that is only the *previous*
/// image's hint: toybox runs in 16 KiB, and treating its hint as a user's limit
/// handed it to every program the shell started, so make got 16 KiB instead of
/// the default and overflowed in its 8 KiB-frame parser.
fn exec_stack_limit(cur: c.rlimit, from_image: bool, default_stack: u32, hint: u32) ?c.rlimit {
    if (cur.rlim_cur != default_stack and !from_image) return null;
    var limit = cur;
    limit.rlim_cur = if (hint != no_stack_hint) hint else default_stack;
    limit.rlim_max = @max(limit.rlim_max, limit.rlim_cur);
    return limit;
}

/// The body of every core's idle process. A process rather than a bare WFI loop
/// because `reap_terminated` must run in thread context -- it frees to the
/// kernel heap. WFI rather than a spin: under emulation a spinning idle core
/// burns a whole host CPU. Woken by SysTick, or by the other core's doorbell.
export fn idle_process_entry() void {
    // Close the window `enter_scheduler_on_secondary_core` opened: a raw-entry
    // frame is reached by `bx r0`, not an exception return, so nothing restores
    // PRIMASK for us. Harmless on a core that arrived with interrupts enabled.
    arch.enable_interrupts();

    while (true) {
        instance.reap_terminated();
        if (comptime @hasDecl(arch.sync, "wait_for_interrupt")) {
            arch.sync.wait_for_interrupt();
        } else {
            std.atomic.spinLoopHint();
        }
    }
}

fn current_stack_pointer() usize {
    if (comptime !builtin.cpu.arch.isThumb()) return 0;
    return asm volatile ("mov %[out], sp"
        : [out] "=r" (-> usize),
    );
}

fn vfork_caller_stack_pointer(context: *const volatile c.vfork_context) usize {
    const frame = @intFromPtr(context.sp.?);
    const fpu_bytes: usize = if (context.is_fpu_used == 1) vfork_fpu_frame_bytes else 0;
    return frame + vfork_frame_bytes + fpu_bytes;
}

/// What a new process must leave of the kernel heap. A process takes little of it, but
/// the heap running dry is a panic, and a shell or a compile is better told to try again.
const kernel_heap_floor_for_a_process = 2 * 1024;

fn kernel_heap_has_room_for_a_process() bool {
    if (comptime builtin.is_test) return true;
    return kernel.memory.heap.malloc.headroom() >= kernel_heap_floor_for_a_process;
}

fn reserve_vfork_stack_for(parent: *Process, context: *const volatile c.vfork_context) !void {
    if (comptime !builtin.cpu.arch.isThumb()) return;
    const top = vfork_caller_stack_pointer(context);
    const here = current_stack_pointer();
    // `context.sp` is userspace-supplied and bounds a copy out of the caller's
    // stack, so it has to be confined to that stack. `here` is this handler's
    // own stack pointer, inside it by construction, so it pins the lower end.
    if (top <= here) return error.InvalidVforkFrame;
    if (top > @intFromPtr(parent.get_stack_top())) return error.InvalidVforkFrame;
    if (here < @intFromPtr(parent.get_stack_bottom())) return error.InvalidVforkFrame;
    try parent.reserve_vfork_stack(top, top - here + vfork_stack_slack);
}

pub const RuntimeConfiguration = struct {
    default_stack_size: u32,
    default_resource_limits: [c.RLIM_NLIMITS]c.rlimit,

    pub fn init() RuntimeConfiguration {
        const default_stack_size = config.process.default_stack_size;
        return .{
            .default_stack_size = default_stack_size,
            .default_resource_limits = process.create_default_resource_limits(default_stack_size),
        };
    }

    pub fn resolve_stack_size(self: RuntimeConfiguration, requested_stack_size: u32) u32 {
        if (requested_stack_size == 0) {
            return self.default_stack_size;
        }
        return requested_stack_size;
    }

    pub fn create_process_limits(self: RuntimeConfiguration, stack_size: u32) [c.RLIM_NLIMITS]c.rlimit {
        var limits = self.default_resource_limits;
        limits[c.RLIMIT_STACK] = .{
            .rlim_cur = stack_size,
            .rlim_max = @max(stack_size, limits[c.RLIMIT_STACK].rlim_max),
        };
        return limits;
    }

    pub fn set_default_stack_size(self: *RuntimeConfiguration, stack_size: u32) void {
        self.default_stack_size = stack_size;
        self.default_resource_limits[c.RLIMIT_STACK] = .{
            .rlim_cur = stack_size,
            .rlim_max = @max(stack_size, self.default_resource_limits[c.RLIMIT_STACK].rlim_max),
        };
    }

    pub fn set_default_resource_limit(self: *RuntimeConfiguration, resource: i32, limit: c.rlimit) !void {
        if (resource < 0 or resource >= c.RLIM_NLIMITS) {
            return kernel.errno.ErrnoSet.InvalidArgument;
        }
        if (limit.rlim_cur > limit.rlim_max) {
            return kernel.errno.ErrnoSet.InvalidArgument;
        }

        self.default_resource_limits[@intCast(resource)] = limit;
        if (resource == c.RLIMIT_STACK) {
            self.default_stack_size = @intCast(limit.rlim_cur);
        }
    }

    pub fn get_default_resource_limit(self: RuntimeConfiguration, resource: i32) !c.rlimit {
        if (resource < 0 or resource >= c.RLIM_NLIMITS) {
            return kernel.errno.ErrnoSet.InvalidArgument;
        }

        return self.default_resource_limits[@intCast(resource)];
    }
};

fn ProcessManagerGenerator(comptime SchedulerType: anytype) type {
    return struct {
        pub const ContainerType = std.DoublyLinkedList;
        pub const ProcessType = Process;
        const Self = @This();
        /// What an unset `core` slot holds. Only ever compared, never dereferenced.
        const no_process: *ProcessType = @ptrFromInt(@alignOf(ProcessType));

        pub const PidMap = std.StaticBitSet(config.process.max_pid_value);
        pub const PidIterator = PidMap.Iterator(.{
            .kind = .unset,
        });

        processes: ContainerType,
        allocator: std.mem.Allocator,
        _scheduler: SchedulerType,
        _process_memory_pool: kernel.memory.heap.ProcessMemoryPool,
        _pid_map: std.StaticBitSet(config.process.max_pid_value),
        /// Who still owns each allocated pid: the process itself until it is
        /// reaped, plus its exit record until the parent collects it (a
        /// zombie keeps its pid). The pid returns to `_pid_map` at zero. Handing
        /// a pid out again while its old exit record waited let the parent's
        /// waitpid(new child) collect the old record and return at once --
        /// toysh never waits for a `$(...)` child, and after one, every
        /// following command in a script ran without being waited for.
        _pid_holds: [config.process.max_pid_value]u8,
        core: [hal.cpu.number_of_cores()]*ProcessType,
        /// What each core runs when the table holds nothing runnable. Not in
        /// `processes`, because everything that walks that list -- `ps`,
        /// `is_empty`, `has_live_child`, the other core's scan -- has no
        /// business with an idle process. Reached only through this array, so
        /// exactly one core can run it and no claim can contend.
        idle: [hal.cpu.number_of_cores()]?*ProcessType,
        terminate_list: std.DoublyLinkedList,
        runtime_configuration: RuntimeConfiguration,

        pub fn init(allocator: std.mem.Allocator) Self {
            log.debug("Using scheduler '{s}'", .{SchedulerType.Name});
            const processes_memory_pool = kernel.memory.heap.ProcessMemoryPool.init(allocator) catch |err| {
                log.err("Processes memory pool initialization failed: '{s}'", .{@errorName(err)});
                unreachable;
            };

            return Self{
                .processes = .{},
                .allocator = allocator,
                ._scheduler = SchedulerType.init(),
                ._process_memory_pool = processes_memory_pool,
                ._pid_map = std.StaticBitSet(config.process.max_pid_value).full,
                ._pid_holds = @splat(0),
                .core = @splat(no_process),
                .idle = @splat(null),
                .terminate_list = .{},
                .runtime_configuration = RuntimeConfiguration.init(),
            };
        }

        pub fn get_default_stack_size(self: *const Self) u32 {
            return self.runtime_configuration.default_stack_size;
        }

        pub fn set_default_stack_size(self: *Self, stack_size: u32) void {
            self.runtime_configuration.set_default_stack_size(stack_size);
        }

        pub fn get_runtime_configuration(self: *Self) *RuntimeConfiguration {
            return &self.runtime_configuration;
        }

        /// Pick what this core runs next. Runs in PendSV; reaping happens in
        /// `reap_terminated` from thread context instead. The lock is held
        /// across the whole scan because the scan *is* the claim -- a second
        /// core allowed between the test and `try_claim`'s store to `Running`
        /// would pick the same node.
        pub fn schedule_next(self: *Self) kernel.scheduler.Action {
            const flags = proctable_lock.lock_irqsave();
            defer proctable_lock.unlock_irqrestore(flags);

            // Ctrl-C on the console, noted by the receive path: delivered here,
            // under the lock the delivery needs and before the pick it affects.
            if (console_interrupts.swap(0, .acq_rel) != 0) self.signal_foreground_locked(c.SIGINT);

            if (self.processes.first) |first| {
                const action = self._scheduler.schedule_next(first);
                if (action != .NoAction) return action;
                return self.fall_back_to_idle();
            }
            // An empty table on the boot core is shutdown: `switch_to_main_task`
            // pops the frame `switch_to_the_first_task` left. A secondary core
            // has no such frame, and an empty table is normal for it, so it
            // idles instead.
            if (hal.cpu.coreid() == 0) return .ReturnToMain;
            return self.fall_back_to_idle();
        }

        /// Nothing in the table is runnable on this core, so park it in the idle
        /// process. Leaving a blocked process on the core instead would have it
        /// spin on `hal.irq.trigger(.pendsv)`, re-entering `schedule_next` and
        /// taking `proctable_lock` as fast as the core can issue it -- which
        /// throttles real work on the other core.
        ///
        /// Caller holds `proctable_lock`.
        fn fall_back_to_idle(self: *Self) kernel.scheduler.Action {
            const idle_process = self.idle[hal.cpu.coreid()] orelse return .NoAction;
            const current = self._scheduler.get_current() orelse return self._scheduler.claim(&idle_process.node);
            // Already parked, or still holding a process that can run: stay --
            // unless a tracer asked that process to stop. The stop is taken where
            // its context is stored (`Process.settle_ptrace_stop`), so the core
            // has to switch away from it once, even with nothing else to run: a
            // tracee spinning in user code on a core of its own never would, and
            // PTRACE_INTERRUPT waited forever on the board's second core.
            if (current == idle_process) return .NoAction;
            if (current.state == Process.State.Running and current.stop_request == 0) return .NoAction;
            return self._scheduler.claim(&idle_process.node);
        }

        /// Free every terminated process no core is still standing on. Thread
        /// context only: it releases a pid and frees the process's pages and the
        /// `Process` itself, so it takes `pagepool` (80) and `kheap` (90).
        ///
        /// `is_claimed_by_any_core` is what keeps a process on the terminate
        /// list until no core's cursor points at it -- an exiting process is
        /// still its own core's `current` while that core switches away, and
        /// freeing its stack there is a use-after-free of the context the switch
        /// is about to store.
        pub fn reap_terminated(self: *Self) void {
            while (true) {
                const victim = blk: {
                    const flags = proctable_lock.lock_irqsave();
                    defer proctable_lock.unlock_irqrestore(flags);

                    var next = self.terminate_list.first;
                    while (next) |node| {
                        const p: *Process = @alignCast(@fieldParentPtr("node", node));
                        next = node.next;
                        if (self._scheduler.is_claimed_by_any_core(&p.node)) continue;
                        self._scheduler.remove_process(&p.node);
                        self.terminate_list.remove(&p.node);
                        break :blk p;
                    }
                    break :blk null;
                };

                const p = victim orelse return;
                // Outside the lock: it is off both lists and no core is on it,
                // so nothing can reach it, and the frees below are the long part.
                const pool = self.get_process_memory_pool();
                // `deinit` destroys the process, so the pid it is keyed by has to
                // be read out first -- the trailing log line used to read it back
                // out of the freed struct.
                const dead_pid = p.pid;
                log.info("reap: pid={d} kernel_used={d} process_pages={d} alloc_count={d}", .{ dead_pid, kernel.memory.heap.malloc.get_usage(), pool.get_used_size(), kernel.memory.heap.malloc.get_counter() });
                ctx_trace(.reap, dead_pid, @intFromPtr(p.get_stack_bottom()), @intFromPtr(p.get_stack_top()));
                // Teardown first, pid second. Everything `deinit` still has to
                // give back -- the stack, and every page-pool run through
                // `release_pages_for` -- is keyed by pid alone, and the pid map
                // hands out the lowest free pid, so releasing it first publishes
                // this pid while its mappings are still in the pool.
                //
                // The other core is normally running the shell right here (this
                // runs in the idle process, and the shell was just woken by the
                // exit), so it spawns the next command into the pid this reap is
                // still unwinding. Both processes then share one `memory_map`
                // entry, and `release_pages_for` marks the *new* process's live
                // runs free and destroys their records: its modules get handed
                // out again a few allocations later, which is one process
                // finding another's data inside its own .data. It went unseen
                // with 32 KiB stacks and became reproducible at `ulimit -s 1024`
                // (tests2/119_random_stuff), where freeing and re-zeroing a 1 MiB
                // PSRAM stack stretches both sides of the window by ~40 ms each.
                // Its own children's uncollected exits die with it.
                p.release_exited_children(self);
                p.deinit();
                self.release_pid(dead_pid);
                log.info("reap: reaped pid={d} kernel_used={d} process_pages={d} alloc_count={d}", .{ dead_pid, kernel.memory.heap.malloc.get_usage(), pool.get_used_size(), kernel.memory.heap.malloc.get_counter() });
            }
        }

        /// Whether any live process works inside, or has a descriptor open
        /// under, `prefix`. See `Process.uses_path_under`.
        pub fn path_in_use(self: *Self, prefix: []const u8) bool {
            const flags = proctable_lock.lock_irqsave();
            defer proctable_lock.unlock_irqrestore(flags);
            var next = self.processes.first;
            while (next) |node| : (next = node.next) {
                const p: *Process = @alignCast(@fieldParentPtr("node", node));
                if (p.uses_path_under(prefix)) return true;
            }
            return false;
        }

        pub fn deinit(self: *Self) void {
            var next = self.processes.first;
            while (next) |node| {
                const p: *Process = @alignCast(@fieldParentPtr("node", node));
                next = node.next;
                p.deinit();
            }
            // `reap_terminated` may never have been reached, so anything still
            // on the terminate list here is a process nobody collected.
            next = self.terminate_list.first;
            while (next) |node| {
                const p: *Process = @alignCast(@fieldParentPtr("node", node));
                next = node.next;
                p.deinit();
            }
            self.terminate_list = .{};
            for (&self.idle) |*slot| {
                if (slot.*) |idle_process| idle_process.deinit();
                slot.* = null;
            }
            self._process_memory_pool.deinit();
        }

        pub fn get_pidmap(self: *const Self) std.StaticBitSet(config.process.max_pid_value) {
            const flags = pidmap_lock.lock_irqsave();
            defer pidmap_lock.unlock_irqrestore(flags);
            return self._pid_map;
        }

        fn get_next_pid(self: *Self) ?c.pid_t {
            const flags = pidmap_lock.lock_irqsave();
            defer pidmap_lock.unlock_irqrestore(flags);
            // find-then-clear is a read-modify-write across two operations: two
            // contexts can both see the same first free bit and both take it,
            // handing one pid to two processes.
            const maybe_index = self._pid_map.findFirstSet();
            if (maybe_index) |index| {
                self._pid_map.unset(index);
                self._pid_holds[index] = 1;
                return @intCast(index + 1);
            }
            log.err("No more PIDs available", .{});
            return null;
        }

        /// One more owner of `pid`: its exit record, until collected.
        fn hold_pid(self: *Self, pid: c.pid_t) void {
            const flags = pidmap_lock.lock_irqsave();
            defer pidmap_lock.unlock_irqrestore(flags);
            if (pid > 0 and pid <= config.process.max_pid_value) {
                self._pid_holds[@intCast(pid - 1)] +|= 1;
            }
        }

        /// Drop one owner of `pid`; the last one frees it for reuse.
        pub fn release_pid(self: *Self, pid: c.pid_t) void {
            const flags = pidmap_lock.lock_irqsave();
            defer pidmap_lock.unlock_irqrestore(flags);
            if (pid > 0 and pid <= config.process.max_pid_value) {
                const index: usize = @intCast(pid - 1);
                if (self._pid_holds[index] > 0) self._pid_holds[index] -= 1;
                if (self._pid_holds[index] == 0) self._pid_map.set(index);
            }
        }

        pub fn create_process(self: *Self, stack_size: u32, process_entry: anytype, args: ?*const anyopaque, cwd: []const u8) !void {
            // Reclaim before allocating: the idle process is the usual reaper,
            // but it never runs while both cores stay busy.
            self.reap_terminated();
            const maybe_pid = self.get_next_pid();
            if (maybe_pid) |pid| {
                const effective_stack_size = self.runtime_configuration.resolve_stack_size(stack_size);
                var new_process = try Process.init(self.allocator, effective_stack_size, process_entry, args, cwd, &self._process_memory_pool, null, pid, false);
                new_process.set_resource_limits(self.runtime_configuration.create_process_limits(effective_stack_size));
                // No parent: a pid used before must not keep the old one's link.
                self._process_memory_pool.set_parent(pid, 0);

                {
                    const flags = proctable_lock.lock_irqsave();
                    defer proctable_lock.unlock_irqrestore(flags);
                    self.processes.append(&new_process.node);
                }
                // A new runnable process. Outside the lock: ringing is an atomic
                // load and one MMIO store, but there is no reason to do it with
                // interrupts masked.
                smp.kick_idle_core();
                return;
            }
            return kernel.errno.ErrnoSet.TryAgain;
        }

        pub fn create_root_process(self: *Self, stack_size: u32, process_entry: anytype, args: ?*const anyopaque, cwd: []const u8) !void {
            const maybe_pid = self.get_next_pid();
            if (maybe_pid) |pid| {
                const effective_stack_size = self.runtime_configuration.resolve_stack_size(stack_size);
                var new_process = try Process.init(self.allocator, effective_stack_size, process_entry, args, cwd, &self._process_memory_pool, null, pid, true);
                new_process.set_resource_limits(self.runtime_configuration.create_process_limits(effective_stack_size));
                // No parent: a pid used before must not keep the old one's link.
                self._process_memory_pool.set_parent(pid, 0);
                {
                    const flags = proctable_lock.lock_irqsave();
                    defer proctable_lock.unlock_irqrestore(flags);
                    self.processes.append(&new_process.node);
                }
                self.core[hal.cpu.coreid()] = new_process;
                return;
            }
            return kernel.errno.ErrnoSet.TryAgain;
        }

        /// Give every core something to run when the table has nothing for it.
        /// Called after `create_root_process`, so the root keeps pid 1.
        pub fn create_idle_processes(self: *Self) !void {
            for (0..hal.cpu.number_of_cores()) |core| {
                try self.create_idle_process(core);
            }
        }

        fn create_idle_process(self: *Self, core: usize) !void {
            const pid = self.get_next_pid() orelse return kernel.errno.ErrnoSet.TryAgain;

            // `is_root` selects the shape of the initial stack frame, not init
            // status. A secondary core enters its idle process through
            // `switch_to_the_first_task`, which ends in `bx r0` from thread
            // mode, so the frame's LR slot must hold a raw entry address. Core 0
            // is already running the root process, so its idle process is only
            // entered by PendSV and needs a normal EXC_RETURN frame. The
            // distinction lasts one switch.
            const entered_by_first_task_hand_off = core != 0;
            const idle_process = try Process.init(
                self.allocator,
                idle_stack_size,
                &idle_process_entry,
                null,
                "/",
                &self._process_memory_pool,
                null,
                pid,
                entered_by_first_task_hand_off,
            );

            // Privileged regardless of the frame shape: the idle body reaps,
            // which frees to the kernel heap, and with
            // CONFIG_PROCESS_USE_MPU_KERNEL_PROTECTION an unprivileged idle
            // process would take a MemManage DACCVIOL on the first collection.
            idle_process.privileged = true;
            idle_process.resume_privileged = true;

            self.idle[core] = idle_process;

            // Seed the other cores' `core[]` slots, which are `undefined` until
            // their first switch, so every `instance.core[coreid()]` reader gets
            // a real process. This core's slot holds the root process already.
            if (core != hal.cpu.coreid()) {
                self.core[core] = idle_process;
            }

            log.info("idle process for core {d} is pid {d}", .{ core, pid });
        }

        pub fn get_process_memory_pool(self: *Self) *kernel.memory.heap.ProcessMemoryPool {
            return &self._process_memory_pool;
        }

        pub fn delete_process(self: *Self, pid: c.pid_t, return_code: i32) void {

            // Preemptible cleanup. Everything here takes a sleeping mutex --
            // the loader's directly, the filesystem's through `clear_fds` -- and
            // `RankedMutex` panics rather than block with preemption disabled.
            // The window `sys_exit`/`sys_kill` opened is for the tail of this
            // function, where the process hands the core away; it must not cover
            // this.
            preempt.preempt_enable();

            // If a vfork child exits without calling exec, restore parent's
            // writable sections that may have been corrupted. Keyed by the
            // exiting (child) pid; a no-op if it wasn't a vfork child.
            dynamic_loader.restore_parent_writable_sections(pid);

            if (self.get_process_for_pid(pid)) |exiting| {
                if (stackuse_file.enabled and !exiting.impl.stack_is_shared) {
                    if (exiting.get_executable_path()) |path| stackuse_file.record(path, exiting.impl.stack);
                }
                // Close this process's files in its own thread context, not in
                // `deinit`, which the reaper calls where the filesystem's
                // sleeping mutex is unavailable. Idempotent, so `deinit` may
                // still call it for the paths that never reach here.
                exiting.clear_fds();
                if (exiting.swapped) dynamic_loader.abandon_executable(pid) else dynamic_loader.release_executable(pid);
            }

            preempt.preempt_disable();

            // ── The hand-off, which is what the window is actually for ──────
            var next = self.processes.first;
            while (next) |node| {
                const p: *Process = @alignCast(@fieldParentPtr("node", node));
                next = node.next;
                if (p.pid == pid) {
                    // One lock across taking the context, recording the exit,
                    // waking, and leaving the table -- the other half of the pair
                    // `waitpid` describes. Recording the exit makes the condition
                    // true and the wake publishes it; a waiter on the other core
                    // that tests between them sees neither and blocks forever.
                    var handoff: VForkHandoff = .none;
                    {
                        const flags = proctable_lock.lock_irqsave();
                        defer proctable_lock.unlock_irqrestore(flags);

                        // Decided before anything below acts on it, and taken
                        // rather than read: the parent's saved frames can be
                        // restored exactly once, so a second hand-off would reach
                        // `process_vfork_back_here` with nothing left to restore
                        // and resume the parent by popping whatever the child had
                        // scribbled over its frames.
                        handoff = take_vfork_handoff("exit", p);

                        // Leave the status where waitpid can find it. This is the
                        // one funnel every exit path comes through.
                        if (p._parent) |parent| {
                            self.hold_pid(pid);
                            parent.record_child_exit(pid, return_code);
                            // Even when the record could not be made: a parent
                            // in waitpid looks at the table again on waking.
                            parent.wake_from(parent.any_child_blocker());
                        }
                        // A tracer that is not the parent learns of the exit too,
                        // and a tracer that is exiting lets its tracees go.
                        if (p.tracer) |tracer| {
                            if (p._parent != tracer) tracer.record_tracee_exit(pid, return_code);
                        }
                        self.detach_tracees_locked(p);
                        p.unblock_parent();
                        p.schedule_removal();
                        p.unblock_all(return_code);
                        self.orphan_children_locked(p);
                        self._process_memory_pool.forget_process(pid);

                        self.processes.remove(&p.node);
                        self.terminate_list.append(&p.node);

                        // Claim the parent before the lock drops. `unblock_parent`
                        // just published it as `Ready`, and a vfork parent must
                        // not be resumed from its stored context: the hand-off
                        // below re-enters it through `_vfork_context` and
                        // rewrites its stack, so the frame at its
                        // `stack_position` is not where it resumes. Leaving it
                        // claimable lets the other core take it and HardFault.
                        //
                        // Only for a hand-off that is actually going to happen.
                        // The claim is half of a pair, and claiming without the
                        // branch below is the same fault by a slower route; a
                        // `.refused` parent is parked and must stay unclaimed.
                        switch (handoff) {
                            .take => |h| {
                                self._scheduler.set_next(&h.parent.node);
                                self.core[hal.cpu.coreid()] = h.parent;
                            },
                            .none, .refused => {},
                        }
                    }

                    // Outside the lock: an atomic load and one MMIO store, with
                    // no reason to do it masked. A vfork parent is already
                    // claimed above, so it cannot be taken by the woken core.
                    smp.kick_idle_core();

                    switch (handoff) {
                        .take => |h| {
                            arch.disable_interrupts();
                            vfork_restore_target.current().* = h.parent;
                            _ = process_get_back_to_parent_vfork(pid, h.sp, h.lr, @intFromPtr(h.parent.get_stack_bottom()));
                            return;
                        },
                        // Nothing was committed to the parent, so this is the
                        // ordinary exit tail: fall through to the PendSV loop.
                        .none, .refused => {},
                    }

                    break;
                }
            }
            // Closes the window `sys_exit` / `sys_kill` opened. Released once,
            // outside the loop -- this process is never scheduled again, so the
            // loop only keeps re-pending the switch off this stack.
            preempt.preempt_enable();
            arch.memory_barrier_release();
            if (!std.mem.eql(u8, "host", config.cpu.arch)) {
                while (true) {
                    hal.irq.trigger(.pendsv);
                }
            } else {
                hal.irq.trigger(.pendsv);
            }
        }

        /// `vfork(2)`: create a child that runs on its parent's stack until it
        /// execs or exits, and hand this core to it without a context switch.
        ///
        /// The preemption window opens at `wait_for_process`, and neither end is
        /// free to move. Earlier would cover the loader calls, which take a
        /// sleeping mutex and panic if they block with preemption disabled.
        /// Later would let a PendSV switch the parent out after it is marked
        /// Blocked, leaving the child created, unreleased and unreachable.
        pub fn vfork(self: *Self, context: *const volatile c.vfork_context) !i32 {
            const current_process = self.get_current_process();
            if (!kernel_heap_has_room_for_a_process()) {
                return kernel.errno.ErrnoSet.TryAgain;
            }
            const maybe_pid = self.get_next_pid();
            if (maybe_pid == null) {
                return kernel.errno.ErrnoSet.TryAgain;
            }

            // Reserve room for the part of this stack the child will run over
            // before anything else is committed, so a heap too small for it
            // fails the call rather than the hand-off.
            reserve_vfork_stack_for(current_process, context) catch |err| {
                log.err("vfork failed reserving the stack backup for pid={d}: {s}", .{ current_process.pid, @errorName(err) });
                return kernel.errno.ErrnoSet.TryAgain;
            };

            const new_process = current_process.vfork(&self._process_memory_pool, maybe_pid.?) catch |err| {
                log.err("vfork failed creating child for pid={d}: {s}", .{ current_process.pid, @errorName(err) });
                return -1;
            };
            // The pool's copy of the link: who may have a swapped-out
            // process's pages (`ProcessMemoryPool.may_take_lent`).
            self._process_memory_pool.set_parent(new_process.pid, current_process.pid);

            // Both of these take `loader_lock`, so they have to happen up here.
            // Safe to be preempted across: the parent is still `Running` and the
            // child is not in `processes`, so nothing can observe or schedule it.
            var got: usize = 0;
            if (dynamic_loader.get_executable_for_pid(current_process.pid)) |exec| {
                if (exec.module.unique_data) |ud| {
                    if (ud.got) |got_ptr| {
                        got = @intFromPtr(got_ptr.ptr);
                    }
                }
            }
            context.pid.* = new_process.pid;

            // Save parent's writable sections before child runs on shared memory.
            // The child does not run until `process_vfork_child` below, so this
            // is early enough outside the window.
            dynamic_loader.save_parent_writable_sections(current_process.pid, new_process.pid);

            // ── The hand-off. PendSV must not fire from here on ──────────────
            preempt.preempt_disable();
            errdefer preempt.preempt_enable();

            const Action = struct {
                pub fn on_process_unblock(ctx: ?*anyopaque, rc: i32) void {
                    _ = ctx;
                    _ = rc;
                }
            };

            // This is what blocks the parent, and therefore what the window has
            // to cover.
            current_process.wait_for_process(new_process, &Action.on_process_unblock, new_process) catch |err| {
                log.err("vfork failed registering wait for parent pid={d} child pid={d}: {s}", .{ current_process.pid, new_process.pid, @errorName(err) });
                return -1;
            };

            {
                const flags = proctable_lock.lock_irqsave();
                defer proctable_lock.unlock_irqrestore(flags);
                self.processes.append(&new_process.node);
                self._scheduler.set_next(&new_process.node);
            }
            self.core[hal.cpu.coreid()] = new_process;
            // child is now running without context switch, but uses parent stack until exec
            // switch without context switch, just to represent correct state
            arch.disable_interrupts();
            return process_vfork_child(@intFromPtr(context.sp.?), got, @intFromPtr(context.lr.?), context.is_fpu_used);
        }

        // load executable into process

        pub const ExecuteContext = struct {
            symbol: usize,
            argc: i32,
            argv: [*c][*c]u8,
            envp: [*c][*c]u8,
            envpc: i32,
        };

        /// Record where the suspended parent resumes, and save the stack the
        /// child is about to run over. Returns true when the save succeeded,
        /// which is the condition for releasing the child on its caller's stack
        /// pointer rather than the kernel's.
        ///
        /// `stack_pointer` is both the parent's resume position and the bottom
        /// of the region to save; the caller is below it, which makes the copy
        /// safe.
        pub fn set_vfork_back_point(self: *Self, back_point: usize, stack_pointer: usize) bool {
            // The core already runs the child here (`vfork` hands the core over
            // before releasing it), so the context belongs to the child and the
            // stack being saved to its parent.
            const child = self.core[hal.cpu.coreid()];
            const parent = child._parent orelse {
                child._vfork_context = .{ .fp = 0, .sp = stack_pointer, .lr = back_point, .saved = false };
                return false;
            };
            // Save first, then publish the context carrying the outcome. The
            // hand-off reads `saved` to tell "nothing to restore because the
            // child stayed below the frames" from "nothing to restore because
            // the frames were already consumed" -- the second is a lost restore
            // and used to be silent.
            const saved = parent.save_vfork_stack(stack_pointer);
            child._vfork_context = .{
                .fp = 0,
                .sp = stack_pointer,
                .lr = back_point,
                .saved = saved,
            };
            return saved;
        }

        /// Put a suspended parent's stack back, immediately before it resumes.
        /// Called from `process_get_back_to_parent_vfork` once it is on the
        /// parent's resume position, so everything this pushes is below the
        /// region being rewritten.
        /// Restores the process the hand-off named, not whatever this core
        /// happens to hold. `core[coreid()]` is per-core state the scheduler
        /// rewrites on every switch, so inferring the target from it made the
        /// restore silently correct-looking against the wrong process.
        pub fn restore_vfork_back_stack(self: *Self) void {
            _ = self;
            const slot = vfork_restore_target.current();
            const target = slot.* orelse {
                log.err("vfork: restore ran with no hand-off target recorded", .{});
                return;
            };
            slot.* = null;

            const before = target.vfork_save_state();
            const restored = target.restore_vfork_stack();
            var written: usize = 0;
            if (before.len >= 40) {
                const dest: [*]const u8 = @ptrFromInt(before.base);
                written = std.mem.readInt(u32, dest[36..40][0..4], .little);
            }
            ctx_trace(.vrestore, target.pid, before.base, written);
            if (!restored) {
                // Reached only when `saved` said there would be something here;
                // the hand-off check upstream refuses that case, so this is the
                // last line of defence rather than the expected path.
                log.err("vfork: pid={d} resumes with nothing restored at 0x{X}", .{ target.pid, before.base });
            }
        }

        /// Clone the exec argv and envp into a single array owned by the new
        /// process. The layout follows the SysV convention so the C runtime can
        /// recover the environment without extra register plumbing:
        ///
        ///   [ argv0 .. argv(argc-1), NULL, env0 .. env(envc-1), NULL ]
        ///
        /// argv[argc] is the argv terminator; the environment starts at
        /// argv[argc + 1] (crt1 sets `environ = &argv[argc + 1]`). The trailing
        /// NULL is always present (even for an empty environment), so the
        /// derivation is valid regardless of env size.
        fn clone_exec_args(allocator: std.mem.Allocator, argv: [*c][*c]u8, envp: [*c][*c]u8) !struct {
            argc: usize,
            argv: [*c][*c]u8,
        } {
            var argc: usize = 0;
            while (argv[argc] != null) : (argc += 1) {}

            var envc: usize = 0;
            if (envp != null) {
                while (envp[envc] != null) : (envc += 1) {}
            }

            // Lay out the pointer array (argv, NULL, envp, NULL) followed by all
            // string bytes in ONE contiguous block. The exec target's process
            // memory pool is page-granular (4 KiB minimum per allocation), so the
            // old one-dupeZ-per-string scheme burned a whole page on every argv
            // and envp entry — ~14 pages (~56 KiB) for a typical command. Packing
            // them collapses that to a single page. crt1 still recovers `environ`
            // from &argv[argc + 1] because the pointer array stays contiguous.
            const n_ptrs = argc + 1 + envc + 1;
            const ptr_bytes = n_ptrs * @sizeOf([*c]u8);
            var str_bytes: usize = 0;
            {
                var i: usize = 0;
                while (i < argc) : (i += 1) str_bytes += std.mem.span(argv[i]).len + 1;
                i = 0;
                while (i < envc) : (i += 1) str_bytes += std.mem.span(envp[i]).len + 1;
            }

            const block = try allocator.alloc(u8, ptr_bytes + str_bytes);
            errdefer allocator.free(block);
            // The process page allocator returns page-aligned memory, so the
            // pointer array at offset 0 is safely aligned for [*c]u8.
            const ptrs: [*][*c]u8 = @ptrCast(@alignCast(block.ptr));

            var str_off: usize = ptr_bytes;
            var i: usize = 0;
            while (i < argc) : (i += 1) {
                const source = std.mem.span(argv[i]);
                @memcpy(block[str_off .. str_off + source.len], source);
                block[str_off + source.len] = 0;
                ptrs[i] = @ptrCast(block.ptr + str_off);
                str_off += source.len + 1;
            }
            ptrs[argc] = null;

            i = 0;
            while (i < envc) : (i += 1) {
                const source = std.mem.span(envp[i]);
                @memcpy(block[str_off .. str_off + source.len], source);
                block[str_off + source.len] = 0;
                ptrs[argc + 1 + i] = @ptrCast(block.ptr + str_off);
                str_off += source.len + 1;
            }
            ptrs[argc + 1 + envc] = null;

            return .{
                .argc = argc,
                .argv = @ptrCast(ptrs),
            };
        }

        // TODO: exec on currently running process is not supported yet
        /// `argv_scratch`, when given, is a block from `path_allocator` backing
        /// `argv` (a `#!` rewrite, see sys_execve): freed here once the arguments are
        /// copied -- this function may not return -- and set to null so the
        /// caller frees it only when the exec failed before that point.
        ///
        /// `node`, when given, is the already-resolved file for `path`: `sys_execve`
        /// looked it up to sniff the `#!` line and hands it over so the image is
        /// installed from the same directory entry the sniff read. It is consumed
        /// (released) by `load_executable_node` on every exit of that call.
        /// `load_start_us` is when the caller started resolving the path, so the
        /// reported load window still covers the lookup.
        pub fn prepare_exec(self: *Self, path: []const u8, argv: [*c][*c]u8, envp: [*c][*c]u8, path_allocator: ?std.mem.Allocator, argv_scratch: ?*?[]usize, node: ?*kernel.fs.Node, load_start_us: u64) !i32 {
            var owns_path = path_allocator != null;
            errdefer if (owns_path) path_allocator.?.free(path);
            const current_process = self.get_current_process();

            // Restore parent's writable sections that may have been corrupted
            // by the vfork child running on shared memory before exec. Keyed by
            // this (child) process's pid — the snapshot save() stored at vfork.
            dynamic_loader.restore_parent_writable_sections(current_process.pid);

            // Pre-exec pool occupancy: how much of each tier is already resident
            // (suspended parent shell + its libs) BEFORE this image's pages load.
            // This is the baseline a new process — e.g. tcc — inherits and must
            // share, so its own headroom before PSRAM spill is cap - this.
            if (perf.enabled) {
                const pool = self.get_process_memory_pool();
                perf.trace("base pid={d} sram_used={d} sram_cap={d} psram_used={d} psram_cap={d}", .{
                    current_process.pid,
                    pool.used_pages(0),
                    pool.region_page_count(0),
                    pool.used_pages(1),
                    pool.region_page_count(1),
                });
            }

            // TODO: move loader to struct, pass allocator to loading functions
            // Not a YAFF image (a script without "#!", data, ...) is ENOEXEC,
            // which is what a shell falls back on to run it itself.
            const load_allocator = current_process.get_process_memory_allocator();
            // The stack first (see Process.preallocate_stack), at the size
            // finish_exec will give it. Only with the node sys_execve resolved:
            // its header costs no second path lookup.
            if (node) |resolved| {
                const hint = dynamic_loader.node_stack_hint(resolved);
                const cur_stack = try current_process.get_resource_limit(c.RLIMIT_STACK);
                const stack_limit = exec_stack_limit(cur_stack, current_process.stack_limit_from_image, self.runtime_configuration.default_stack_size, hint) orelse cur_stack;
                if (std.math.cast(u32, stack_limit.rlim_cur)) |size| current_process.preallocate_stack(size);
            }
            errdefer current_process.drop_pending_stack();
            const loaded = blk: {
                if (node) |resolved| break :blk dynamic_loader.load_executable_node(resolved, path, load_allocator, current_process.pid, load_start_us, current_process.tracer != null);
                break :blk dynamic_loader.load_executable_in(path, load_allocator, current_process.pid, current_process.tracer != null);
            };
            const executable = loaded catch |err| {
                return if (err == error.IncorrectSignature) kernel.errno.ErrnoSet.ExecFormatError else err;
            };
            return @call(.never_inline, finish_exec, .{ self, current_process, executable, path, &owns_path, path_allocator, argv, envp, argv_scratch });
        }

        /// The rest of an exec, after the load. Out of line for the stack: the load is
        /// the deepest thing a process's stack ever holds (it runs on the vfork parent's
        /// stack), and none of this has to be in a frame under it.
        fn finish_exec(self: *Self, current_process: *Process, executable: anytype, path: []const u8, owns_path: *bool, path_allocator: ?std.mem.Allocator, argv: [*c][*c]u8, envp: [*c][*c]u8, argv_scratch: ?*?[]usize) !i32 {
            // Taken from inside the loader, not measured around this call: on a
            // profiling build the loader's own trace lines are written before
            // it returns, and billing those to the load overstated it 6x.
            current_process.cold._load_us = dynamic_loader.last_executable_load_us;

            // Mark the load/relocate boundary so process exit can report real
            // execution time separately from dynamic-load time (perf profiling).
            // Also reset the memory-pool peak marks so the run's peak SRAM/PSRAM
            // usage (spill detection) is attributable to this exec'd image.
            if (perf.enabled) {
                current_process.cold._exec_loaded_time = hal.time.get_time_us();
                self.get_process_memory_pool().reset_peaks();
                // The syscall counters are system-wide, so they only mean "this
                // process" if the window starts here. It holds for the smoke
                // suite because the parent shell is blocked in waitpid for the
                // whole run: whatever it was doing before landed in the
                // previous window, and its waitpid is recorded after this
                // image's dump. Concurrent processes would mix.
                perf.reset();
            }

            // Record what is now running before the path goes away: this is
            // what /proc/<pid>/exe reports, and readlink on it is how a
            // Linux-shaped program locates its own binary.
            current_process.set_executable_path(path) catch |err| {
                log.warn("pid={d}: could not record exe path: {s}", .{ current_process.pid, @errorName(err) });
            };

            // Free the path now — it's no longer needed, and this function may
            // not return normally (process_get_back_to_parent_vfork bypasses
            // all defers in the caller).
            if (path_allocator) |alloc| {
                alloc.free(path);
                owns_path.* = false;
            }
            const exec_allocator = current_process.get_process_memory_allocator();
            // argv_copy holds argv and envp contiguously (see clone_exec_args);
            // crt1 recovers `environ` from &argv[argc + 1].
            const argv_copy = try clone_exec_args(exec_allocator, argv, envp);
            if (argv_scratch) |scratch| {
                if (scratch.*) |block| {
                    if (path_allocator) |alloc| alloc.free(block);
                }
                scratch.* = null;
            }
            const argc = argv_copy.argc;

            var symbol: SymbolEntry = undefined;
            if (executable.module.entry) |entry| {
                symbol = entry;
            } else if (executable.module.find_symbol("_start")) |entry| {
                symbol = entry;
            } else {
                return -1;
            }

            // The exec has succeeded: drop the close-on-exec descriptors. Here,
            // before the preemption window below, because closing a file may
            // take the sleeping fs_lock.
            current_process.close_on_exec_fds();

            // An exec'd image is a user program and must run unprivileged so the
            // MPU keeps it out of the kernel heap and stack.
            current_process.privileged = false;
            // Handlers do not survive exec (ignored signals do).
            current_process.sig_handled = 0;

            // Apply the per-image stack hint from the YAFF header so an applet
            // sizes its stack to what it declared (e.g. shell tools want far
            // less than the 32 KiB default that tcc needs); see
            // `exec_stack_limit` for when an inherited limit wins instead.
            const cur_stack = try current_process.get_resource_limit(c.RLIMIT_STACK);
            if (exec_stack_limit(cur_stack, current_process.stack_limit_from_image, self.runtime_configuration.default_stack_size, executable.module.stack_size)) |limit| {
                try current_process.set_resource_limit(c.RLIMIT_STACK, limit);
                current_process.stack_limit_from_image = executable.module.stack_size != no_stack_hint;
            }

            // The window starts here, not at the top: what follows rewrites this
            // process's own stack and hands the core to its parent, so PendSV
            // must not fire inside it. Everything above is the image load, which
            // is milliseconds of card I/O and takes the sleeping `loader_lock`.
            //
            // The flag rather than a `defer`: the vfork tail hands off through
            // `process_get_back_to_parent_vfork`, which never returns, so a
            // `defer` would never run -- but every `try` and the ordinary return
            // must still release.
            preempt.preempt_disable();
            var preempt_held = true;
            defer if (preempt_held) preempt.preempt_enable();

            try current_process.reallocate_stack();

            // Apply the per-image heap profile now that the image + stack are
            // resident: bound dynamic growth to heap_size beyond this baseline.
            // 0xFFFFFFFF = free to grow in the shared paged pool (the default).
            current_process.set_heap_limit_bytes(executable.module.heap_size);

            try current_process.reinitialize_stack(&call_main, argc, @intFromPtr(argv_copy.argv), symbol.address, symbol.target_got_address);
            // A vfork child stops sharing its parent's stack here: it has its own
            // now (reallocate_stack), and the parent is handed back below. Left
            // set, it outlived the exec for good: the exit-frame ceiling of a
            // later fault came from the parent's next vfork, and swap passed over
            // every exec'd process -- make included.
            current_process._stack_shared_with_parent = false;

            // Under `proctable_lock`, like the identical hand-off in
            // `delete_process`: `set_next` claims the parent and, through
            // `update_current`, releases this process and moves this core's
            // cursor, all of which the other core reads on every scan. Nothing
            // inside takes a sleeping lock, and the image load above has already
            // released the ones it held.
            //
            // The decision comes first and inside the same lock. The claim is
            // only correct paired with the branch that follows it: a parent
            // claimed for a hand-off that then does not happen is left unblocked
            // and never resumed, so the scheduler enters it at its stored
            // context -- the one position a vfork parent must not be entered at.
            const handoff = blk: {
                const flags = proctable_lock.lock_irqsave();
                defer proctable_lock.unlock_irqrestore(flags);
                // A traced process stops before the first instruction of the new
                // image, so its tracer can set breakpoints in it. Shown once its
                // core lets go of it (`Process.settle_ptrace_stop`).
                if (current_process.tracer != null) current_process.ptrace_stop_pending = c.SIGTRAP;
                const decision = take_vfork_handoff("exec", current_process);
                switch (decision) {
                    .take => |h| {
                        self._scheduler.set_next(&h.parent.node);
                        self.core[hal.cpu.coreid()] = h.parent;
                    },
                    // A plain `execve` with no parked parent behind it. This
                    // core needs some process other than this one to switch to,
                    // so the switch enters the new image (its frame is freshly
                    // built and marked uninitialised) rather than storing over
                    // it: the core's idle process. Never a parent that is not
                    // runnable: claimed, it runs from its stored context whatever
                    // its state, and a shell blocked in waitpid for this process
                    // (zig handing over to its build runner) took over the core
                    // and faulted when it exited.
                    //
                    // Claimed, not switched to: `claim` only sets this core's
                    // `next`, and the PendSV below makes the switch. `set_next`
                    // here also ran `update_current`, which released this process
                    // -- `Ready`, on no core's cursor -- while this core was still
                    // inside its SVC. On two cores the other one took it and
                    // started the new image, this core's PendSV found nothing to
                    // switch to, and the SVC returned into the old image on its
                    // released stack: zig exec'ing its build runner on the Pico
                    // Plus 2 jumped through 0xAAAA.... (2026-11-11). The switch
                    // releases it instead, once this core has left it, and
                    // switches without storing because it is uninitialised.
                    //
                    // The idle process rather than the parent: a parent that is
                    // `Running` may be running on the other core, and claiming it
                    // here would run it on both.
                    .none => {
                        // No idle process: only the host tests.
                        const next_process = self.idle[hal.cpu.coreid()] orelse current_process._parent.?;
                        _ = self._scheduler.claim(&next_process.node);
                    },
                    // A parked, unresumable parent. Naming it here is the bug
                    // this split exists to prevent -- the claim would hand it to
                    // the next switch. See the branch below for what settles
                    // this process instead.
                    .refused => {},
                }
                break :blk decision;
            };

            switch (handoff) {
                .take => |h| {
                    current_process.unblock_parent();
                    arch.disable_interrupts();
                    // `process_get_back_to_parent_vfork` issues the matching
                    // release itself, from the parent's stack, so this must not.
                    preempt_held = false;
                    vfork_restore_target.current().* = h.parent;
                    return process_get_back_to_parent_vfork(current_process.pid, h.sp, h.lr, @intFromPtr(h.parent.get_stack_bottom()));
                },
                .refused => {
                    // Nothing was committed to the parent, so the only thing
                    // left to settle is this process. The image is loaded and
                    // its frame rebuilt, but the hand-off was the exec's way of
                    // leaving this stack, so report the failure and let the
                    // caller's own error path run: a vfork child is still on its
                    // parent's stack here, which is where it was before the
                    // call, so returning to it is safe and it normally `_exit`s
                    // straight away. Reported rather than returning 0, which
                    // libc reads as "exec succeeded and came back" and turns
                    // into whatever errno happened to be lying around.
                    //
                    // The pend is for the case where something else is runnable:
                    // this process is uninitialised, so a switch away releases it
                    // without storing, and it is entered at `call_main` if it is
                    // ever picked again. When nothing else is runnable the
                    // scheduler keeps it here (`fall_back_to_idle` holds a
                    // `Running` current), which is why the error return, not the
                    // pend, is what makes this path defined. Released explicitly
                    // rather than through the `defer` so the pend is not swallowed
                    // by the window this opened.
                    preempt_held = false;
                    preempt.preempt_enable();
                    hal.irq.trigger(.pendsv);
                    return kernel.errno.ErrnoSet.TryAgain;
                },
                .none => {
                    // The switch to the new image has to be pended, as in
                    // `.refused`: without it the SVC returned straight into the
                    // old image -- its stack and code already released -- and a
                    // plain execve (one by a process that is not a vfork child,
                    // such as zig handing over to its build runner) faulted.
                    // This process is uninitialised, so the switch away releases
                    // it without storing and it is entered at `call_main`.
                    preempt_held = false;
                    preempt.preempt_enable();
                    hal.irq.trigger(.pendsv);
                    return 0;
                },
            }
        }

        pub fn get_process_for_pid(self: *Self, pid: i32) ?*Process {
            const flags = proctable_lock.lock_irqsave();
            defer proctable_lock.unlock_irqrestore(flags);
            return self.get_process_for_pid_locked(pid);
        }

        /// `get_process_for_pid` for a caller that already holds
        /// `proctable_lock`. See `has_live_child_locked`.
        fn get_process_for_pid_locked(self: *Self, pid: i32) ?*Process {
            var next = self.processes.first;
            while (next) |node| {
                const p: *Process = @alignCast(@fieldParentPtr("node", node));
                if (p.pid == pid) {
                    return p;
                }
                next = node.next;
            }
            return null;
        }

        /// Wake every process parked on `blocker` -- the counterpart to
        /// `Process.block_on`, for a waiter that cannot be named in advance.
        /// The caller must hold no lock ranked below `proctable`, which this
        /// takes.
        pub fn wake_all_blocked_on(self: *Self, blocker: *const anyopaque) void {
            {
                const flags = proctable_lock.lock_irqsave();
                defer proctable_lock.unlock_irqrestore(flags);
                var next = self.processes.first;
                while (next) |node| {
                    const p: *Process = @alignCast(@fieldParentPtr("node", node));
                    next = node.next;
                    p.wake_from(blocker);
                }
            }
            // Anything woken here is runnable now rather than at the woken
            // process's next timer tick, which is the whole point of a doorbell.
            smp.kick_idle_core();
        }

        /// Does this process still have a child that could be waited for?
        /// A process's children outlive it: once it is freed nothing may still
        /// reach it through `_parent`. A background job whose shell exited
        /// first recorded its exit into the freed parent's list, through an
        /// allocator read out of freed memory (a jump to 0xAAAAAAAA). Its
        /// exit now goes unrecorded -- nobody is left to collect it. Caller
        /// holds `proctable_lock`.
        fn orphan_children_locked(self: *Self, parent: *const Process) void {
            var next = self.processes.first;
            while (next) |node| : (next = node.next) {
                const q: *Process = @alignCast(@fieldParentPtr("node", node));
                if (q._parent == parent) q._parent = null;
            }
            next = self.terminate_list.first;
            while (next) |node| : (next = node.next) {
                const q: *Process = @alignCast(@fieldParentPtr("node", node));
                if (q._parent == parent) q._parent = null;
            }
        }

        /// The only child of `parent` still running, or null for none or several.
        /// Caller holds `proctable_lock`.
        fn sole_live_child_locked(self: *Self, parent: *const Process) ?*Process {
            var found: ?*Process = null;
            var next = self.processes.first;
            while (next) |node| : (next = node.next) {
                const p: *Process = @alignCast(@fieldParentPtr("node", node));
                if (p._parent != parent or p.state == Process.State.Terminated) continue;
                if (found != null) return null;
                found = p;
            }
            return found;
        }

        pub fn has_live_child(self: *Self, parent: *const Process) bool {
            const flags = proctable_lock.lock_irqsave();
            defer proctable_lock.unlock_irqrestore(flags);
            return self.has_live_child_locked(parent);
        }

        /// `has_live_child` for a caller that already holds `proctable_lock`.
        /// `Ranked` does not recurse, so this is not optional -- see `waitpid`,
        /// which has to hold the lock across the test *and* the block.
        fn has_live_child_locked(self: *Self, parent: *const Process) bool {
            var next = self.processes.first;
            while (next) |node| {
                const p: *Process = @alignCast(@fieldParentPtr("node", node));
                next = node.next;
                if (p._parent != parent) continue;
                if (p.state == Process.State.Terminated) continue;
                return true;
            }
            return false;
        }

        /// `waitpid(2)`. `pid` of -1 means "any child", which is what a shell's
        /// `wait` uses.
        pub fn waitpid(self: *Self, pid: i32, status: *i32, options: i32) !i32 {
            const current_process = self.get_current_process();
            const nohang = (options & wnohang) != 0;

            // A tracer comes round again: a stop it has already reported, or
            // another child's exit, wakes it without anything for this call.
            while (true) {
                // Woken for a stop as well as for an exit: a tracer waiting for a
                // tracee blocks on its collection list, which both wake.
                var waits_for_tracee = false;

                // Registration runs with preemption refused; the wait itself must
                // not. `proctable_lock` is held across the whole decision, which is
                // what makes it safe on two cores: refusing preemption stops only
                // *this* core switching between the test and the block, and the
                // child is exiting on the other one. Without it the wake lands
                // before `block_on` and is lost, parking a shell forever on
                // `hello & wait`. The exit path takes the same lock across
                // `record_child_exit` and the wake.
                {
                    preempt.preempt_disable();
                    defer preempt.preempt_enable();

                    const flags = proctable_lock.lock_irqsave();
                    defer proctable_lock.unlock_irqrestore(flags);

                    // A child that has already finished is collected without
                    // blocking, whichever form of the call this is.
                    if (current_process.take_exited_child(pid)) |exited| {
                        if (exited.owned) self.release_pid(exited.pid);
                        status.* = exited.status;
                        return exited.pid;
                    }
                    // So is a tracee's stop nobody has been told of yet.
                    if (self.take_tracee_stop_locked(current_process, pid)) |stop| {
                        status.* = stop.status;
                        return stop.pid;
                    }

                    if (pid == -1) {
                        waits_for_tracee = self.has_live_tracee_locked(current_process);
                        if (!waits_for_tracee and !self.has_live_child_locked(current_process)) {
                            return kernel.errno.ErrnoSet.NoChildProcesses;
                        }
                        if (nohang) return 0;
                        // Any child's exit ends this wait, so only a lone child
                        // makes it safe to swap this process out for.
                        current_process.swap_heir = if (self.sole_live_child_locked(current_process)) |child| child.pid else 0;
                        // Blocking on the collection list rather than on one child:
                        // whichever child finishes first records its exit there and
                        // wakes this process (`Process.record_child_exit`).
                        current_process.block_on(current_process.any_child_blocker());
                    } else {
                        // Not in the table and not among the collected exits above:
                        // nothing by that pid is left to wait for (it was collected
                        // already, or never existed), so ECHILD. Answering `pid`
                        // with a stale status told the caller it had just collected
                        // it -- toysh's `wait`, which asked again for the pid it
                        // last reaped, spun on that answer forever.
                        const p = self.get_process_for_pid_locked(pid) orelse return kernel.errno.ErrnoSet.NoChildProcesses;
                        if (p.state == Process.State.Terminated) {
                            status.* = current_process.child_exit_code;
                            return pid;
                        }
                        if (nohang) return 0;
                        current_process.swap_heir = p.pid;

                        if (p.tracer == current_process or p._parent == current_process) {
                            // Its exit records itself on the collection list and
                            // wakes it, and so does a tracee's stop
                            // (`Process.wake_tracer`): wait there, and look again.
                            waits_for_tracee = true;
                            current_process.block_on(current_process.any_child_blocker());
                        } else {
                            // The status comes from the child's exit record, read below
                            // once this process runs again: written from the child's
                            // exit, it went into this process's memory while that may
                            // have been out on swap -- into somebody else's pages.
                            const Action = struct {
                                pub fn on_process_finished(_: ?*anyopaque, _: i32) void {}
                            };
                            current_process.wait_for_process(p, &Action.on_process_finished, null) catch {
                                return -1;
                            };
                        }
                    }
                }

                // Preemption is enabled here, which is the point: yielding is the
                // only way the child ever runs.  Nothing below touches this
                // process's memory but its stack until the swap-in, so the pool may
                // write the rest out meanwhile (`swap_out_waiting`).
                current_process.swap_eligible = true;
                // A signal for this process cuts the wait short (EINTR below);
                // the collection-list waits re-check what they wait for.
                current_process.interruptible_wait = pid == -1 or waits_for_tracee;
                while (current_process.state == Process.State.Blocked) {
                    hal.irq.trigger(.pendsv);
                    current_process.reevaluate_state();
                }
                current_process.interruptible_wait = false;
                current_process.swap_eligible = false;
                if (current_process.swapped and !self.swap_in_current(current_process)) {
                    // Killed by the swap-in watchdog. Nothing of this process may be
                    // touched from here on -- `status` least of all: it points into
                    // memory that belongs to somebody else now.
                    return kernel.errno.ErrnoSet.OutOfMemory;
                }

                // Woken because a child finished: which one is known only from the
                // record it left, so `waitpid(-1)` reports the pid it collected.
                if (current_process.take_exited_child(pid)) |exited| {
                    if (exited.owned) self.release_pid(exited.pid);
                    status.* = exited.status;
                    return exited.pid;
                }
                {
                    const flags = proctable_lock.lock_irqsave();
                    defer proctable_lock.unlock_irqrestore(flags);
                    if (self.take_tracee_stop_locked(current_process, pid)) |stop| {
                        status.* = stop.status;
                        return stop.pid;
                    }
                }
                if (current_process.signal_pending()) return kernel.errno.ErrnoSet.InterruptedSystemCall;
                if (waits_for_tracee) continue;
                // Falling past this means the exit could not be recorded at all.
                status.* = current_process.child_exit_code;
                return pid;
            }
        }

        const TraceeStop = struct { pid: c.pid_t, status: i32 };

        /// A stop of one of `tracer`'s tracees (`pid`, or any for -1) that its
        /// waitpid has not reported, as a wait status: WIFSTOPPED, WSTOPSIG the
        /// signal.  Marked reported.  Caller holds `proctable_lock`.
        fn take_tracee_stop_locked(self: *Self, tracer: *const Process, pid: c.pid_t) ?TraceeStop {
            var next = self.processes.first;
            while (next) |node| : (next = node.next) {
                const p: *Process = @alignCast(@fieldParentPtr("node", node));
                if (p.tracer != tracer or p.ptrace_stop == 0 or p.ptrace_stop_reported) continue;
                if (pid != -1 and p.pid != pid) continue;
                p.ptrace_stop_reported = true;
                return .{ .pid = p.pid, .status = (@as(i32, p.ptrace_stop) << 8) | 0x7f };
            }
            return null;
        }

        /// Does `tracer` trace a process that is still alive?  Caller holds
        /// `proctable_lock`.
        fn has_live_tracee_locked(self: *Self, tracer: *const Process) bool {
            var next = self.processes.first;
            while (next) |node| : (next = node.next) {
                const p: *Process = @alignCast(@fieldParentPtr("node", node));
                if (p.tracer == tracer and p.state != Process.State.Terminated) return true;
            }
            return false;
        }

        /// The tracer is going away: its tracees are let go and resume, as on
        /// Linux.  Caller holds `proctable_lock`.
        fn detach_tracees_locked(self: *Self, tracer: *const Process) void {
            var next = self.processes.first;
            while (next) |node| : (next = node.next) {
                const p: *Process = @alignCast(@fieldParentPtr("node", node));
                if (p.tracer != tracer) continue;
                ptrace_release(p);
            }
            next = self.terminate_list.first;
            while (next) |node| : (next = node.next) {
                const p: *Process = @alignCast(@fieldParentPtr("node", node));
                if (p.tracer == tracer) p.tracer = null;
            }
        }

        /// Untrace `tracee` and let it run.
        fn ptrace_release(tracee: *Process) void {
            tracee.tracer = null;
            tracee.ptrace_stop = 0;
            tracee.ptrace_stop_pending = 0;
            tracee.stop_request = 0;
            tracee.ptrace_stop_reported = false;
            tracee.reevaluate_state();
        }

        /// Ask `target` to stop with `sig`: at once when it is switched out in
        /// user code, otherwise at its next stop point
        /// (`Process.settle_ptrace_stop`, `syscall_return_ptrace_check`) -- and
        /// an interruptible wait it is in ends with EINTR to get it there.
        /// Caller holds `proctable_lock`.
        fn request_stop_locked(self: *Self, target: *Process, sig: u8) void {
            if (target.ptrace_stop != 0 or target.ptrace_stop_pending != 0) return;
            target.stop_request = sig;
            ptrace_stop_requests +%= 1;
            if (target.interruptible_wait and target.waiting_for != null) {
                target.waiting_for = null;
                target.reevaluate_state();
            }
            if (target.state != Process.State.Running and !target.resume_privileged and
                !self._scheduler.is_claimed_by_any_core(&target.node))
            {
                target.settle_ptrace_stop();
                target.reevaluate_state();
            }
        }

        /// Deliver `sig` to `target`.  There are no handlers: a tracee stops with
        /// it and its tracer decides (PTRACE_CONT with 0 drops it, with the signal
        /// lets it act); otherwise a signal the process ignores or catches is
        /// dropped, and any other ends it -- it is resumed at `_exit`, and its
        /// exit reports the signal.  Never to the root process or a kernel
        /// thread.  Caller holds `proctable_lock`.
        fn deliver_signal_locked(self: *Self, target: *Process, sig: u8) void {
            if (target.pid == 1 or target.privileged or target.state == Process.State.Terminated) return;
            if (target.tracer != null and sig != c.SIGKILL) {
                self.request_stop_locked(target, sig);
                return;
            }
            if (!target.signal_is_fatal(sig)) return;
            self.kill_tracee_locked(target, sig);
        }

        /// SIGINT for Ctrl-C goes to the console's foreground program: from the
        /// root shell down the chain of processes waiting in waitpid for one
        /// process, the one at the end.  A shell at its prompt is that end itself
        /// and gets nothing (it reads the console in raw mode, where ^C is just a
        /// byte anyway); a background job is on no such chain.  Caller holds
        /// `proctable_lock`.
        fn signal_foreground_locked(self: *Self, sig: u8) void {
            var p = self.get_process_for_pid_locked(1) orelse return;
            var depth: usize = 0;
            while (depth < 64) : (depth += 1) {
                if (!p.swap_eligible or p.swap_heir == 0) break;
                const next = self.get_process_for_pid_locked(p.swap_heir) orelse break;
                if (next.state == Process.State.Terminated) break;
                p = next;
            }
            if (p.pid == 1) return;
            self.deliver_signal_locked(p, sig);
        }

        /// kill(2) for another process: SIGKILL, and the signals whose default
        /// action ends a process, delivered as `deliver_signal_locked` says; 0
        /// only asks whether `pid` exists.  The stop/continue signals of job
        /// control are not there (EINVAL).
        pub fn send_signal(self: *Self, pid: c.pid_t, sig: c_int) !i32 {
            switch (sig) {
                0, c.SIGHUP, c.SIGINT, c.SIGQUIT, c.SIGKILL, c.SIGUSR1, c.SIGUSR2, c.SIGPIPE, c.SIGALRM, c.SIGTERM => {},
                else => return kernel.errno.ErrnoSet.InvalidArgument,
            }
            const flags = proctable_lock.lock_irqsave();
            defer proctable_lock.unlock_irqrestore(flags);
            const target = self.get_process_for_pid_locked(pid) orelse return kernel.errno.ErrnoSet.NoSuchProcess;
            if (target.state == Process.State.Terminated) return kernel.errno.ErrnoSet.NoSuchProcess;
            if (sig == 0) return 0;
            if (target.pid == 1 or target.privileged) return kernel.errno.ErrnoSet.NotPermitted;
            self.deliver_signal_locked(target, @intCast(sig));
            smp.kick_idle_core();
            return 0;
        }

        /// The tracee `pid` of the caller, which has to be stopped for every
        /// request but the ones that resume or stop it.  ESRCH otherwise, as on
        /// Linux.  Caller holds `proctable_lock`.
        fn tracee_locked(self: *Self, pid: c.pid_t, stopped: bool) !*Process {
            const tracee = self.get_process_for_pid_locked(pid) orelse return kernel.errno.ErrnoSet.NoSuchProcess;
            if (tracee.tracer != self.get_current_process()) return kernel.errno.ErrnoSet.NoSuchProcess;
            if (tracee.state == Process.State.Terminated) return kernel.errno.ErrnoSet.NoSuchProcess;
            if (stopped and tracee.ptrace_stop == 0) return kernel.errno.ErrnoSet.NoSuchProcess;
            return tracee;
        }

        /// PTRACE_TRACEME: the parent traces the caller.
        pub fn ptrace_traceme(self: *Self) !i32 {
            const current = self.get_current_process();
            const flags = proctable_lock.lock_irqsave();
            defer proctable_lock.unlock_irqrestore(flags);
            if (current.tracer != null) return kernel.errno.ErrnoSet.NotPermitted;
            current.tracer = current._parent orelse return kernel.errno.ErrnoSet.NotPermitted;
            return 0;
        }

        /// PTRACE_ATTACH: trace a descendant of the caller, and stop it.
        pub fn ptrace_attach(self: *Self, pid: c.pid_t) !i32 {
            const current = self.get_current_process();
            const flags = proctable_lock.lock_irqsave();
            defer proctable_lock.unlock_irqrestore(flags);
            const target = self.get_process_for_pid_locked(pid) orelse return kernel.errno.ErrnoSet.NoSuchProcess;
            if (target == current or !target.descends_from(current) or target.tracer != null or
                target.state == Process.State.Terminated or target.privileged)
                return kernel.errno.ErrnoSet.NotPermitted;
            target.tracer = current;
            self.request_stop_locked(target, c.SIGSTOP);
            return 0;
        }

        /// PTRACE_CONT, PTRACE_DETACH, PTRACE_KILL, PTRACE_INTERRUPT. A signal
        /// passed to CONT or DETACH kills the tracee with it: there are no
        /// signal handlers to deliver it to.
        pub fn ptrace_resume(self: *Self, request: c_int, pid: c.pid_t, signal: usize) !i32 {
            const flags = proctable_lock.lock_irqsave();
            defer proctable_lock.unlock_irqrestore(flags);
            const stopped = request == c.PTRACE_CONT or request == c.PTRACE_DETACH;
            const tracee = try self.tracee_locked(pid, stopped);
            if (signal > 127) return kernel.errno.ErrnoSet.InvalidArgument;
            switch (request) {
                c.PTRACE_INTERRUPT => self.request_stop_locked(tracee, c.SIGSTOP),
                c.PTRACE_KILL => self.kill_tracee_locked(tracee, c.SIGKILL),
                c.PTRACE_CONT, c.PTRACE_DETACH => {
                    if (signal != 0) {
                        self.kill_tracee_locked(tracee, @intCast(signal));
                        if (request == c.PTRACE_DETACH) tracee.tracer = null;
                    } else if (request == c.PTRACE_DETACH) {
                        ptrace_release(tracee);
                    } else {
                        tracee.ptrace_stop = 0;
                        tracee.reevaluate_state();
                    }
                },
                else => return kernel.errno.ErrnoSet.InputOutputError,
            }
            smp.kick_idle_core();
            return 0;
        }

        /// End a tracee with `signal`: a stopped one is resumed at `_exit`, a
        /// running one is stopped first and sent there from the stop
        /// (`Process.settle_ptrace_stop`).  Its exit reports the signal.
        fn kill_tracee_locked(self: *Self, tracee: *Process, signal: u8) void {
            tracee.kill_signal = signal;
            if (tracee.ptrace_stop != 0) {
                tracee.resume_at_exit();
                tracee.reevaluate_state();
            } else {
                self.request_stop_locked(tracee, signal);
            }
        }

        /// A word of a stopped tracee's memory: its own pages, or the read-only
        /// image (code and constants in flash) every process can read.
        pub fn ptrace_peek(self: *Self, pid: c.pid_t, address: usize) !u32 {
            const flags = proctable_lock.lock_irqsave();
            defer proctable_lock.unlock_irqrestore(flags);
            const tracee = try self.tracee_locked(pid, true);
            if (!self._process_memory_pool.owns_range(tracee.pid, address, 4) and
                !kernel.uaccess.access_ok(address, 4, .read)) return kernel.errno.ErrnoSet.InputOutputError;
            return std.mem.readInt(u32, @as(*const [4]u8, @ptrFromInt(address)), .little);
        }

        /// Write a word of a stopped tracee's memory: only its own pages -- code
        /// in flash cannot be written, which is why a traced process runs its
        /// executable from RAM.
        pub fn ptrace_poke(self: *Self, pid: c.pid_t, address: usize, word: u32) !void {
            const flags = proctable_lock.lock_irqsave();
            defer proctable_lock.unlock_irqrestore(flags);
            const tracee = try self.tracee_locked(pid, true);
            if (!self._process_memory_pool.owns_range(tracee.pid, address, 4)) return kernel.errno.ErrnoSet.InputOutputError;
            std.mem.writeInt(u32, @as(*[4]u8, @ptrFromInt(address)), word, .little);
            // It may be code: the tracee's next instruction fetch must see it.
            if (comptime builtin.cpu.arch.isThumb()) {
                asm volatile ("dsb" ::: .{ .memory = true });
                asm volatile ("isb");
            }
        }

        pub fn ptrace_get_registers(self: *Self, pid: c.pid_t) !arch.process.UserRegisters {
            const flags = proctable_lock.lock_irqsave();
            defer proctable_lock.unlock_irqrestore(flags);
            const tracee = try self.tracee_locked(pid, true);
            return tracee.user_registers() orelse kernel.errno.ErrnoSet.InputOutputError;
        }

        pub fn ptrace_set_registers(self: *Self, pid: c.pid_t, registers: *const arch.process.UserRegisters) !void {
            const flags = proctable_lock.lock_irqsave();
            defer proctable_lock.unlock_irqrestore(flags);
            const tracee = try self.tracee_locked(pid, true);
            if (!tracee.set_user_registers(registers)) return kernel.errno.ErrnoSet.InputOutputError;
        }

        pub fn ptrace_get_fp_registers(self: *Self, pid: c.pid_t) !arch.process.FpRegisters {
            const flags = proctable_lock.lock_irqsave();
            defer proctable_lock.unlock_irqrestore(flags);
            const tracee = try self.tracee_locked(pid, true);
            return tracee.fp_registers() orelse kernel.errno.ErrnoSet.InputOutputError;
        }

        pub fn ptrace_set_fp_registers(self: *Self, pid: c.pid_t, registers: *const arch.process.FpRegisters) !void {
            const flags = proctable_lock.lock_irqsave();
            defer proctable_lock.unlock_irqrestore(flags);
            const tracee = try self.tracee_locked(pid, true);
            if (!tracee.set_fp_registers(registers)) return kernel.errno.ErrnoSet.InputOutputError;
        }

        /// ProcessMemoryPool.swap_hook: an allocation by the running process
        /// found the pool full.  Write out processes waiting in waitpid for it
        /// or an ancestor of it (`Process.swap_heir`), the largest first, until
        /// about `bytes` are free; returns how much was.
        pub fn swap_out_waiting(self: *Self, bytes: usize) usize {
            // The swap file's I/O sleeps; an allocation that cannot wait for
            // it gets nothing (its caller holds a spinlock, or is the idle
            // process).
            if (preempt.preempt_disabled() or !kernel.memory.swap.active()) {
                log.err("swap: not for {d} bytes: preempt off {}, swap on {}", .{ bytes, preempt.preempt_disabled(), kernel.memory.swap.active() });
                return 0;
            }
            const io = kernel.memory.heap.ProcessMemoryPool.swap_io orelse return 0;
            const pool = self.get_process_memory_pool();
            const current = self.get_current_process();
            kernel.memory.swap.io_lock.lock();
            defer kernel.memory.swap.io_lock.unlock();
            var freed: usize = 0;
            var tried: usize = 0;
            while (freed < bytes and tried < 8) : (tried += 1) {
                const victim = self.claim_swap_victim(current) orelse {
                    if (tried == 0) self.log_swap_candidates(current);
                    break;
                };
                const out = pool.swap_out(victim.pid, victim.get_stack_bottom(), victim.swap_heir, io);
                log.info("swap: pid {d} out, {d} KiB, for pid {d}", .{ victim.pid, out / 1024, current.pid });
                if (!pool.is_swapped_out(victim.pid)) {
                    const flags = proctable_lock.lock_irqsave();
                    defer proctable_lock.unlock_irqrestore(flags);
                    victim.swapped = false;
                }
                freed += out;
            }
            return freed;
        }

        /// The largest process waiting in waitpid whose wait `current` or an
        /// ancestor of it ends, marked swapped: from here until its swap-in it
        /// goes no further than that, even woken.
        fn claim_swap_victim(self: *Self, current: *Process) ?*Process {
            const pool = self.get_process_memory_pool();
            var best: ?*Process = null;
            var best_pages: usize = 0;
            var candidates: [8]*Process = undefined;
            var count: usize = 0;
            {
                const flags = proctable_lock.lock_irqsave();
                defer proctable_lock.unlock_irqrestore(flags);
                var next = self.processes.first;
                while (next) |node| : (next = node.next) {
                    const p: *Process = @alignCast(@fieldParentPtr("node", node));
                    // Only a process that `current` is the heir of, or a
                    // descendant of the heir: the pages go to `current`.
                    if (p == current or !swappable(p) or !descends_from_locked(current, p.swap_heir)) continue;
                    if (count == candidates.len) break;
                    candidates[count] = p;
                    count += 1;
                }
            }
            // Sized outside the table lock: the pool's is a spinlock of its own.
            for (candidates[0..count]) |p| {
                const pages = pool.used_pages_for(p.pid);
                if (pages > best_pages) {
                    best = p;
                    best_pages = pages;
                }
            }
            const chosen = best orelse return null;
            const flags = proctable_lock.lock_irqsave();
            defer proctable_lock.unlock_irqrestore(flags);
            // Still waiting?  It may have been woken while it was being sized.
            if (!swappable(chosen)) return null;
            chosen.swapped = true;
            return chosen;
        }

        /// When `log_swap_candidates` last listed them. A process with nobody to
        /// swap for it -- not the heir of any waiting process -- finds the same
        /// nothing at every allocation on a full pool; once a second is enough
        /// on a console. Under the swap mutex.
        var swap_candidates_logged_us: u64 = 0;

        /// Why nothing could be swapped: every other process and what
        /// `swappable` looks at.
        fn log_swap_candidates(self: *Self, current: *Process) void {
            const now = hal.time.get_time_us();
            if (swap_candidates_logged_us != 0 and now -% swap_candidates_logged_us < 1_000_000) return;
            swap_candidates_logged_us = now;
            const Row = struct { pid: c.pid_t, eligible: bool, swapped: bool, blocked: bool, shared: bool, heir: c.pid_t, for_heir: bool };
            var rows: [12]Row = undefined;
            var count: usize = 0;
            {
                const flags = proctable_lock.lock_irqsave();
                defer proctable_lock.unlock_irqrestore(flags);
                var next = self.processes.first;
                while (next) |node| : (next = node.next) {
                    const p: *Process = @alignCast(@fieldParentPtr("node", node));
                    if (p == current) continue;
                    if (count == rows.len) break;
                    rows[count] = .{ .pid = p.pid, .eligible = p.swap_eligible, .swapped = p.swapped, .blocked = p.state == Process.State.Blocked, .shared = p._stack_shared_with_parent, .heir = p.swap_heir, .for_heir = descends_from_locked(current, p.swap_heir) };
                    count += 1;
                }
            }
            log.err("swap: nothing to swap for pid {d}", .{current.pid});
            // `heir`: whose exit ends its wait (0: several children could);
            // `ours`: whether the asking process is that one or below it.
            for (rows[0..count]) |r| log.err("  pid {d}: waiting {} swapped {} blocked {} vfork-stack {} heir {d} ours {}", .{ r.pid, r.eligible, r.swapped, r.blocked, r.shared, r.heir, r.for_heir });
        }

        fn swappable(p: *const Process) bool {
            const Pool = kernel.memory.heap.ProcessMemoryPool;
            return p.swap_eligible and Pool.tracks_pid(p.pid) and Pool.tracks_pid(p.swap_heir) and !p.swapped and p.state == Process.State.Blocked and !p._stack_shared_with_parent;
        }

        /// Whether `p` is the process `heir`, or one of its descendants. A
        /// process whose wait ends at `heir`'s exit may be swapped out for
        /// these and its pages given to them: they are gone by the time it
        /// comes back for them. Caller holds `proctable_lock`.
        fn descends_from_locked(p: *const Process, heir: c.pid_t) bool {
            if (heir <= 0) return false;
            var next: ?*const Process = p;
            var depth: usize = 0;
            while (next) |q| : (next = q._parent) {
                if (q.pid == heir) return true;
                depth += 1;
                if (depth > config.process.max_pid_value) return false;
            }
            return false;
        }

        /// Bring the calling process's memory back from swap, waiting until
        /// the pages it had are free again -- normally until the child it was
        /// waiting for is reaped, which this does itself rather than wait for
        /// the idle process.
        /// How long a process may wait for its own pages before the loader's caches
        /// are dropped for it, and before it is given up on.
        const swap_in_reclaim_after_ms = 2_000;
        const swap_in_give_up_after_ms = 5_000;
        /// However long its holders say they sleep, a process is not kept out longer.
        const swap_in_hard_limit_ms = 60_000;

        /// Read a process waiting in waitpid back in. False when it could not be:
        /// the process has been killed and the caller must return at once.
        ///
        /// A process comes back at the addresses it left, so a single page handed
        /// to something that outlives the wait keeps it out for good -- a build
        /// that simply stops, with both cores idle. That is the one outcome this
        /// refuses: after `swap_in_reclaim_after_ms` everything the kernel can
        /// drop is dropped, and after `swap_in_give_up_after_ms` the process is
        /// killed with the reason on the console, so its parent sees a failure
        /// instead of nothing. A holder that is merely asleep says so (its
        /// `sleeping_until_us`): the count starts again when it is due to wake,
        /// up to `swap_in_hard_limit_ms` in all, so a `sleep 15` in the way is
        /// waited for and a `sleep 100000` is not. The root shell cannot be killed and restarted
        /// (it is loaded once, never exec'd), so for pid 1 this is a panic.
        fn swap_in_current(self: *Self, current: *Process) bool {
            const io = kernel.memory.heap.ProcessMemoryPool.swap_io orelse return true;
            const pool = self.get_process_memory_pool();
            var waits: usize = 0;
            var total_ms: usize = 0;
            while (true) : ({
                waits += 1;
                total_ms += 1;
            }) {
                {
                    kernel.memory.swap.io_lock.lock();
                    defer kernel.memory.swap.io_lock.unlock();
                    const back = pool.swap_in(current.pid, io) catch |err| {
                        log.err("swap: pid {d} lost its memory: {s}", .{ current.pid, @errorName(err) });
                        break;
                    };
                    if (back) break;
                }
                self.reap_terminated();
                // After a second, then every five: who holds them. An error, not a
                // warning -- the boards log errors only.
                if (waits == 1000 or (waits > 1000 and waits % 5_000 == 0)) {
                    if (pool.swap_in_blocker(current.pid)) |b| {
                        log.err("swap: pid {d} waits for its pages: 0x{x} is in a {s} run of pid {d} (0x{x}, {d} KiB); {d} of its pages are taken", .{
                            current.pid, b.wanted, b.source, b.pid, b.address, b.len / 1024, b.pages_taken,
                        });
                    }
                }
                if (waits == swap_in_reclaim_after_ms) {
                    if (kernel.memory.heap.ProcessMemoryPool.reclaim_hook) |reclaim| {
                        var dropped: usize = 0;
                        while (true) {
                            const got = reclaim(std.math.maxInt(u32));
                            if (got == 0) break;
                            dropped += got;
                        }
                        if (dropped != 0) log.err("swap: dropped {d} KiB of caches for pid {d}", .{ dropped / 1024, current.pid });
                    }
                }
                if (waits >= swap_in_give_up_after_ms) {
                    if (total_ms < swap_in_hard_limit_ms) {
                        if (self.holder_asleep_for_ms(pool, current.pid)) |ms| {
                            log.err("swap: pid {d}: the holder of its pages sleeps for another {d} ms, waiting for it", .{ current.pid, ms });
                            // Count again from when it wakes.
                            waits = if (ms + 1000 >= swap_in_give_up_after_ms) 1001 else swap_in_give_up_after_ms - ms - 1000;
                            current.sleep_for_us(1000);
                            continue;
                        }
                    }
                    log.err("swap: pid {d} cannot have its memory back after {d} s -- killing it", .{ current.pid, total_ms / 1000 });
                    if (current.pid == 1) @panic("the root shell cannot be restored from swap");
                    // As `sys_kill`: the window `delete_process` closes.
                    preempt.preempt_disable();
                    self.delete_process(current.pid, 137);
                    return false;
                }
                current.sleep_for_us(1000);
            }
            const flags = proctable_lock.lock_irqsave();
            defer proctable_lock.unlock_irqrestore(flags);
            current.swapped = false;
            return true;
        }

        /// How much longer the process holding `pid`'s pages means to sleep, or null
        /// when it is not asleep (or is no process at all).
        fn holder_asleep_for_ms(self: *Self, pool: anytype, pid: c.pid_t) ?usize {
            const blocker = pool.swap_in_blocker(pid) orelse return null;
            if (blocker.pid <= 0) return null;
            const flags = proctable_lock.lock_irqsave();
            defer proctable_lock.unlock_irqrestore(flags);
            const holder = self.get_process_for_pid_locked(blocker.pid) orelse return null;
            const until = holder.sleeping_until_us;
            const now = hal.time.get_time_us();
            if (until <= now) return null;
            return @intCast(@min((until - now) / 1000, swap_in_hard_limit_ms));
        }

        /// The process running on this core. The slot needs no lock: `core[]`
        /// is per-CPU, written only by its own core's context switch, and a
        /// pointer-sized aligned load cannot tear.
        ///
        /// The *index* is the hazard. `coreid()` and the slot load are separate
        /// instructions, and a PendSV between them migrates the caller -- so the
        /// load reads the slot of the core it left, returning whatever process
        /// is running there now instead of the caller. Slow-path syscalls run in
        /// thread mode on PSP (`process_syscall_entry` exception-returns with
        /// 0xfffffffd), so every `get_current_process` under one is preemptible
        /// and migratable. The sleeping mutex is where this surfaces first,
        /// because it is the only caller that keeps the answer across a
        /// preemption point and compares it later: a torn read stores the wrong
        /// `owner`, and the panic lands on whichever check gets there first --
        /// "expected to be held by the caller here" or "released by a process
        /// that does not hold it". Every other caller is worse and quieter: a
        /// syscall handler that mis-reads this works on another process's fd
        /// table.
        ///
        /// Masking makes the pair atomic against the switch. Nothing is needed
        /// after it: a migration once the pointer is in hand is harmless,
        /// because the answer is the same process on either core. Same fix, and
        /// the same reason, as `locks.enter_rank`/`leave_rank`.
        ///
        /// Single-core builds fold the masking away -- with one schedulable core
        /// the index is a constant and there is nothing to tear.
        /// The process on this core, or null while boot has not scheduled one:
        /// the manager exists well before that, since `main` mounts in between.
        pub fn try_current_process(self: *const Self) ?*Process {
            const current = self.get_current_process();
            return if (current == no_process) null else current;
        }

        pub fn get_current_process(self: *const Self) *Process {
            if (comptime !kernel.sync.percpu.smp) return self.core[hal.cpu.coreid()];
            const flags = arch.sync.save_and_disable_interrupts();
            defer arch.sync.restore_interrupts(flags);
            return self.core[hal.cpu.coreid()];
        }

        // Synchronization
        // no data access
        pub fn initialize_context_switching(_: Self) void {
            process.initialize_context_switching();
        }

        pub fn is_empty(self: *Self) bool {
            const flags = proctable_lock.lock_irqsave();
            defer proctable_lock.unlock_irqrestore(flags);
            return self.processes.first == null;
        }
    };
}
pub const ProcessManager = ProcessManagerGenerator(Scheduler);

pub var instance: ProcessManager = undefined;

/// ProcessMemoryPool.swap_hook, set once swap is active.
pub fn swap_hook(bytes: usize) usize {
    return instance.swap_out_waiting(bytes);
}
var instance_initialized: bool = false;

pub fn initialize_process_manager(allocator: std.mem.Allocator) void {
    log.info("Process manager initialization...", .{});
    process.init();
    instance = ProcessManager.init(allocator);
    instance_initialized = true;
}

pub fn deinitialize_process_manager() void {
    instance.deinit();
    instance_initialized = false;
}

/// The pid running on `core`, or -1 if that core has not entered the scheduler.
/// For `/proc/cpus`. Reading another core's slot cannot tear, so the worst case
/// is the pid from either side of a switch -- which is what a sample means.
pub fn pid_on_core(core: usize) c.pid_t {
    if (!instance_initialized) return -1;
    if (core >= hal.cpu.number_of_cores()) return -1;
    if (!smp.core_schedules(core)) return -1;
    return instance.core[core].pid;
}

/// The pid of `core`'s idle process, or -1 before the idle processes exist, so a
/// reader can tell a busy core from a parked one.
pub fn idle_pid_on_core(core: usize) c.pid_t {
    if (!instance_initialized) return -1;
    if (core >= hal.cpu.number_of_cores()) return -1;
    const idle_process = instance.idle[core] orelse return -1;
    return idle_process.pid;
}

/// Whether the global `instance` has been initialized. Code that reads global
/// process/memory-pool state from contexts that may run before the process
/// manager exists (e.g. /proc files constructed during early filesystem setup,
/// or unit tests that don't spin up the manager) must guard on this — `instance`
/// is `undefined` until initialize_process_manager runs.
pub fn is_initialized() bool {
    return instance_initialized;
}

/// Adopt the process this core claimed in `schedule_next`, and return the stack
/// pointer the assembly should resume from. Runs after
/// `arch_store_registers_on_stack`, which is what makes the release inside
/// `update_current` safe. The lock is retaken for that release: the other core
/// may be scanning the table at this instant.
pub export fn process_set_next_task() *const u8 {
    // This core's first invocation is from switch_to_the_first_task; from here
    // on PendSV may drive context switches on it. Per-core, because a secondary
    // core reaches its first switch long after core 0 reached its own.
    smp.mark_core_entered_scheduler();
    if (instance._scheduler.get_next()) |task| {
        {
            const flags = proctable_lock.lock_irqsave();
            defer proctable_lock.unlock_irqrestore(flags);
            instance._scheduler.update_current();
        }
        instance.core[hal.cpu.coreid()] = task;
        smp.note_context_switch();
        // Publish whether this core now has anything to do, so the other core
        // knows whether ringing its doorbell is worth an interrupt. Here rather
        // than in the idle body, which is switched away from without running
        // again and so could never clear its own flag.
        if (instance.idle[hal.cpu.coreid()]) |idle_process| {
            if (task == idle_process) smp.mark_core_idle() else smp.mark_core_busy();
        }
        ctx_trace(.load, task.pid, @intFromPtr(task.stack_pointer()), @intFromPtr(task.get_stack_bottom()));
        return task.stack_pointer();
    }
    @panic("Context switch called without tasks available");
}

/// Take a secondary core into the scheduler. Never returns. The mirror of
/// `spawn.root_process` for a core with no root process: it claims this core's
/// idle process and performs the same first switch, after which PendSV drives
/// the core like any other. `switch_to_the_first_task` ends in `bx r0` from
/// thread mode, which is why the idle frame has to be root-shaped.
pub fn enter_scheduler_on_secondary_core() noreturn {
    // Interrupts off across the whole first switch, re-enabled by
    // `idle_process_entry`. `process_set_next_task` marks this core as
    // scheduling part-way through `switch_to_the_first_task`, before PSP is set
    // and before the CONTROL write: a SysTick in that window would have PendSV
    // store this core's context through an unset PSP. Core 0 is safe only
    // because its first switch happens when nothing else is runnable.
    arch.disable_interrupts();

    {
        // `lock_irqsave` saves the already-masked state and restores it, so
        // interrupts stay off across this.
        const flags = proctable_lock.lock_irqsave();
        defer proctable_lock.unlock_irqrestore(flags);
        const idle_process = instance.idle[hal.cpu.coreid()] orelse
            @panic("secondary core entered the scheduler with no idle process");
        _ = instance._scheduler.claim(&idle_process.node);
    }

    switch_to_the_first_task(if (config.cpu.use_fpu) 1 else 0);
    unreachable;
}

export fn get_stack_bottom() *const u8 {
    return instance.core[hal.cpu.coreid()].get_stack_bottom();
}

// Read directly from `core` without locking: this is called from the context
// switch (handler mode) where taking the context-switch lock would be unsafe.
// Returns 1 for a privileged process, 0 for an unprivileged one; the assembly
// switch path uses it to set CONTROL.nPRIV for the resumed thread.
//
// When kernel MPU protection is disabled, every scheduled process runs
// unprivileged (the historical behaviour), so this always reports unprivileged
// and the privilege distinction has no effect.
const mpu_kernel_protection = if (@hasDecl(config.process, "use_mpu_kernel_protection"))
    config.process.use_mpu_kernel_protection
else
    false;

export fn process_current_is_privileged() usize {
    if (!mpu_kernel_protection) {
        return 0;
    }
    return if (instance.core[hal.cpu.coreid()].is_privileged()) 1 else 0;
}

// Privilege to restore when the PendSV switch path RESUMES a stored context —
// the live CONTROL.nPRIV captured at store time (update_stack_pointer), not the
// static per-process flag. A process preempted inside the privileged
// thread-mode phase of a syscall must come back privileged, or its next kernel
// access (e.g. the UART STATE register in sys_read's polling loop) HardFaults
// with a MemManage DACCVIOL and the process is silently killed.
export fn process_resume_is_privileged() usize {
    if (!mpu_kernel_protection) {
        return 0;
    }
    return if (instance.core[hal.cpu.coreid()].resume_privileged) 1 else 0;
}

// Read directly from `core` without locking: this is called from the HardFault
// handler where the system is already wedged and taking the context-switch lock
// would be unsafe.
// ── Context-switch event ring ────────────────────────────────────────────────
// Diagnostic aid for the intermittent user-stack corruption (mibench_dijkstra /
// 20090113-1): the last N scheduler events, dumped by the HardFault handler so
// a crash shows what the switch machinery did just before it. Store events
// carry the PSP the outgoing context was written below; load events carry the
// incoming SP and its stack bottom; reap events carry the freed stack range.
// One ring per core: both cores call `ctx_trace` from `update_stack_pointer` on
// every switch, and a shared ring would interleave and race its counter.
// `vrestore` records a vfork stack restore: `a` is the address it copied to,
// `b` the word left at +36 -- what `process_vfork_back_here` pops into `pc`.
// Ring rather than a log line, so it costs one store and cannot shift the
// timing of the window it is measuring.
const CtxEventKind = enum(u8) { store, load, reap, vrestore };

const CtxEvent = struct {
    seq: u32 = 0,
    kind: CtxEventKind = .store,
    pid: c.pid_t = 0,
    a: usize = 0,
    b: usize = 0,
};

const CtxRing = struct {
    events: [8]CtxEvent = @splat(.{}),
    seq: u32 = 0,
};

var ctx_rings: kernel.sync.PerCpu(CtxRing) = .init(.{});

/// The parent a hand-off is switching to, handed from the Zig side to
/// `arch_restore_vfork_back_stack` across the assembly that has no room for
/// another argument. Per-core, and written with interrupts already masked, so
/// the restore names the same process the hand-off decided on rather than
/// re-deriving it from `core[coreid()]` after the scheduler may have moved on.
var vfork_restore_target: kernel.sync.PerCpu(?*Process) = .init(null);

fn ctx_trace(kind: CtxEventKind, pid: c.pid_t, a: usize, b: usize) void {
    const ring = ctx_rings.current();
    ring.seq +%= 1;
    ring.events[ring.seq % ring.events.len] = .{ .seq = ring.seq, .kind = kind, .pid = pid, .a = a, .b = b };
}

/// True when the parent may be resumed through `process_vfork_back_here`.
///
/// That entry is `pop {r4-r12, pc}` off `ctx.sp`, so it is only safe when the
/// frames there are the parent's own: either still live (the child was released
/// below them, `saved == false`) or about to be copied back. When `saved` says a
/// copy was made and nothing is left to copy, the frames belong to the child and
/// popping them branches somewhere arbitrary -- refuse instead.
///
/// The report distinguishes a frame that was already bad when saved from one
/// clobbered after the restore. Silent on the healthy path.
fn vfork_handoff_ok(site: []const u8, child_pid: c.pid_t, parent: anytype, ctx: anytype) bool {
    if (!ctx.saved) return true;

    const save = parent.vfork_save_state();
    if (save.base == ctx.sp and save.len >= 40) {
        if (save.resume_pc) |pc| {
            if (pc != 0) return true;
        }
    }
    log.err("vfork handoff[{s}]: refusing -- child={d} parent={d} ctx.sp=0x{X} base=0x{X} len={d} top=0x{X} resume_pc=0x{X}", .{
        site,      child_pid, parent.pid, ctx.sp,
        save.base, save.len,  save.top,   save.resume_pc orelse 0,
    });
    return false;
}

/// What a vfork child owes its parent when it stops needing the shared stack.
/// Three outcomes rather than an optional, because "no hand-off" splits into two
/// cases the caller has to treat differently: `.none` is an ordinary `exec` with
/// no parent parked behind it, while `.refused` leaves a parent that must never
/// be handed to the scheduler.
const VForkHandoff = union(enum) {
    /// Not a vfork child, or its context was already taken.
    none,
    /// A vfork child whose parent can no longer be resumed. Already parked by
    /// `take_vfork_handoff`; the caller's only duty is not to claim it.
    refused,
    take: struct {
        parent: *Process,
        sp: usize,
        lr: usize,
    },
};

/// Blocker token for a vfork parent that lost its resume path. Its address is
/// the whole value: `block_on` stores it and only a `wake_from` naming the same
/// address clears it, which nothing does.
var vfork_unresumable: u8 = 0;

/// Decide whether `child` may hand its core back to the parent it vforked from,
/// and take the context when it may.
///
/// Nothing here changes what the scheduler can pick, so the caller can honour a
/// refusal by simply doing nothing. That is the point of separating it: both
/// hand-off sites used to claim the parent first and validate second, and a
/// refusal then left it claimed, unblocked and never resumed -- the scheduler
/// would enter it at its stored context, which for a vfork parent is the one
/// position it must not be entered at.
///
/// Call with `proctable_lock` held. Taking the context is what makes a hand-off
/// happen at most once: `exec` and `exit` both reach for it, and a second one
/// would resume the parent by popping frames the child has since run over.
fn take_vfork_handoff(site: []const u8, child: *Process) VForkHandoff {
    const ctx = child._vfork_context orelse return .none;
    const parent = child._parent orelse {
        // `set_vfork_back_point` records a context even when it cannot find a
        // parent, so this is reachable -- which is why the two call sites no
        // longer unwrap `_parent` themselves.
        log.err("vfork handoff[{s}]: pid={d} carries a vfork context with no parent", .{ site, child.pid });
        child._vfork_context = null;
        return .none;
    };
    child._vfork_context = null;
    if (vfork_handoff_ok(site, child.pid, parent, ctx)) {
        return .{ .take = .{ .parent = parent, .sp = ctx.sp, .lr = ctx.lr } };
    }

    // The hand-off *is* this parent's resume path. `process_vfork_child`
    // suspended it in place rather than through PendSV, so its stored context
    // still names wherever it was last switched out -- a position the child has
    // since run over. With the saved frames gone there is nothing left to enter
    // it at, and the one thing that must not happen is for it to become
    // schedulable: `unblock_parent` on the exiting child would otherwise publish
    // it `Ready` and the next core to scan would resume it into that.
    //
    // So park it out of reach instead. `reevaluate_state` keeps any process with
    // a `waiting_for` Blocked, and only a `wake_from` naming this exact token
    // clears it. The process is lost either way; this makes it a stuck process
    // instead of a wild branch, and keeps its children's `_parent` valid.
    parent.block_on(&vfork_unresumable);
    log.err("vfork handoff[{s}]: parked pid={d} -- no resume path left after child={d}", .{ site, parent.pid, child.pid });
    return .refused;
}

// Called from the HardFault handler; oldest first, and every core's, because the
// interesting history is often the other core's. log.err so it is visible in the
// normal smoke configuration, where log_info is off.
export fn dump_ctx_ring() void {
    for (0..kernel.sync.percpu.core_count) |core| {
        const ring = ctx_rings.of(core);
        log.err("context-switch ring core {d} (oldest first, seq={d}):", .{ core, ring.seq });
        var i: usize = 1;
        while (i <= ring.events.len) : (i += 1) {
            const e = ring.events[(ring.seq +% i) % ring.events.len];
            if (e.seq == 0) continue;
            log.err("  [{d}] {s} pid={d} a=0x{X:0>8} b=0x{X:0>8}", .{ e.seq, @tagName(e.kind), e.pid, e.a, e.b });
        }
    }
}

export fn get_current_pid() c.pid_t {
    return instance.core[hal.cpu.coreid()].pid;
}

/// For `/proc/faultstat`. Updated at HardFault priority on either core, and only
/// ever read as a diagnostic, so a lost increment does not matter.
pub var fault_kills: u32 = 0;
pub var fault_kills_holding_locks: u32 = 0;

/// The current process is being killed by a fault and will resume at `_exit`,
/// possibly from the middle of a syscall, since syscalls run on its stack. Drop
/// what that syscall held so `_exit` can run and nobody else waits on it forever.
/// Returns false when this is not survivable. Called from HardFault with this
/// core's spinlocks already ruled out by interrupts being unmasked.
export fn abandon_faulting_thread() bool {
    if (comptime sync_locks.checked) {
        if (sync_locks.held_spin_ranks() != 0) return false;
    }
    const current = instance.core[hal.cpu.coreid()];
    // The exit runs from a fresh frame on an empty stack, so a second fault means
    // exit itself cannot finish. Restarting it would only repeat that, forever.
    if (current._fault_kills != 0) return false;
    current._fault_kills = 1;
    fault_kills +%= 1;

    stdout.console_forget_dead_holder();
    if (current._held_mutexes != null) {
        fault_kills_holding_locks +%= 1;
        log.err("pid {d} killed holding sleeping locks (ranks 0x{x}): what they protect may be half updated", .{
            current.pid, sync_locks.held_ranks(),
        });
    }
    sync_mutex.release_held_by(current);
    preempt.forget_nesting();
    return true;
}

/// Ctrl-C presses on the console not delivered yet: the receive interrupt counts
/// them (`note_console_interrupt`), `schedule_next` delivers SIGINT.
var console_interrupts: std.atomic.Value(u32) = .init(0);

/// The console's interrupt character arrived (ISIG on): from the UART's receive
/// path, interrupt context, so only a counter -- the next scheduler pass sends
/// the signal, and kicks that pass off now rather than at the next tick.
pub fn note_console_interrupt() void {
    _ = console_interrupts.fetchAdd(1, .acq_rel);
    hal.irq.trigger(.pendsv);
}

/// PTRACE_ATTACH/INTERRUPT/KILL requests not taken yet, system wide: a hint that
/// lets the syscall return path skip `syscall_return_ptrace_check` almost always.
/// Only ever grows; a stale nonzero costs one function call per syscall.
pub var ptrace_stop_requests: u32 = 0;

/// The fault handler: the process running on this core faulted in user code
/// (CFSR/HFSR as the fault left them, pc the faulting instruction).  A traced
/// one stops with the matching signal instead of being killed -- the context
/// switch asked for here stores its registers, the faulting pc among them, and
/// `Process.settle_ptrace_stop` then shows the stop to the tracer.  Returns
/// false for an untraced process, which the caller kills as before.
export fn ptrace_trap(cfsr: u32, hfsr: u32, pc: u32) bool {
    const current = instance.core[hal.cpu.coreid()];
    if (current.tracer == null or current.privileged) return false;
    const signal = fault_signal(cfsr, hfsr, pc);
    const flags = proctable_lock.lock_irqsave();
    defer proctable_lock.unlock_irqrestore(flags);
    if (current.tracer == null) return false;
    current.ptrace_stop_pending = signal;
    current.reevaluate_state();
    hal.irq.trigger(.pendsv);
    return true;
}

/// The signal a fault is reported to a tracer with.  UNDEFINSTR at the
/// breakpoint instruction (UDF #1) is SIGTRAP; any other undefined or invalid
/// instruction SIGILL.
fn fault_signal(cfsr: u32, hfsr: u32, pc: u32) u8 {
    const undefined_instruction: u32 = 1 << 16;
    const invalid_state: u32 = (1 << 17) | (1 << 18) | (1 << 19); // INVSTATE, INVPC, NOCP
    const unaligned: u32 = 1 << 24;
    const divide_by_zero: u32 = 1 << 25;
    const debug_event: u32 = 1 << 31; // HFSR.DEBUGEVT: a BKPT with no debugger
    if (cfsr & undefined_instruction != 0) {
        const at = pc & ~@as(u32, 1);
        if (kernel.uaccess.access_ok(at, 2, .read) and
            std.mem.readInt(u16, @as(*const [2]u8, @ptrFromInt(at)), .little) == breakpoint_instruction)
            return c.SIGTRAP;
        return c.SIGILL;
    }
    if (cfsr & invalid_state != 0) return c.SIGILL;
    if (cfsr & divide_by_zero != 0) return c.SIGFPE;
    if (cfsr & unaligned != 0) return c.SIGBUS;
    if (cfsr & 0xFF != 0) return c.SIGSEGV; // MemManage
    if (cfsr & 0xFF00 != 0) return c.SIGBUS; // BusFault
    if (hfsr & debug_event != 0) return c.SIGTRAP;
    return c.SIGSEGV;
}

/// UDF #1, the breakpoint a debugger plants (libc YASOS_PTRACE_BREAKPOINT).
const breakpoint_instruction: u16 = 0xde01;

/// The syscall return path, on its way back to user code with the process's
/// own frame on its stack: where a stop asked of a process inside a system
/// call is taken (see `Process.settle_ptrace_stop` for why not earlier).
export fn syscall_return_ptrace_check() void {
    if (ptrace_stop_requests == 0) return;
    const current = instance.core[hal.cpu.coreid()];
    if (current.stop_request == 0 or current.privileged) return;
    const flags = proctable_lock.lock_irqsave();
    defer proctable_lock.unlock_irqrestore(flags);
    if (current.stop_request == 0) return;
    current.ptrace_stop_pending = current.stop_request;
    current.stop_request = 0;
    current.reevaluate_state();
    hal.irq.trigger(.pendsv);
}

export fn get_stack_top() *const u8 {
    return instance.core[hal.cpu.coreid()].get_stack_top();
}

/// The highest address the current process may put a fresh stack frame at: its
/// stack top, except for a vfork child, whose stack is its parent's. Everything
/// above the parent's `vfork()` call site is the parent's live frames. The fault
/// handler builds its `_exit` frame here so a child killed mid-flight unwinds
/// inside its own half instead of over the parent's suspended frames.
export fn get_exit_frame_ceiling() *const u8 {
    const current = instance.core[hal.cpu.coreid()];
    if (current.has_stack_shared_with_parent()) {
        if (current._parent) |parent| {
            if (parent.vfork_stack_ceiling()) |ceiling| return @ptrFromInt(ceiling);
        }
    }
    return current.get_stack_top();
}

export fn update_stack_pointer(ptr: *u8, uses_fpu: u32) void {
    _ = uses_fpu;
    const current = instance.core[hal.cpu.coreid()];
    // Capture the interrupted thread's live privilege (CONTROL.nPRIV) alongside
    // its stored context. This runs in the PendSV handler; exception entry does
    // not modify CONTROL, so bit 0 still reflects the preempted thread. See
    // process_resume_is_privileged() for why the static flag is not enough.
    if (comptime builtin.cpu.arch.isThumb()) {
        var control: u32 = undefined;
        asm volatile ("mrs %[ctl], control"
            : [ctl] "=r" (control),
        );
        current.resume_privileged = (control & 1) == 0;
    }
    ctx_trace(.store, current.pid, @intFromPtr(ptr), @intFromPtr(current.get_stack_top()));
    current.set_stack_pointer(ptr);
}

/// Returns 1 when the parent's stack was saved and the child may be released on
/// its caller's stack pointer, 0 when it must be left below the parent's
/// suspended frames instead.
export fn arch_store_vfork_back_point(back_point: usize, stack_pointer: usize) u32 {
    preempt.preempt_disable();
    const saved = instance.set_vfork_back_point(back_point, stack_pointer);
    preempt.preempt_enable();
    if (!saved) {
        log.err("vfork: could not save the parent's stack; the child keeps a stale frame", .{});
    }
    return @intFromBool(saved);
}

/// Called from `context_switch.S` once it has switched to the resuming parent's
/// stack position. See `ProcessManager.restore_vfork_back_stack`.
export fn arch_restore_vfork_back_stack() void {
    instance.restore_vfork_back_stack();
}

/// Called from `context_switch.S` to close a window opened in `vfork` or
/// `prepare_exec`, both of which hand off through assembly that never returns
/// normally and so cannot use `defer`.
export fn process_unblock_context_switch() void {
    preempt.preempt_enable();
}

const StubScheduler = @import("scheduler/stub.zig").StubScheduler;

test "ProcessManager.ShouldInitializeGlobalInstance" {
    initialize_process_manager(std.testing.allocator);
    defer deinitialize_process_manager();

    try std.testing.expect(instance.is_empty());
    try std.testing.expectEqual(.ReturnToMain, instance.schedule_next());
}

test "ProcessManager.ShouldReactCorrectlyWhenIsEmpty" {
    var sut = ProcessManagerGenerator(StubScheduler).init(std.testing.allocator);
    defer sut.deinit();

    try std.testing.expect(sut.is_empty());
    try std.testing.expectEqual(.ReturnToMain, sut.schedule_next());
    try std.testing.expectEqual(1, sut.get_next_pid().?);
    try std.testing.expectEqual(null, sut.get_process_for_pid(1));
    try std.testing.expectEqual(config.process.max_pid_value - 1, sut.get_pidmap().count());
}

test "ProcessManager.PidIsNotReusedWhileItsExitIsUncollected" {
    var sut = ProcessManagerGenerator(StubScheduler).init(std.testing.allocator);
    defer sut.deinit();

    const child = sut.get_next_pid().?;
    sut.hold_pid(child); // the child exited: its record waits for the parent
    sut.release_pid(child); // ... and the child itself has been reaped
    const next = sut.get_next_pid().?;
    try std.testing.expect(next != child);
    sut.release_pid(child); // the parent collected it: now it is free
    try std.testing.expectEqual(child, sut.get_next_pid().?);
    sut.release_pid(next);
}

fn test_entry() void {}

test "ProcessManager.ExitingParentLeavesNoPointerInItsChildren" {
    var sut = ProcessManagerGenerator(StubScheduler).init(std.testing.allocator);
    defer sut.deinit();

    const arg = "argument";
    try sut.create_process(4096, &test_entry, @ptrCast(&arg), "/test");
    try sut.create_process(4096, &test_entry, @ptrCast(&arg), "/test");
    const parent = sut.get_process_for_pid(1).?;
    const child = sut.get_process_for_pid(2).?;
    child._parent = parent; // a background job of the shell at pid 1

    // The shell exits first; the job's own exit must not reach back into it.
    sut.orphan_children_locked(parent);
    try std.testing.expectEqual(null, child._parent);
}

test "ProcessManager.ShouldCreateProcesses" {
    var sut = ProcessManagerGenerator(StubScheduler).init(std.testing.allocator);
    defer sut.deinit();

    try std.testing.expect(sut.is_empty());
    try std.testing.expectEqual(.ReturnToMain, sut.schedule_next());

    const arg = "argument";
    try sut.create_process(4096, &test_entry, @ptrCast(&arg), "/test");
}

test "ProcessManager.ShouldUseRuntimeDefaultStackSizeWhenRequestedStackIsZero" {
    var sut = ProcessManagerGenerator(StubScheduler).init(std.testing.allocator);
    defer sut.deinit();

    sut.set_default_stack_size(32 * 1024);

    const arg = "argument";
    try sut.create_process(0, &test_entry, @ptrCast(&arg), "/test");

    const proc = sut.get_process_for_pid(1).?;
    const stack_limit = try proc.get_resource_limit(c.RLIMIT_STACK);
    try std.testing.expectEqual(@as(c.rlim_t, 32 * 1024), stack_limit.rlim_cur);
    // rlim_max is the hard ceiling (config max_stack_size); lowering the default
    // stack size only changes the soft limit (rlim_cur), never the hard max.
    try std.testing.expectEqual(@as(c.rlim_t, config.process.max_stack_size), stack_limit.rlim_max);
}

test "ProcessManager.ShouldApplyCachedDefaultLimitsToNewProcesses" {
    var sut = ProcessManagerGenerator(StubScheduler).init(std.testing.allocator);
    defer sut.deinit();

    try sut.get_runtime_configuration().set_default_resource_limit(c.RLIMIT_NOFILE, .{
        .rlim_cur = 64,
        .rlim_max = 128,
    });

    const arg = "argument";
    try sut.create_process(0, &test_entry, @ptrCast(&arg), "/test");

    const proc = sut.get_process_for_pid(1).?;
    const nofile_limit = try proc.get_resource_limit(c.RLIMIT_NOFILE);
    try std.testing.expectEqual(@as(c.rlim_t, 64), nofile_limit.rlim_cur);
    try std.testing.expectEqual(@as(c.rlim_t, 128), nofile_limit.rlim_max);
}

test "ProcessManager.ShouldRejectProcessCreationWhenNoPIDsAvailable" {
    initialize_process_manager(std.testing.allocator);
    var sut = &instance;
    defer deinitialize_process_manager();

    try std.testing.expect(sut.is_empty());
    try std.testing.expectEqual(.ReturnToMain, sut.schedule_next());

    const arg = "argument";

    for (0..config.process.max_pid_value) |i| {
        const path = try std.fmt.allocPrint(std.testing.allocator, "/proc/{d}", .{i});
        defer std.testing.allocator.free(path);
        try sut.create_process(4096, &test_entry, @ptrCast(&arg), path);
    }

    for (1..config.process.max_pid_value + 1) |i| {
        const path = try std.fmt.allocPrint(std.testing.allocator, "/proc/{d}", .{i - 1});
        defer std.testing.allocator.free(path);
        const proc = sut.get_process_for_pid(@intCast(i));
        try std.testing.expect(proc != null);
        try std.testing.expectEqualStrings(path, proc.?.get_current_directory());
    }

    try std.testing.expectError(kernel.errno.ErrnoSet.TryAgain, sut.create_process(4096, &test_entry, @ptrCast(&arg), "/test"));
    try std.testing.expectEqual(null, sut.get_next_pid());
    var pid: c.pid_t = 0;
    var sp: usize = 0;
    var lr: usize = 0;
    var vfork_context = c.vfork_context{
        .pid = &pid,
        .sp = &sp,
        .lr = &lr,
        .is_fpu_used = 0,
    };
    try std.testing.expectEqual(.StoreAndSwitch, sut.schedule_next());
    _ = process_set_next_task();
    try std.testing.expectError(kernel.errno.ErrnoSet.TryAgain, sut.vfork(&vfork_context));
}

test "ProcessManager.ShouldScheduleProcesses" {
    initialize_process_manager(std.testing.allocator);
    kernel.dynamic_loader.init(std.testing.allocator, std.testing.allocator);
    defer kernel.dynamic_loader.deinit();
    defer deinitialize_process_manager();
    var sut = &instance;

    try std.testing.expect(sut.is_empty());
    try std.testing.expectEqual(.ReturnToMain, sut.schedule_next());

    const arg = "argument";
    inline for (0..3) |i| {
        const path = std.fmt.comptimePrint("/proc/{d}", .{i});
        try sut.create_process(4096, &test_entry, @ptrCast(&arg), path);
    }

    inline for (1..4) |i| {
        const path = std.fmt.comptimePrint("/proc/{d}", .{i - 1});
        const proc = sut.get_process_for_pid(i);
        try std.testing.expect(proc != null);
        try std.testing.expectEqualStrings(path, proc.?.get_current_directory());
    }

    for (1..4) |i| {
        try std.testing.expectEqual(.StoreAndSwitch, sut.schedule_next());
        _ = process_set_next_task();
        try std.testing.expectEqual(@as(c_int, @intCast(i)), sut.get_current_process().pid);
    }
    try std.testing.expectEqual(.StoreAndSwitch, sut.schedule_next());
    _ = process_set_next_task();
    try std.testing.expectEqual(1, sut.get_current_process().pid);

    try std.testing.expectEqual(.StoreAndSwitch, sut.schedule_next());
    _ = process_set_next_task();
    try std.testing.expectEqual(2, sut.get_current_process().pid);

    // `delete_process` closes a preemption window it does not open: `sys_exit`
    // and `sys_kill` are its only real callers and both open one.
    preempt.preempt_disable();
    sut.delete_process(2, 0);

    for (1..4) |i| {
        if (i == 2) continue;
        try std.testing.expectEqual(.StoreAndSwitch, sut.schedule_next());
        _ = process_set_next_task();
        try std.testing.expectEqual(@as(c_int, @intCast(i)), sut.get_current_process().pid);
    }
}

test "ProcessManager.ShouldForkProcess" {
    kernel.dynamic_loader.init(std.testing.allocator, std.testing.allocator);
    // defer kernel.dynamic_loader.deinit();
    initialize_process_manager(std.testing.allocator);
    defer deinitialize_process_manager();
    var sut = &instance;

    try std.testing.expect(sut.is_empty());
    try std.testing.expectEqual(.ReturnToMain, sut.schedule_next());

    const arg = "argument";
    inline for (0..3) |i| {
        const path = std.fmt.comptimePrint("/proc/{d}", .{i});
        try sut.create_process(4096, &test_entry, @ptrCast(&arg), path);
    }

    var pid: c.pid_t = 0;
    var lr: usize = 1234;
    var r9: usize = 5678;
    var sp: usize = 91011;
    var vfork_context = c.vfork_context{
        .pid = &pid,
        .lr = &lr,
        .r9 = &r9,
        .sp = &sp,
    };

    try std.testing.expectEqual(.StoreAndSwitch, sut.schedule_next());
    _ = process_set_next_task();
    try std.testing.expectEqual(1, sut.get_current_process().pid);

    var child = sut.get_process_for_pid(4);
    try std.testing.expect(child == null);

    const parent = sut.get_current_process();
    try std.testing.expectEqual(0, try sut.vfork(&vfork_context));
    try std.testing.expectEqual(4, pid);

    // new process was created with new pid
    child = sut.get_process_for_pid(4);
    try std.testing.expect(child != null);

    try std.testing.expect(parent._blocked_by.first != null);
    const blocked_data: *const Process.BlockedByProcess = @fieldParentPtr("node", parent._blocked_by.first.?);
    try std.testing.expect(blocked_data.waiting_for == child.?);

    try std.testing.expect(child.?._blocks.first != null);
    const block_data: *const Process.BlockedProcessAction = @fieldParentPtr("node", child.?._blocks.first.?);
    try std.testing.expect(block_data.blocked == parent);

    // Create argv - NULL-terminated array of C string pointers (clone_exec_args
    // counts entries until the NULL sentinel, mirroring userspace argv).
    var args_storage = [_]?[*:0]const u8{
        "arg0",
        "arg1",
        null,
    };
    const argv: [*c][*c]u8 = @ptrCast(@constCast(&args_storage));

    // Create envp - NULL-terminated array of environment variable pointers
    var envp_storage = [_]?[*:0]const u8{
        "ENV0=VALUE0",
        "ENV1=VALUE1",
        null,
    };
    const envp: [*c][*c]u8 = @ptrCast(@constCast(&envp_storage));

    const FileSystemMock = @import("fs/tests/filesystem_mock.zig").FileSystemMock;
    const FileMock = @import("fs/tests/file_mock.zig").FileMock;
    const interface = @import("interface");
    kernel.fs.vfs_init(std.testing.allocator);
    defer kernel.fs.vfs_deinit();
    const fs_mock = try FileSystemMock.create(std.testing.allocator);
    const fs = fs_mock.get_interface();
    kernel.dynamic_loader.init(std.testing.allocator, std.testing.allocator);
    defer kernel.dynamic_loader.deinit();

    const IoctlCallback = struct {
        pub fn call(ctx: ?*const anyopaque, args: @Tuple(&[_]type{ i32, ?*anyopaque })) !i32 {
            const cmd = args[0];
            try std.testing.expectEqual(cmd, @as(i32, @backingInt(kernel.fs.IoctlCommonCommands.GetMemoryMappingStatus)));

            const a = args[1];
            var attr: *kernel.fs.FileMemoryMapAttributes = @ptrCast(@alignCast(a.?));
            attr.is_memory_mapped = true;
            attr.mapped_address_r = ctx.?;
            return 0;
        }
    };

    var data: i32 = 10;
    const filemock = try FileMock.create(std.testing.allocator);
    _ = filemock.expectCall("size").willReturn(@as(u64, 512));
    _ = filemock.expectCall("ioctl")
        .invoke(&IoctlCallback.call, &data)
        .willReturn(@as(i32, 0));

    const file = filemock.get_interface();
    _ = fs_mock.expectCall("get")
        .withArgs(.{ "test", interface.mock.any{} })
        .willReturn(kernel.fs.Node.create_file(file));

    try kernel.fs.get_vfs().mount_filesystem("/", fs);
    _ = sut.schedule_next();
    _ = process_set_next_task();
    _ = sut.schedule_next();
    _ = process_set_next_task();
    _ = sut.schedule_next();
    _ = process_set_next_task();

    _ = try sut.prepare_exec("/test", argv, envp, null, null, null, 0);

    const p = sut.get_process_for_pid(4).?;
    p.unblock_parent();
}

test "ProcessManager.ExecStackLimitReplacesTheLastImagesHintButKeepsAnExplicitLimit" {
    const default_stack: u32 = 32 * 1024;
    const unlimited: c.rlim_t = c.RLIM_INFINITY;
    // Default limit: the image's hint applies, or the default stays.
    const at_default: c.rlimit = .{ .rlim_cur = default_stack, .rlim_max = unlimited };
    try std.testing.expectEqual(16 * 1024, exec_stack_limit(at_default, false, default_stack, 16 * 1024).?.rlim_cur);
    try std.testing.expectEqual(default_stack, exec_stack_limit(at_default, false, default_stack, no_stack_hint).?.rlim_cur);
    // The shell's own 16 KiB hint, inherited: replaced, not handed on.
    const shell_hint: c.rlimit = .{ .rlim_cur = 16 * 1024, .rlim_max = unlimited };
    try std.testing.expectEqual(default_stack, exec_stack_limit(shell_hint, true, default_stack, no_stack_hint).?.rlim_cur);
    try std.testing.expectEqual(64 * 1024, exec_stack_limit(shell_hint, true, default_stack, 64 * 1024).?.rlim_cur);
    // The same number set by ulimit: kept, whatever the image says.
    try std.testing.expectEqual(null, exec_stack_limit(shell_hint, false, default_stack, no_stack_hint));
    try std.testing.expectEqual(null, exec_stack_limit(shell_hint, false, default_stack, 64 * 1024));
}

test "ProcessManager.WaitingForAPidThatIsGoneFailsWithNoChildProcesses" {
    kernel.dynamic_loader.init(std.testing.allocator, std.testing.allocator);
    initialize_process_manager(std.testing.allocator);
    defer deinitialize_process_manager();
    var sut = &instance;

    const arg = "argument";
    try sut.create_process(4096, &test_entry, @ptrCast(&arg), "/proc/0");
    try std.testing.expectEqual(.StoreAndSwitch, sut.schedule_next());
    _ = process_set_next_task();

    var status: i32 = 3;
    // A pid nobody has -- one already collected, say -- must not report back
    // as collected, in either form of the call.
    try std.testing.expectError(kernel.errno.ErrnoSet.NoChildProcesses, sut.waitpid(1234, &status, 0));
    try std.testing.expectError(kernel.errno.ErrnoSet.NoChildProcesses, sut.waitpid(1234, &status, wnohang));
    try std.testing.expectEqual(3, status);
}

test "ProcessManager.ShouldWaitForProcess" {
    kernel.dynamic_loader.init(std.testing.allocator, std.testing.allocator);
    initialize_process_manager(std.testing.allocator);
    defer deinitialize_process_manager();
    var sut = &instance;

    try std.testing.expect(sut.is_empty());
    try std.testing.expectEqual(.ReturnToMain, sut.schedule_next());

    const arg = "argument";
    inline for (0..3) |i| {
        const path = std.fmt.comptimePrint("/proc/{d}", .{i});
        try sut.create_process(4096, &test_entry, @ptrCast(&arg), path);
    }

    var pid: c.pid_t = 0;
    var lr: usize = 1234;
    var r9: usize = 5678;
    var sp: usize = 91011;
    var vfork_context = c.vfork_context{
        .pid = &pid,
        .lr = &lr,
        .r9 = &r9,
        .sp = &sp,
    };

    try std.testing.expectEqual(.StoreAndSwitch, sut.schedule_next());
    _ = process_set_next_task();
    try std.testing.expectEqual(0, try sut.vfork(&vfork_context));
    var status: i32 = 3;
    const PendSvAction = struct {
        pub fn Call() void {
            instance.get_process_for_pid(4).?.unblock_all(0);
        }
    };
    hal.irq.impl().set_irq_action(.pendsv, PendSvAction.Call);
    try std.testing.expectEqual(4, try sut.waitpid(4, &status, 0));
    const p = sut.get_process_for_pid(4).?;
    p.unblock_parent();
    try std.testing.expectEqual(0, status);
}
