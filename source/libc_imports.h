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

#include <stdarg.h>
#include <libs/libc/include/private/internal/__syscall.h>
#include <libs/libc/include/unistd.h>
#include <libs/libc/include/stdlib.h>
#include <libs/libc/include/sys/ioctl.h>
#include <libs/libc/include/termios.h>
#include <libs/libc/include/dirent.h>
#include <libs/libc/include/fcntl.h>
#include <libs/libc/include/poll.h>
#include <libs/libc/include/errno.h>
#include <libs/libc/include/sys/stat.h>
#include <libs/libc/include/sys/sysinfo.h>
#include <libs/libc/include/sys/utsname.h>
#include <libs/libc/include/sys/mman.h>
#include <libs/libc/include/sys/resource.h>
#include <libs/libc/include/sys/statvfs.h>
#include <libs/libc/include/sys/mount.h>
#include <libs/libc/include/sys/ptrace.h>
#include <libs/libc/include/sys/reboot.h>
#include <libs/libc/include/signal.h>
#include <libs/libc/include/dlfcn.h>
