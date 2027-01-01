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
             -lcompression -lbsm -lpthread

LIB        := $(OUT)/libvphone_hv.a
TARGET     := $(OUT)/vphone-hv
BENCH      := $(OUT)/vphone-bench
BLKBENCH   := $(OUT)/blkbench
BLKIO_SRCS := vphone_hv_blkio.c vphone_hv_blkio_read.c vphone_hv_blkio_send.c \
              vphone_hv_blkio_nbd.c vphone_hv_blkio_nbd_proto.c \
              vphone_hv_blkio_cache.c vphone_hv_blkio_file.c vphone_hv_blkio_options.c vphone_hv_blktrace.c
LIB_C_SRCS := vphone_hv_main.c vphone_hv_boot.c vphone_hv_dfu.c vphone_hv_mmio.c \
              vphone_hv_simple_blk.c vphone_hv_avp_periph.c \
              vphone_hv_mmu.c vphone_hv_trap.c vphone_hv_phyrw.c vphone_hv_vcpu.c vphone_hv_session.c \
              vphone_hv_cli.c vphone_hv_fw.c vphone_hv_nvram.c vphone_hv_shadow.c vphone_hv_xlat.c vphone_hv_cssc.c vphone_hv_qos.c \
              vphone_hv_pci.c vphone_hv_pci_vq.c vphone_hv_pci_snap.c \
              vphone_hv_pci_blk.c vphone_hv_pci_balloon.c \
              vphone_hv_pci_vsock.c vphone_hv_pci_net.c \
              vphone_hv_pci_input.c vphone_hv_pci_snd.c \
              vphone_hv_pci_fs.c vphone_hv_pci_fs_inode.c vphone_hv_pci_power.c vphone_hv_pci_blkio.c $(BLKIO_SRCS) \
              vphone_hv_periph.c vphone_hv_snap.c vphone_hv_sep.c vphone_hv_sep_vcpu.c vphone_hv_psci.c \
              vphone_hv_gdb.c \
              vphone_hv_usb.c vphone_hv_usb_transport.c vphone_hv_usb_xfer.c \
              vphone_hv_usb_rpc.c vphone_hv_usb_mux_plist.c vphone_hv_usb_pair.c vphone_hv_usb_mux_proto.c vphone_hv_usb_mux.c \
              vphone_hv_usb_ip.c vphone_hv_usb_export.c vphone_hv_unix.c vphone_hv_host_link.c
LIB_M_SRCS := vphone_hv_gpu.m vphone_hv_gpu_display.m vphone_hv_ui.m \
              vphone_hv_avp_accel.m vphone_hv_avp_vt.m vphone_hv_avp_scaler.m
LIB_OBJS   := $(addprefix $(OUT)/,$(LIB_C_SRCS:.c=.o) $(LIB_M_SRCS:.m=.o))
MAIN_SRC   := vphone_hv_standalone_main.c
MAIN_OBJ   := $(OUT)/vphone_hv_standalone_main.o
HDRS       := vphone_hv.h vphone_hv_main_internal.h vphone_hv_mmio_internal.h vphone_hv_periph.h vphone_hv_snap.h \
              vphone_hv_xlat.h vphone_hv_cssc.h vphone_hv_qos.h \
              vphone_hv_pci_internal.h vphone_hv_pci_fs_internal.h vphone_hv_sep_internal.h vphone_hv_vm.h \
              vphone_hv_gpu_internal.h vphone_hv_ui.h \
              vphone_hv_avp_accel.h vphone_hv_avp_accel_internal.h \
              vphone_hv_gdb.h vphone_hv_usb.h vphone_hv_usb_internal.h vphone_hv_usb_ip.h vphone_hv_embed.h vphone_hv_host_link.h \
              vphone_hv_unix.h \
              vphone_hv_blkio.h vphone_hv_blkio_options.h vphone_hv_blkio_internal.h vphone_hv_blkio_core.h \
              vphone_hv_blkio_nbd_internal.h \
              ../VPhoneGuestComponents/libvmapplephyrw/include/vmapplephyrw/vmapplephyrw_host.h

# Disk engine tests. They need no entitlement and no guest:
#   make test-blkio            plain build, then ASan+UBSan and TSan
#   make test-blkio BLKIO_ARGS="crash barrier"   only tests whose name contains one of these
BLKIO_TESTS   := Tests/BlkioTests.c Tests/BlkioFakeServer.c
BLKIO_TCFLAGS := -DBLKIO_TESTING -Wall -Wextra -Werror -O1 -g -std=c11 -fno-common $(ARCHFLAGS)
BLKIO_TDEPS   := $(BLKIO_TESTS) Tests/BlkioFakeServer.h $(BLKIO_SRCS) $(HDRS)

.PHONY: all clean test-snapshot loc test-power-source test-shadow-tlbi test-owed-flush-model test-tlbi-stub test-guarded-calls test-saved-gfni test-phyrw test-cssc test-sep-mbox test-ram-entry test-code-copies test-nvram-bank test-qos test-blkio test-blk-queue blk-queue-bench test-usb test-usb-ip test-host-link blkbench bench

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

blkbench: $(BLKBENCH)

bench: $(BENCH)

$(BENCH): $(OUT)/vphone_hv_bench.o $(LIB)
	@mkdir -p $(OUT)
	$(CC) $(OUT)/vphone_hv_bench.o $(LIB) $(LDFLAGS) -o $@
ifeq ($(CODESIGN),1)
	codesign -s - --entitlements entitlements.plist -f $@
endif

$(BLKBENCH): $(OUT)/vphone_hv_blkbench.o $(addprefix $(OUT)/,$(BLKIO_SRCS:.c=.o))
	$(CC) $(ARCHFLAGS) $^ -o $@

$(OUT)/blkio-tests: $(BLKIO_TDEPS)
	@mkdir -p $(OUT)
	$(CC) $(BLKIO_TCFLAGS) $(BLKIO_TESTS) $(BLKIO_SRCS) -o $@

$(OUT)/blkio-tests-asan: $(BLKIO_TDEPS)
	@mkdir -p $(OUT)
	$(CC) $(BLKIO_TCFLAGS) -fsanitize=address,undefined $(BLKIO_TESTS) $(BLKIO_SRCS) -o $@

$(OUT)/blkio-tests-tsan: $(BLKIO_TDEPS)
	@mkdir -p $(OUT)
	$(CC) $(BLKIO_TCFLAGS) -fsanitize=thread $(BLKIO_TESTS) $(BLKIO_SRCS) -o $@

# The same request path through the virtqueue, with a fake guest driver.
$(OUT)/blkio-virtio-tests: Tests/BlkioVirtioTests.c Tests/BlkioFakeServer.c Tests/BlkioFakeServer.h Tests/BlkTestGuest.h $(LIB)
	$(CC) $(BLKIO_TCFLAGS) Tests/BlkioVirtioTests.c Tests/BlkioFakeServer.c $(LIB) $(LDFLAGS) -o $@

$(OUT)/blkio-tsan/blkio-virtio-tests: Tests/BlkioVirtioTests.c Tests/BlkioFakeServer.c Tests/BlkTestGuest.h $(LIB_C_SRCS) $(HDRS)
	$(MAKE) OUT=$(OUT)/blkio-tsan CFLAGS="$(CFLAGS) -g -fsanitize=thread" LDFLAGS="$(LDFLAGS) -fsanitize=thread" \
	  BLKIO_TCFLAGS="$(BLKIO_TCFLAGS) -fsanitize=thread" $@

# The request queue of a plain local image, through the virtqueue: order, pause, reset, stop, interrupts.
# Its I/O calls are renamed, so the tests can hold requests in flight.
#   make test-blk-queue            plain build, then ASan+UBSan and TSan
#   make blk-queue-bench           then: blk-queue-bench <scratch file> [seconds] [filter]
BLKQ_HOOKS := -Dpread=blk_test_pread -Dpwrite=blk_test_pwrite -Dpreadv=blk_test_preadv \
              -Dpwritev=blk_test_pwritev -Dfcntl=blk_test_fcntl -Dpthread_create=blk_test_pthread_create

$(OUT)/blk-queue-tests: Tests/BlkQueueTests.c Tests/BlkTestGuest.h vphone_hv_pci_blk.c $(LIB)
	$(CC) $(BLKIO_TCFLAGS) $(BLKQ_HOOKS) -c vphone_hv_pci_blk.c -o $@.o
	$(CC) $(BLKIO_TCFLAGS) Tests/BlkQueueTests.c $@.o $(LIB) $(LDFLAGS) -o $@

$(OUT)/blk-queue-tests-asan: Tests/BlkQueueTests.c Tests/BlkTestGuest.h vphone_hv_pci_blk.c $(LIB)
	$(CC) $(BLKIO_TCFLAGS) -fsanitize=address,undefined $(BLKQ_HOOKS) -c vphone_hv_pci_blk.c -o $@.o
	$(CC) $(BLKIO_TCFLAGS) -fsanitize=address,undefined Tests/BlkQueueTests.c $@.o $(LIB) $(LDFLAGS) -o $@

# After the other one: both build the library in the same folder.
$(OUT)/blkio-tsan/blk-queue-tests: Tests/BlkQueueTests.c Tests/BlkTestGuest.h $(OUT)/blkio-tsan/blkio-virtio-tests
	$(MAKE) OUT=$(OUT)/blkio-tsan CFLAGS="$(CFLAGS) -g -fsanitize=thread" LDFLAGS="$(LDFLAGS) -fsanitize=thread" \
	  BLKIO_TCFLAGS="$(BLKIO_TCFLAGS) -fsanitize=thread" $@

test-blk-queue: $(OUT)/blk-queue-tests $(OUT)/blk-queue-tests-asan $(OUT)/blkio-tsan/blk-queue-tests
	$(OUT)/blk-queue-tests
	$(OUT)/blk-queue-tests-asan
	TSAN_OPTIONS="halt_on_error=1 suppressions=Tests/BlkioVirtioTests.tsan" $(OUT)/blkio-tsan/blk-queue-tests

blk-queue-bench: $(OUT)/blk-queue-bench

$(OUT)/blk-queue-bench: Tests/BlkQueueBench.c Tests/BlkTestGuest.h $(LIB)
	$(CC) $(CFLAGS) Tests/BlkQueueBench.c $(LIB) $(LDFLAGS) -o $@

test-blkio: $(OUT)/blkio-tests $(OUT)/blkio-tests-asan $(OUT)/blkio-tests-tsan $(OUT)/blkio-virtio-tests \
            $(OUT)/blkio-tsan/blkio-virtio-tests
	$(OUT)/blkio-tests $(BLKIO_ARGS)
	$(OUT)/blkio-virtio-tests
	BLKIO_OPS=800 $(OUT)/blkio-tests-asan $(BLKIO_ARGS)
	BLKIO_OPS=800 TSAN_OPTIONS=halt_on_error=1 $(OUT)/blkio-tests-tsan $(BLKIO_ARGS)
	TSAN_OPTIONS="halt_on_error=1 suppressions=Tests/BlkioVirtioTests.tsan" $(OUT)/blkio-tsan/blkio-virtio-tests

loc:
	wc -l vphone_hv.h vphone_hv_embed.h $(LIB_C_SRCS) $(LIB_M_SRCS) $(MAIN_SRC)

test-power-source:
	@mkdir -p $(OUT)
	$(CC) -Wall -Wextra -Werror -fsanitize=address,undefined -std=c11 \
		Tests/PowerSourceTests.c vphone_hv_pci_power.c -o $(OUT)/PowerSourceTests
	@$(OUT)/PowerSourceTests

test-shadow-tlbi: $(LIB)
	@mkdir -p $(OUT)
	$(CC) -Wall -Wextra -Werror -fsanitize=address,undefined -g -std=c11 -fno-common $(ARCHFLAGS) \
		Tests/ShadowTLBITests.c $(LIB) $(LDFLAGS) -o $(OUT)/ShadowTLBITests
	@$(OUT)/ShadowTLBITests

# Several vCPUs with modelled TLBs run SPTM calls in forced and random orders over the real shadow and debt code; broken rules have to be caught.
test-owed-flush-model: $(LIB)
	@mkdir -p $(OUT)
	$(CC) -Wall -Wextra -Werror -O2 -g -std=c11 -fno-common $(ARCHFLAGS) \
		Tests/OwedFlushModel.c $(LIB) $(LDFLAGS) -o $(OUT)/OwedFlushModel
	@$(OUT)/OwedFlushModel

test-tlbi-stub: $(LIB)
	@mkdir -p $(OUT)
	$(CC) -Wall -Wextra -Werror -fsanitize=address,undefined -g -std=c11 -fno-common $(ARCHFLAGS) \
		Tests/TLBIStubTests.c $(LIB) $(LDFLAGS) -o $(OUT)/TLBIStubTests
	@$(OUT)/TLBIStubTests

test-guarded-calls: $(LIB)
	@mkdir -p $(OUT)
	$(CC) -Wall -Wextra -Werror -fsanitize=address,undefined -g -std=c11 -fno-common $(ARCHFLAGS) \
		Tests/GuardedCallTests.c $(LIB) $(LDFLAGS) -o $(OUT)/GuardedCallTests
	@$(OUT)/GuardedCallTests

test-saved-gfni: $(LIB)
	@mkdir -p $(OUT)
	$(CC) -Wall -Wextra -Werror -fsanitize=address,undefined -g -std=c11 -fno-common $(ARCHFLAGS) \
		Tests/SavedGfniTests.c $(LIB) $(LDFLAGS) -o $(OUT)/SavedGfniTests
	@$(OUT)/SavedGfniTests

test-phyrw: $(LIB)
	@mkdir -p $(OUT)
	$(CC) -Wall -Wextra -Werror -fsanitize=address,undefined -g -std=c11 -fno-common $(ARCHFLAGS) \
		Tests/PhysRWTests.c $(LIB) $(LDFLAGS) -o $(OUT)/PhysRWTests
	@$(OUT)/PhysRWTests

test-cssc: $(LIB)
	@mkdir -p $(OUT)
	$(CC) -Wall -Wextra -Werror -fsanitize=undefined -g -std=c11 -fno-common $(ARCHFLAGS) -Wl,-dead_strip \
		Tests/CsscTests.c vphone_hv_cssc.c -o $(OUT)/CsscTests
	@$(OUT)/CsscTests
	$(CC) -Wall -Wextra -Werror -fsanitize=undefined -g -std=c11 -fno-common $(ARCHFLAGS) -Wl,-dead_strip \
		Tests/CsscLinkTests.c $(LIB) $(LDFLAGS) -o $(OUT)/CsscLinkTests
	@$(OUT)/CsscLinkTests

test-sep-mbox: $(LIB)
	@mkdir -p $(OUT)
	$(CC) -Wall -Wextra -Werror -fsanitize=address,undefined -g -std=c11 -fno-common $(ARCHFLAGS) \
		Tests/SepMboxTests.c $(LIB) $(LDFLAGS) -o $(OUT)/SepMboxTests
	@$(OUT)/SepMboxTests

.PHONY: test-sep-idle
test-sep-idle: $(LIB)
	$(CC) $(CFLAGS) Tests/SepIdleTests.c $(LIB) $(LDFLAGS) -o $(OUT)/SepIdleTests
ifeq ($(CODESIGN),1)
	codesign -s - --entitlements entitlements.plist -f $(OUT)/SepIdleTests
endif
	$(OUT)/SepIdleTests
	$(OUT)/SepIdleTests --stop
	$(OUT)/SepIdleTests --lost-parent

.PHONY: test-vsock-credit
test-vsock-credit:
	@mkdir -p $(OUT)
	$(CC) -Wall -Wextra -Werror -O1 -g -fsanitize=address,undefined -std=c11 $(ARCHFLAGS) -Wl,-dead_strip \
		Tests/VsockCreditTests.c vphone_hv_pci_vq.c -o $(OUT)/VsockCreditTests
	@$(OUT)/VsockCreditTests

test-ram-entry: $(LIB)
	@mkdir -p $(OUT)
	$(CC) -Wall -Wextra -Werror -fsanitize=address,undefined -g -std=c11 -fno-common $(ARCHFLAGS) \
		Tests/RamEntryTests.c $(LIB) $(LDFLAGS) -o $(OUT)/RamEntryTests
	@$(OUT)/RamEntryTests

test-code-copies:
	@mkdir -p $(OUT)
	$(CC) -Wall -Wextra -Werror -g -fsanitize=address,undefined -std=c11 -mmacosx-version-min=15.2 \
		-Dhv_vm_map=fake_vm_map -Dhv_vm_unmap=fake_vm_unmap \
		Tests/CodeCopyTests.c vphone_hv_shadow.c vphone_hv_xlat.c -o $(OUT)/CodeCopyTests
	@$(OUT)/CodeCopyTests

test-nvram-bank: $(LIB)
	@mkdir -p $(OUT)
	$(CC) -Wall -Wextra -Werror -fsanitize=address,undefined -g -std=c11 -fno-common $(ARCHFLAGS) \
		Tests/NvramBankTests.c $(LIB) $(LDFLAGS) -o $(OUT)/NvramBankTests
	@$(OUT)/NvramBankTests

.PHONY: test-manifest-love
test-manifest-love:
	@mkdir -p $(OUT)
	$(CC) -Wall -Wextra -Werror -fsanitize=address,undefined -g -std=c11 -fno-common $(ARCHFLAGS) \
		Tests/ManifestLoveTests.c -lcompression -o $(OUT)/ManifestLoveTests
	@$(OUT)/ManifestLoveTests

.PHONY: test-dt-templates
test-dt-templates:
	@mkdir -p $(OUT)
	$(CC) -Wall -Wextra -Werror -fsanitize=address,undefined -g -std=c11 -fno-common $(ARCHFLAGS) \
		Tests/DeviceTreeTemplateTests.c -lcompression -o $(OUT)/DeviceTreeTemplateTests
	@$(OUT)/DeviceTreeTemplateTests

test-qos:
	@mkdir -p $(OUT)
	$(CC) -Wall -Wextra -Werror -g -fsanitize=address,undefined -std=c11 -mmacosx-version-min=15.2 \
		Tests/QoSTests.c vphone_hv_qos.c -lpthread -o $(OUT)/QoSTests
	@$(OUT)/QoSTests

.PHONY: test-gpu-tasks
test-gpu-tasks: $(LIB)
	@mkdir -p $(OUT)
	$(CC) -Wall -Wextra -Werror -fsanitize=address,undefined -g -fobjc-arc -fno-common $(ARCHFLAGS) \
		Tests/GpuTaskTests.m $(LIB) $(LDFLAGS) -o $(OUT)/GpuTaskTests
	@$(OUT)/GpuTaskTests

USB_SRCS := vphone_hv_usb.c vphone_hv_usb_transport.c vphone_hv_usb_xfer.c vphone_hv_usb_rpc.c \
            vphone_hv_usb_mux.c vphone_hv_usb_mux_proto.c vphone_hv_usb_mux_plist.c vphone_hv_usb_pair.c \
            vphone_hv_usb_ip.c vphone_hv_usb_export.c vphone_hv_qos.c vphone_hv_unix.c

test-usb:
	@mkdir -p $(OUT)
	$(CC) -Wall -Wextra -Werror -fsanitize=address,undefined -g -std=c11 -fno-common $(ARCHFLAGS) \
		Tests/UsbTransportTests.c vphone_hv_pci_vq.c $(USB_SRCS) -lpthread -o $(OUT)/UsbTransportTests
	@$(OUT)/UsbTransportTests

test-usb-ip:
	@mkdir -p $(OUT)
	$(CC) -Wall -Wextra -Werror -fsanitize=address,undefined -g -std=c11 -fno-common $(ARCHFLAGS) \
		Tests/UsbIpTests.c vphone_hv_usb_ip.c -o $(OUT)/UsbIpTests
	@$(OUT)/UsbIpTests
	$(CC) -Wall -Wextra -Werror -fsanitize=address,undefined -g -std=c11 -fno-common $(ARCHFLAGS) \
		-DVPHONE_USB_EXPORT_CONTROL_TIMEOUT_MS=500 Tests/UsbExportTests.c $(USB_SRCS) -lpthread -o $(OUT)/UsbExportTests
	@$(OUT)/UsbExportTests
	$(CC) -Wall -Wextra -Werror -fsanitize=thread -g -O1 -std=c11 -fno-common $(ARCHFLAGS) \
		-DVPHONE_USB_EXPORT_CONTROL_TIMEOUT_MS=500 Tests/UsbExportTests.c $(USB_SRCS) -lpthread -o $(OUT)/UsbExportTests-tsan
	@$(OUT)/UsbExportTests-tsan

test-host-link:
	@mkdir -p $(OUT)
	$(CC) -Wall -Wextra -Werror -fsanitize=address,undefined -g -std=c11 -fno-common $(ARCHFLAGS) \
		Tests/HostLinkTests.c $(USB_SRCS) -lpthread -o $(OUT)/HostLinkTests
	@$(OUT)/HostLinkTests
	$(CC) -Wall -Wextra -Werror -fsanitize=thread -g -O1 -std=c11 -fno-common $(ARCHFLAGS) \
		Tests/HostLinkTests.c $(USB_SRCS) -lpthread -o $(OUT)/HostLinkTests-tsan
	@$(OUT)/HostLinkTests-tsan

clean:
	rm -rf $(OUT)/ManifestLoveTests $(OUT)/ManifestLoveTests.dSYM $(OUT)/DeviceTreeTemplateTests $(OUT)/DeviceTreeTemplateTests.dSYM
	rm -f $(LIB_OBJS) $(MAIN_OBJ) $(LIB) $(TARGET) $(BENCH) $(OUT)/vphone_hv_bench.o $(BLKBENCH) $(OUT)/vphone_hv_blkbench.o \
	  $(OUT)/PowerSourceTests $(OUT)/ShadowTLBITests $(OUT)/OwedFlushModel $(OUT)/TLBIStubTests $(OUT)/GuardedCallTests $(OUT)/SavedGfniTests $(OUT)/PhysRWTests $(OUT)/SepMboxTests $(OUT)/SepIdleTests $(OUT)/RamEntryTests $(OUT)/CodeCopyTests $(OUT)/VsockCreditTests $(OUT)/NvramBankTests $(OUT)/QoSTests $(OUT)/GpuTaskTests $(OUT)/UsbTransportTests $(OUT)/UsbIpTests $(OUT)/UsbExportTests $(OUT)/UsbExportTests-tsan $(OUT)/snapshot_tests \
	  $(addprefix $(OUT)/,blk-queue-bench blk-queue-tests blk-queue-tests.o blk-queue-tests-asan blk-queue-tests-asan.o blkio-tests blkio-tests-asan blkio-tests-tsan blkio-virtio-tests)
	rm -rf $(addprefix $(OUT)/,blkio-tsan OwedFlushModel.dSYM blk-queue-tests.dSYM blk-queue-tests-asan.dSYM blkio-tests.dSYM blkio-tests-asan.dSYM blkio-tests-tsan.dSYM blkio-virtio-tests.dSYM UsbTransportTests.dSYM GpuTaskTests.dSYM UsbIpTests.dSYM UsbExportTests.dSYM UsbExportTests-tsan.dSYM)

test-snapshot: $(OUT)/libvphone_hv.a Tests/SnapshotTests.c
	$(CC) $(CFLAGS) Tests/SnapshotTests.c $(OUT)/libvphone_hv.a $(LDFLAGS) -o $(OUT)/snapshot_tests
ifeq ($(CODESIGN),1)
	codesign -s - --entitlements entitlements.plist -f $(OUT)/snapshot_tests
endif
	$(OUT)/snapshot_tests
