# SPDX-License-Identifier: MIT

BUILD_DIR    ?= build
GUEST_ARCHS  ?= -arch arm64 -arch arm64e

MACOSX_SDK   := $(shell xcrun --sdk macosx --show-sdk-path)
IPHONEOS_SDK := $(shell xcrun --sdk iphoneos --show-sdk-path)

CC_MACOS     := $(shell xcrun --sdk macosx --find clang)
CXX_MACOS    := $(shell xcrun --sdk macosx --find clang++)
CC_IOS       := $(shell xcrun --sdk iphoneos --find clang)
AR_IOS       := $(shell xcrun --sdk iphoneos --find ar)
LIBTOOL_IOS  := $(shell xcrun --sdk iphoneos --find libtool)
CODESIGN     := /usr/bin/codesign

KERNEL_HEADERS := $(MACOSX_SDK)/System/Library/Frameworks/Kernel.framework/Headers
KERNEL_PRIV    := $(MACOSX_SDK)/System/Library/Frameworks/Kernel.framework/PrivateHeaders

KEXT_DIR     := $(BUILD_DIR)/libvmapplekrw.kext
KEXT_OBJ_DIR := $(BUILD_DIR)/obj/kext
KEXT_BIN     := $(KEXT_DIR)/Contents/MacOS/libvmapplekrw
KEXT_PLIST   := $(KEXT_DIR)/Contents/Info.plist

KEXT_TARGET  := arm64e-apple-ios15.0

KEXT_COMMON_FLAGS := \
	-target $(KEXT_TARGET) \
	-isysroot $(MACOSX_SDK) \
	-Wno-incompatible-sysroot \
	-mkernel \
	-nostdinc \
	-fno-builtin \
	-fno-common \
	-fno-stack-protector \
	-mbranch-protection=bti \
	-U_FORTIFY_SOURCE \
	-D_FORTIFY_SOURCE=0 \
	-O2 \
	-Wall -Wextra -Werror \
	-DKERNEL -DAPPLE -DNeXT \
	-Iinclude \
	-Ikext \
	-isystem $(KERNEL_HEADERS)

KEXT_CFLAGS   := $(KEXT_COMMON_FLAGS) -std=c11
KEXT_CXXFLAGS := $(KEXT_COMMON_FLAGS) -std=gnu++17 -fno-exceptions -fno-rtti -fapple-kext
KEXT_ASFLAGS  := -target $(KEXT_TARGET) -isysroot $(MACOSX_SDK) -Wno-incompatible-sysroot -mkernel -Iinclude -Ikext
KEXT_LDFLAGS  := \
	-target $(KEXT_TARGET) \
	-isysroot $(MACOSX_SDK) \
	-Wno-incompatible-sysroot \
	-mkernel \
	-nostdlib \
	-Wl,-kext

HEADERS := $(wildcard include/vmapplekrw/*.h kext/*.h userland/*/*.h)
KEXT_OBJS := $(addprefix $(KEXT_OBJ_DIR)/,Kmod.o Arch.o Bases.o Service.o UserClient.o)

GUEST_DIR     := $(BUILD_DIR)/guest
GUEST_OBJ_DIR := $(BUILD_DIR)/obj/guest

GUEST_CFLAGS := \
	$(GUEST_ARCHS) \
	-isysroot $(IPHONEOS_SDK) \
	-miphoneos-version-min=15.0 \
	-std=c11 \
	-Os \
	-Wall -Wextra -Werror \
	-Iinclude \
	-Iuserland/libkrw_plugin \
	-Iuserland/cli

GUEST_LIB    := $(GUEST_DIR)/libvmapplekrw.a
GUEST_PLUGIN := $(GUEST_DIR)/libkrw-vmapplekrw.dylib
GUEST_CLI    := $(GUEST_DIR)/vmapplekrw

TEST_DIR     := $(BUILD_DIR)/tests
TEST_C_BIN   := $(TEST_DIR)/test_vmapplekrw_c
TEST_CPP_BIN := $(TEST_DIR)/test_vmapplekrw_cpp

HOST_CFLAGS   := -isysroot $(MACOSX_SDK) -std=c11 -O1 -g -Wall -Wextra -Werror -Iinclude -Ikext -Iuserland/cli
HOST_CXXFLAGS := -isysroot $(MACOSX_SDK) -std=gnu++17 -O1 -g -Wall -Wextra -Werror -Iinclude -Ikext -Iuserland/cli

.PHONY: all kext guest test clean

all: kext guest

kext: $(KEXT_BIN) $(KEXT_PLIST)

$(KEXT_OBJ_DIR):
	@mkdir -p $@

$(KEXT_DIR)/Contents/MacOS:
	@mkdir -p $@

$(KEXT_OBJ_DIR)/%.o: kext/%.cpp $(HEADERS) | $(KEXT_OBJ_DIR)
	$(CXX_MACOS) $(KEXT_CXXFLAGS) -c $< -o $@

$(KEXT_OBJ_DIR)/%.o: kext/%.c $(HEADERS) | $(KEXT_OBJ_DIR)
	$(CC_MACOS) $(KEXT_CFLAGS) -c $< -o $@

$(KEXT_OBJ_DIR)/%.o: kext/%.S | $(KEXT_OBJ_DIR)
	$(CC_MACOS) $(KEXT_ASFLAGS) -c $< -o $@

$(KEXT_BIN): $(KEXT_OBJS) | $(KEXT_DIR)/Contents/MacOS
	$(CXX_MACOS) $(KEXT_LDFLAGS) $(KEXT_OBJS) -o $@

$(KEXT_PLIST): kext/Info.plist | $(KEXT_DIR)/Contents/MacOS
	cp $< $@

guest: $(GUEST_LIB) $(GUEST_PLUGIN) $(GUEST_CLI)

$(GUEST_DIR) $(GUEST_OBJ_DIR):
	@mkdir -p $@

$(GUEST_OBJ_DIR)/vmapplekrw.o: userland/libvmapplekrw/vmapplekrw.c $(HEADERS) | $(GUEST_OBJ_DIR)
	$(CC_IOS) $(GUEST_CFLAGS) -c $< -o $@

$(GUEST_LIB): $(GUEST_OBJ_DIR)/vmapplekrw.o | $(GUEST_DIR)
	$(LIBTOOL_IOS) -static -o $@ $<

$(GUEST_PLUGIN): userland/libkrw_plugin/libkrw_vmapplekrw.c $(GUEST_LIB) | $(GUEST_DIR)
	$(CC_IOS) $(GUEST_CFLAGS) -dynamiclib \
		-fvisibility=hidden \
		-install_name /usr/lib/libkrw/libkrw-vmapplekrw.dylib \
		-Wl,-not_for_dyld_shared_cache \
		$< $(GUEST_LIB) \
		-framework IOKit -framework CoreFoundation \
		-o $@
	$(CODESIGN) --force --sign - --digest-algorithm=sha256 $@

$(GUEST_CLI): userland/cli/main.c $(HEADERS) userland/cli/vmapplekrw.entitlements $(GUEST_LIB) | $(GUEST_DIR)
	$(CC_IOS) $(GUEST_CFLAGS) \
		$< $(GUEST_LIB) \
		-framework IOKit -framework CoreFoundation \
		-o $@
	$(CODESIGN) --force --sign - --digest-algorithm=sha256 \
		--entitlements userland/cli/vmapplekrw.entitlements \
		--generate-entitlement-der $@

test: $(TEST_C_BIN) $(TEST_CPP_BIN)
	$(TEST_C_BIN)
	$(TEST_CPP_BIN)

$(TEST_DIR):
	@mkdir -p $@

$(TEST_C_BIN): tests/test_vmapplekrw.c $(HEADERS) userland/libvmapplekrw/vmapplekrw.c | $(TEST_DIR)
	$(CC_MACOS) $(HOST_CFLAGS) tests/test_vmapplekrw.c userland/libvmapplekrw/vmapplekrw.c -framework IOKit -framework CoreFoundation -o $@

$(TEST_CPP_BIN): tests/test_abi_cpp.cpp $(HEADERS) | $(TEST_DIR)
	$(CXX_MACOS) $(HOST_CXXFLAGS) tests/test_abi_cpp.cpp -o $@

clean:
	rm -rf $(BUILD_DIR)
