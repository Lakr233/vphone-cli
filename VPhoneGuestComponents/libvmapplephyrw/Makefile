# SPDX-License-Identifier: MIT

BUILD_DIR    ?= build
GUEST_ARCHS  ?= -arch arm64 -arch arm64e

MACOSX_SDK   := $(shell xcrun --sdk macosx --show-sdk-path)
IPHONEOS_SDK := $(shell xcrun --sdk iphoneos --show-sdk-path)

CC_MACOS     := $(shell xcrun --sdk macosx --find clang)
CXX_MACOS    := $(shell xcrun --sdk macosx --find clang++)
CC_IOS       := $(shell xcrun --sdk iphoneos --find clang)
LIBTOOL_IOS  := $(shell xcrun --sdk iphoneos --find libtool)
CODESIGN     := /usr/bin/codesign

HEADERS := $(wildcard include/vmapplephyrw/*.h userland/*/*.h)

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
	-Iuserland/libvmapplephyrw \
	-Iuserland/libkrw_plugin \
	-Iuserland/cli

GUEST_ASFLAGS := \
	$(GUEST_ARCHS) \
	-isysroot $(IPHONEOS_SDK) \
	-miphoneos-version-min=15.0 \
	-Iinclude \
	-Iuserland/libvmapplephyrw

GUEST_LIB    := $(GUEST_DIR)/libvmapplephyrw.a
GUEST_PLUGIN := $(GUEST_DIR)/libkrw-vmapplephyrw.dylib
GUEST_CLI    := $(GUEST_DIR)/vmapplephyrw

TEST_DIR          := $(BUILD_DIR)/tests
TEST_C_BIN        := $(TEST_DIR)/test_vmapplephyrw_c
TEST_REAL_HVC_BIN := $(TEST_DIR)/test_vmapplephyrw_real_hvc
TEST_CPP_BIN      := $(TEST_DIR)/test_vmapplephyrw_cpp

HOST_CFLAGS   := -isysroot $(MACOSX_SDK) -std=c11 -O1 -g -Wall -Wextra -Werror -Iinclude -Iuserland/libvmapplephyrw -Iuserland/libkrw_plugin -Iuserland/cli
HOST_CXXFLAGS := -isysroot $(MACOSX_SDK) -std=gnu++17 -O1 -g -Wall -Wextra -Werror -Iinclude -Iuserland/libvmapplephyrw -Iuserland/libkrw_plugin -Iuserland/cli

.PHONY: all guest test clean

all: guest

guest: $(GUEST_LIB) $(GUEST_PLUGIN) $(GUEST_CLI)

$(GUEST_DIR) $(GUEST_OBJ_DIR):
	@mkdir -p $@

$(GUEST_OBJ_DIR)/vmapplephyrw.o: userland/libvmapplephyrw/vmapplephyrw.c $(HEADERS) | $(GUEST_OBJ_DIR)
	$(CC_IOS) $(GUEST_CFLAGS) -c $< -o $@

$(GUEST_OBJ_DIR)/arch.o: userland/libvmapplephyrw/arch.S | $(GUEST_OBJ_DIR)
	$(CC_IOS) $(GUEST_ASFLAGS) -c $< -o $@

$(GUEST_LIB): $(GUEST_OBJ_DIR)/vmapplephyrw.o $(GUEST_OBJ_DIR)/arch.o | $(GUEST_DIR)
	$(LIBTOOL_IOS) -static -o $@ $^

$(GUEST_PLUGIN): userland/libkrw_plugin/libkrw_vmapplephyrw.c $(GUEST_LIB) | $(GUEST_DIR)
	$(CC_IOS) $(GUEST_CFLAGS) -dynamiclib \
		-fvisibility=hidden \
		-install_name /usr/lib/libkrw/libkrw-vmapplephyrw.dylib \
		-Wl,-not_for_dyld_shared_cache \
		$< $(GUEST_LIB) \
		-o $@
	$(CODESIGN) --force --sign - --digest-algorithm=sha256 $@

$(GUEST_CLI): userland/cli/main.c $(HEADERS) $(GUEST_LIB) | $(GUEST_DIR)
	$(CC_IOS) $(GUEST_CFLAGS) \
		$< $(GUEST_LIB) \
		-o $@
	$(CODESIGN) --force --sign - --digest-algorithm=sha256 $@

test: $(TEST_C_BIN) $(TEST_REAL_HVC_BIN) $(TEST_CPP_BIN)
	$(TEST_C_BIN)
	$(TEST_REAL_HVC_BIN)
	$(TEST_CPP_BIN)

$(TEST_DIR):
	@mkdir -p $@

$(TEST_C_BIN): tests/test_vmapplephyrw.c $(HEADERS) userland/libvmapplephyrw/vmapplephyrw.c userland/libkrw_plugin/libkrw_vmapplephyrw.c | $(TEST_DIR)
	$(CC_MACOS) $(HOST_CFLAGS) tests/test_vmapplephyrw.c userland/libvmapplephyrw/vmapplephyrw.c userland/libkrw_plugin/libkrw_vmapplephyrw.c -lpthread -o $@

$(TEST_REAL_HVC_BIN): tests/test_vmapplephyrw_real_hvc.c $(HEADERS) userland/libvmapplephyrw/vmapplephyrw.c userland/libvmapplephyrw/arch.S | $(TEST_DIR)
	$(CC_MACOS) $(HOST_CFLAGS) tests/test_vmapplephyrw_real_hvc.c userland/libvmapplephyrw/vmapplephyrw.c userland/libvmapplephyrw/arch.S -lpthread -o $@

$(TEST_CPP_BIN): tests/test_abi_cpp.cpp $(HEADERS) | $(TEST_DIR)
	$(CXX_MACOS) $(HOST_CXXFLAGS) tests/test_abi_cpp.cpp -o $@

clean:
	rm -rf $(BUILD_DIR)
