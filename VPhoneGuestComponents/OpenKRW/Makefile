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

KEXT_DIR     := $(BUILD_DIR)/OpenKRW.kext
KEXT_OBJ_DIR := $(BUILD_DIR)/obj/kext
KEXT_BIN     := $(KEXT_DIR)/Contents/MacOS/OpenKRW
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

KEXT_OBJS := \
	$(KEXT_OBJ_DIR)/OpenKRWKmod.o \
	$(KEXT_OBJ_DIR)/OpenKRWArch.o \
	$(KEXT_OBJ_DIR)/OpenKRWAnchor.o \
	$(KEXT_OBJ_DIR)/OpenKRWSafeMem.o \
	$(KEXT_OBJ_DIR)/OpenKRWService.o \
	$(KEXT_OBJ_DIR)/OpenKRWUserClient.o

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

GUEST_LIB    := $(GUEST_DIR)/libopenkrw.a
GUEST_PLUGIN := $(GUEST_DIR)/libkrw-openkrw.dylib
GUEST_CLI    := $(GUEST_DIR)/openkrw

TEST_DIR     := $(BUILD_DIR)/tests
TEST_C_BIN   := $(TEST_DIR)/test_openkrw_c
TEST_CPP_BIN := $(TEST_DIR)/test_openkrw_cpp

HOST_CFLAGS   := -isysroot $(MACOSX_SDK) -std=c11 -O1 -g -Wall -Wextra -Werror -Iinclude -Ikext -Iuserland/cli
HOST_CXXFLAGS := -isysroot $(MACOSX_SDK) -std=gnu++17 -O1 -g -Wall -Wextra -Werror -Iinclude -Ikext -Iuserland/cli

.PHONY: all kext guest test clean

all: kext guest

kext: $(KEXT_BIN) $(KEXT_PLIST)

$(KEXT_OBJ_DIR):
	@mkdir -p $@

$(KEXT_DIR)/Contents/MacOS:
	@mkdir -p $@

$(KEXT_OBJ_DIR)/OpenKRWKmod.o: kext/OpenKRWKmod.cpp | $(KEXT_OBJ_DIR)
	$(CXX_MACOS) $(KEXT_CXXFLAGS) -c $< -o $@

$(KEXT_OBJ_DIR)/OpenKRWArch.o: kext/OpenKRWArch.S | $(KEXT_OBJ_DIR)
	$(CC_MACOS) $(KEXT_ASFLAGS) -c $< -o $@

$(KEXT_OBJ_DIR)/OpenKRWAnchor.o: kext/OpenKRWAnchor.c include/openkrw/openkrw_anchor.h kext/OpenKRWArch.h kext/OpenKRWCore.h | $(KEXT_OBJ_DIR)
	$(CC_MACOS) $(KEXT_CFLAGS) -c $< -o $@

$(KEXT_OBJ_DIR)/OpenKRWSafeMem.o: kext/OpenKRWSafeMem.cpp kext/OpenKRWSafeMem.h kext/OpenKRWArch.h kext/OpenKRWCore.h include/openkrw/openkrw_abi.h | $(KEXT_OBJ_DIR)
	$(CXX_MACOS) $(KEXT_CXXFLAGS) -c $< -o $@

$(KEXT_OBJ_DIR)/OpenKRWService.o: kext/OpenKRWService.cpp kext/OpenKRWService.h kext/OpenKRWArch.h kext/OpenKRWSafeMem.h | $(KEXT_OBJ_DIR)
	$(CXX_MACOS) $(KEXT_CXXFLAGS) -c $< -o $@

$(KEXT_OBJ_DIR)/OpenKRWUserClient.o: kext/OpenKRWUserClient.cpp kext/OpenKRWUserClient.h kext/OpenKRWService.h kext/OpenKRWSafeMem.h kext/OpenKRWArch.h kext/OpenKRWCore.h include/openkrw/openkrw_abi.h | $(KEXT_OBJ_DIR)
	$(CXX_MACOS) $(KEXT_CXXFLAGS) -c $< -o $@

$(KEXT_BIN): $(KEXT_OBJS) | $(KEXT_DIR)/Contents/MacOS
	$(CXX_MACOS) $(KEXT_LDFLAGS) $(KEXT_OBJS) -o $@

$(KEXT_PLIST): kext/Info.plist | $(KEXT_DIR)/Contents/MacOS
	cp $< $@

guest: $(GUEST_LIB) $(GUEST_PLUGIN) $(GUEST_CLI)

$(GUEST_DIR) $(GUEST_OBJ_DIR):
	@mkdir -p $@

$(GUEST_OBJ_DIR)/openkrw.o: userland/libopenkrw/openkrw.c include/openkrw/openkrw.h include/openkrw/openkrw_abi.h | $(GUEST_OBJ_DIR)
	$(CC_IOS) $(GUEST_CFLAGS) -c $< -o $@

$(GUEST_LIB): $(GUEST_OBJ_DIR)/openkrw.o | $(GUEST_DIR)
	$(LIBTOOL_IOS) -static -o $@ $<

$(GUEST_PLUGIN): userland/libkrw_plugin/libkrw_openkrw.c userland/libkrw_plugin/libkrw_plugin.h $(GUEST_LIB) | $(GUEST_DIR)
	$(CC_IOS) $(GUEST_CFLAGS) -dynamiclib \
		-fvisibility=hidden \
		-install_name /usr/lib/libkrw/libkrw-openkrw.dylib \
		-Wl,-not_for_dyld_shared_cache \
		$< $(GUEST_LIB) \
		-framework IOKit -framework CoreFoundation \
		-o $@
	$(CODESIGN) --force --sign - --digest-algorithm=sha256 $@

$(GUEST_CLI): userland/cli/main.c userland/cli/openkrw_cli_util.h userland/cli/openkrw.entitlements $(GUEST_LIB) | $(GUEST_DIR)
	$(CC_IOS) $(GUEST_CFLAGS) \
		$< $(GUEST_LIB) \
		-framework IOKit -framework CoreFoundation \
		-o $@
	$(CODESIGN) --force --sign - --digest-algorithm=sha256 \
		--entitlements userland/cli/openkrw.entitlements \
		--generate-entitlement-der $@

test: $(TEST_C_BIN) $(TEST_CPP_BIN)
	$(TEST_C_BIN)
	$(TEST_CPP_BIN)

$(TEST_DIR):
	@mkdir -p $@

$(TEST_C_BIN): tests/test_openkrw.c include/openkrw/openkrw_anchor.h include/openkrw/openkrw_abi.h include/openkrw/openkrw.h kext/OpenKRWCore.h userland/cli/openkrw_cli_util.h userland/libopenkrw/openkrw.c | $(TEST_DIR)
	$(CC_MACOS) $(HOST_CFLAGS) tests/test_openkrw.c userland/libopenkrw/openkrw.c -framework IOKit -framework CoreFoundation -o $@

$(TEST_CPP_BIN): tests/test_abi_cpp.cpp include/openkrw/openkrw_anchor.h include/openkrw/openkrw_abi.h include/openkrw/openkrw.h kext/OpenKRWCore.h | $(TEST_DIR)
	$(CXX_MACOS) $(HOST_CXXFLAGS) tests/test_abi_cpp.cpp -o $@

clean:
	rm -rf $(BUILD_DIR)
