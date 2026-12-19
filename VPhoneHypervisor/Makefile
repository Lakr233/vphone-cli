CC        ?= clang
AR        ?= ar
OUT       ?= .
CODESIGN  ?= 1
ARCHFLAGS := -arch arm64 -mmacosx-version-min=15.2
CFLAGS    := -Wall -Wextra -Werror -O2 -std=c11 -fno-common $(ARCHFLAGS)
OBJCFLAGS := -Wall -Wextra -Werror -O2 -fobjc-arc -fno-common $(ARCHFLAGS)
LDFLAGS   := $(ARCHFLAGS) -framework Hypervisor -framework ParavirtualizedGraphics -framework Metal \
             -framework Foundation -framework IOSurface -framework CoreGraphics \
             -framework ImageIO -framework AudioToolbox -framework AppKit -framework QuartzCore \
             -lcompression -lpthread

LIB        := $(OUT)/libvphone_hv.a
TARGET     := $(OUT)/vphone-hv
BLKIO_SRCS := vphone_hv_blkio.c vphone_hv_blkio_read.c vphone_hv_blkio_send.c vphone_hv_blkio_nbd.c \
              vphone_hv_blkio_cache.c vphone_hv_blkio_file.c vphone_hv_blkio_options.c vphone_hv_blktrace.c
LIB_C_SRCS := vphone_hv_main.c vphone_hv_boot.c vphone_hv_dfu.c vphone_hv_mmio.c \
              vphone_hv_mmu.c vphone_hv_trap.c vphone_hv_vcpu.c vphone_hv_session.c \
              vphone_hv_cli.c vphone_hv_fw.c vphone_hv_shadow.c \
              vphone_hv_pci.c vphone_hv_pci_blk.c vphone_hv_pci_net.c vphone_hv_pci_media.c \
              vphone_hv_pci_fs.c vphone_hv_pci_power.c vphone_hv_pci_blkio.c $(BLKIO_SRCS) \
              vphone_hv_periph.c vphone_hv_sep.c vphone_hv_sep_vcpu.c vphone_hv_psci.c \
              vphone_hv_gdb.c \
              vphone_hv_usb.c vphone_hv_usb_transport.c vphone_hv_usb_xfer.c \
              vphone_hv_usb_rpc.c vphone_hv_usb_mux_plist.c vphone_hv_usb_mux.c \
              vphone_hv_unix.c
LIB_M_SRCS := vphone_hv_gpu.m vphone_hv_ui.m \
              vphone_hv_avp_accel.m vphone_hv_avp_vt.m vphone_hv_avp_scaler.m
LIB_OBJS   := $(addprefix $(OUT)/,$(LIB_C_SRCS:.c=.o) $(LIB_M_SRCS:.m=.o))
MAIN_SRC   := vphone_hv_standalone_main.c
MAIN_OBJ   := $(OUT)/vphone_hv_standalone_main.o
HDRS       := vphone_hv.h vphone_hv_main_internal.h vphone_hv_periph.h \
              vphone_hv_pci_internal.h vphone_hv_sep_internal.h \
              vphone_hv_gpu_internal.h vphone_hv_ui.h \
              vphone_hv_avp_accel.h vphone_hv_avp_accel_internal.h \
              vphone_hv_gdb.h vphone_hv_usb.h vphone_hv_usb_internal.h vphone_hv_embed.h \
              vphone_hv_unix.h \
              vphone_hv_blkio.h vphone_hv_blkio_options.h vphone_hv_blkio_internal.h vphone_hv_blkio_core.h

.PHONY: all clean loc test-power-source

all: $(LIB) $(TARGET)

$(OUT)/%.o: %.c $(HDRS)
	@mkdir -p $(OUT)
	$(CC) $(CFLAGS) -c $< -o $@

$(OUT)/%.o: %.m $(HDRS)
	@mkdir -p $(OUT)
	$(CC) $(OBJCFLAGS) -c $< -o $@

$(LIB): $(LIB_OBJS)
	@mkdir -p $(OUT)
	rm -f $@
	$(AR) rcs $@ $(LIB_OBJS)

$(TARGET): $(MAIN_OBJ) $(LIB)
	@mkdir -p $(OUT)
	$(CC) $(MAIN_OBJ) $(LIB) $(LDFLAGS) -o $@
ifeq ($(CODESIGN),1)
	codesign -s - --entitlements entitlements.plist -f $@
endif

loc:
	wc -l vphone_hv.h vphone_hv_embed.h $(LIB_C_SRCS) $(LIB_M_SRCS) $(MAIN_SRC)

test-power-source:
	@mkdir -p $(OUT)
	$(CC) -Wall -Wextra -Werror -fsanitize=address,undefined -std=c11 \
		Tests/PowerSourceTests.c vphone_hv_pci_power.c -o $(OUT)/PowerSourceTests
	@$(OUT)/PowerSourceTests

clean:
	rm -f $(LIB_OBJS) $(MAIN_OBJ) $(LIB) $(TARGET)
