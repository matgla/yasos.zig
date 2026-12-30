CC ?= tcc
CFLAGS = -std=c11 -Wall -gdwarf -fpic -pedantic -nostdlib -nostdinc -I. -I../../rootfs/usr/include -L../../rootfs/lib
# tcc is safe by default (yasc, -Wall, unsafe C as errors); this code is
# regular C until it is ported, so -ccompat whenever CC is a tcc.
CFLAGS += $(if $(findstring yasc,$(notdir $(firstword $(CC)))),-ccompat)
CFLAGS += $(ROOTFS_OPT_CFLAGS)
LDFLAGS_STATIC = -Wl,-Ttext=0x0 -Wl,-section-alignment=0x4 -nodefaultlibs
LDFLAGS = -shared -fPIC -gdwarf ${LDFLAGS_STATIC}

SRCS = $(wildcard *.c)

OBJS = $(patsubst %.c, build/%.o, $(SRCS))

TARGET_SHARED = build/libtermcap.so
TARGET_STATIC = build/libtermcap.a

PREFIX ?= /usr/local
LIBDIR ?= $(PREFIX)/lib
INCLUDEDIR ?= $(PREFIX)/include

# Rules
all: $(TARGET_SHARED) $(TARGET_SHARED).elf $(TARGET_STATIC)

prepare:
	mkdir -p build

build/%.o: %.c | prepare
	$(CC) $(CFLAGS) -c $< -o $@

$(TARGET_SHARED): $(OBJS)
	$(CC) $(LDFLAGS) -Wl,-oformat=yaff $^ -o $@

$(TARGET_SHARED).elf: $(OBJS)
	$(CC) $(LDFLAGS) $^ -o $@

$(TARGET_STATIC): $(OBJS)
	ar rcs $@ $^

install: $(TARGET_SHARED) $(TARGET_STATIC) $(TARGET_SHARED).elf
	mkdir -p $(LIBDIR)
	cp $(TARGET_SHARED) $(LIBDIR)
	cp $(TARGET_STATIC) $(LIBDIR)

	# cp include/*.h $(INCLUDEDIR)

clean:
	rm -rf build
