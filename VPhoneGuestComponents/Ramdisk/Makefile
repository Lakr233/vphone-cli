# Build the iOS SSH Ramdisk userland (Dropbear + SFTP + shell + coreutils + init).
# Compiles universal arm64 + arm64e iOS Mach-O executables with zero fork/vfork.

CLANG := xcrun --sdk iphoneos clang
SDK := $(shell xcrun --sdk iphoneos --show-sdk-path)
REPO_ROOT := $(abspath ../..)
DROPBEAR_DIR := $(abspath ../Vendor/dropbear)
BUILD_DIR ?= $(abspath ../../.build/ramdisk)
STAGE_DIR ?= $(abspath ../../.build/siblings/stage/ramdisk)

ARCH_FLAGS := -arch arm64 -arch arm64e -miphoneos-version-min=15.0 -isysroot "$(SDK)"
PREFIX_FLAGS := -ffile-prefix-map="$(REPO_ROOT)"=. -ffile-prefix-map="$(HOME)"=.
BASE_CFLAGS := $(ARCH_FLAGS) $(PREFIX_FLAGS) -Os -ffunction-sections -fdata-sections
BASE_LDFLAGS := $(ARCH_FLAGS) -Wl,-dead_strip

DB_CPPFLAGS := -I./dropbear_config -I"$(DROPBEAR_DIR)/src" \
	-I"$(DROPBEAR_DIR)/libtomcrypt/src/headers" -I"$(DROPBEAR_DIR)/libtommath" \
	-DLOCALOPTIONS_H_EXISTS -DDROPBEAR_SERVER -DDROPBEAR_MULTI \
	-DDBMULTI_dropbear -DDBMULTI_dropbearkey -DDBMULTI_scp
DB_CFLAGS := $(BASE_CFLAGS) -Wno-deprecated-declarations -Wno-unused-parameter -Wno-sign-compare -Wno-missing-field-initializers

DB_SRC_NAMES := dbmulti.c dbutil.c buffer.c dbhelpers.c dss.c bignum.c signkey.c rsa.c dbrandom.c \
	queue.c atomicio.c compat.c fake-rfc2553.c ltc_prng.c ecc.c ecdsa.c sk-ecdsa.c crypto_desc.c \
	curve25519.c ed25519.c sk-ed25519.c dbmalloc.c gensignkey.c gendss.c genrsa.c gened25519.c \
	common-session.c packet.c common-algo.c common-kex.c common-channel.c common-chansession.c \
	termcodes.c loginrec.c tcp-accept.c listener.c process-packet.c dh_groups.c common-runopts.c \
	circbuffer.c list.c netio.c chachapoly.c gcm.c kex-x25519.c kex-dh.c kex-ecdh.c kex-pqhybrid.c \
	sntrup761.c mlkem768.c \
	svr-kex.c svr-auth.c sshpty.c svr-authpasswd.c svr-authpubkey.c svr-authpubkeyoptions.c \
	svr-session.c svr-service.c svr-chansession.c svr-runopts.c svr-agentfwd.c svr-main.c \
	svr-x11fwd.c svr-tcpfwd.c dropbearkey.c scp.c progressmeter.c scpmisc.c

LTM_SRCS := $(sort $(wildcard $(DROPBEAR_DIR)/libtommath/*.c))
LTC_ALL_SRCS := $(sort $(shell find "$(DROPBEAR_DIR)/libtomcrypt/src" -name '*.c' ! -name '*tab.c'))

DB_OBJS := $(patsubst %.c,$(BUILD_DIR)/obj/db/%.o,$(DB_SRC_NAMES))
LTM_OBJS := $(patsubst $(DROPBEAR_DIR)/libtommath/%.c,$(BUILD_DIR)/obj/ltm/%.o,$(LTM_SRCS))
LTC_OBJS := $(patsubst $(DROPBEAR_DIR)/libtomcrypt/src/%.c,$(BUILD_DIR)/obj/ltc/%.o,$(LTC_ALL_SRCS)) \
	$(BUILD_DIR)/obj/ltc/ciphers/aes/aes_enc.o

TARGETS := \
	$(STAGE_DIR)/ramdisk-init \
	$(STAGE_DIR)/ramdisk-dropbear \
	$(STAGE_DIR)/ramdisk-sftp-server \
	$(STAGE_DIR)/ramdisk-sh \
	$(STAGE_DIR)/ramdisk-box

.PHONY: all verify-no-fork clean

all: $(TARGETS) verify-no-fork

$(BUILD_DIR)/obj/db/%.o: $(DROPBEAR_DIR)/src/%.c dropbear_config/config.h dropbear_config/localoptions.h
	@mkdir -p $(dir $@)
	$(CLANG) $(DB_CFLAGS) $(DB_CPPFLAGS) -c $< -o $@

$(BUILD_DIR)/obj/ltm/%.o: $(DROPBEAR_DIR)/libtommath/%.c dropbear_config/config.h dropbear_config/localoptions.h
	@mkdir -p $(dir $@)
	$(CLANG) $(DB_CFLAGS) $(DB_CPPFLAGS) -c $< -o $@

$(BUILD_DIR)/obj/ltc/ciphers/aes/aes_enc.o: $(DROPBEAR_DIR)/libtomcrypt/src/ciphers/aes/aes.c dropbear_config/config.h dropbear_config/localoptions.h
	@mkdir -p $(dir $@)
	$(CLANG) $(DB_CFLAGS) $(DB_CPPFLAGS) -DLTC_SOURCE -DENCRYPT_ONLY -c $< -o $@

$(BUILD_DIR)/obj/ltc/%.o: $(DROPBEAR_DIR)/libtomcrypt/src/%.c dropbear_config/config.h dropbear_config/localoptions.h
	@mkdir -p $(dir $@)
	$(CLANG) $(DB_CFLAGS) $(DB_CPPFLAGS) -DLTC_SOURCE -c $< -o $@

$(STAGE_DIR)/ramdisk-dropbear: $(DB_OBJS) $(LTM_OBJS) $(LTC_OBJS)
	@mkdir -p $(STAGE_DIR)
	$(CLANG) $(BASE_LDFLAGS) -o $@ $(DB_OBJS) $(LTM_OBJS) $(LTC_OBJS)
	strip -S $@
	codesign --force --sign - --entitlements ramdisk-tool.entitlements --generate-entitlement-der $@

$(STAGE_DIR)/ramdisk-init: ramdisk-init.c ramdisk-init.entitlements
	@mkdir -p $(STAGE_DIR)
	$(CLANG) $(BASE_CFLAGS) -Wall -Wextra -Werror -o $@ $< -framework CoreFoundation -framework IOKit
	strip -S $@
	codesign --force --sign - --identifier com.apple.restored_external --entitlements ramdisk-init.entitlements --generate-entitlement-der $@

$(STAGE_DIR)/ramdisk-sftp-server: sftp-server.c ramdisk-tool.entitlements
	@mkdir -p $(STAGE_DIR)
	$(CLANG) $(BASE_CFLAGS) -Wall -Wextra -Werror -o $@ $<
	strip -S $@
	codesign --force --sign - --entitlements ramdisk-tool.entitlements --generate-entitlement-der $@

$(STAGE_DIR)/ramdisk-sh: ramdisk-sh.c ramdisk-tool.entitlements
	@mkdir -p $(STAGE_DIR)
	$(CLANG) $(BASE_CFLAGS) -Wall -Wextra -Werror -o $@ $<
	strip -S $@
	codesign --force --sign - --entitlements ramdisk-tool.entitlements --generate-entitlement-der $@

$(STAGE_DIR)/ramdisk-box: ramdisk-box.c ramdisk-tool.entitlements
	@mkdir -p $(STAGE_DIR)
	$(CLANG) $(BASE_CFLAGS) -Wall -Wextra -Werror -o $@ $< -framework CoreFoundation -framework IOKit -lz
	strip -S $@
	codesign --force --sign - --entitlements ramdisk-tool.entitlements --generate-entitlement-der $@

verify-no-fork: $(TARGETS)
	@for bin in $(TARGETS); do \
		if nm -u "$$bin" | grep -E '(^| )(_fork|_vfork|_daemon|_popen)$$'; then \
			echo "ERROR: $$bin imports forbidden fork/vfork/daemon/popen symbol" >&2; \
			exit 1; \
		fi; \
	done

clean:
	rm -rf "$(BUILD_DIR)" "$(STAGE_DIR)"
