CC ?= armv8m-yasc
CFLAGS = $(ROOTFS_DEBUG_CFLAGS) -fvisibility=hidden -I../../rootfs/usr/include -L../../rootfs/lib
# tcc is safe by default (yasc, -Wall, unsafe C as errors); this code is
# regular C until it is ported, so -ccompat whenever CC is a tcc.
CFLAGS += $(if $(findstring yasc,$(notdir $(firstword $(CC)))),-ccompat)
# -O2 also when built by hand, not by build_rootfs.sh
ROOTFS_OPT_CFLAGS ?= -O2
CFLAGS += $(ROOTFS_OPT_CFLAGS)
LDFLAGS = -fvisibility=hidden $(ROOTFS_DEBUG_CFLAGS) -L../../rootfs/lib
SRCS = $(wildcard *.c)
OBJS = $(patsubst %.c, build/%.o, $(SRCS))
LDFLAGS_ELF = $(LDFLAGS)

TARGET = build/syscallbench

PREFIX ?= /usr/local
BINDIR ?= $(PREFIX)/bin
INCLUDEDIR ?= $(PREFIX)/include

ifeq ($(CC), armv8m-yasc)
    LDFLAGS_ELF += -Wl,-oformat=elf32-littlearm
endif


# Rules
all: $(TARGET) $(TARGET).elf

build/%.o: %.c
	mkdir -p build
	$(CC) $(CFLAGS) -c $< -o $@

$(TARGET): $(OBJS)
	$(CC) $(LDFLAGS) $^ -o $@

$(TARGET).elf: $(OBJS)
	$(CC) $(LDFLAGS_ELF) $^ -o $@

install: $(TARGET)
	mkdir -p $(BINDIR)
	cp $(TARGET) $(BINDIR)

clean:
	rm -rf build
