CC        ?= clang
OUT       ?= .
CODESIGN  ?= 1
ARCHFLAGS := -arch arm64 -mmacosx-version-min=15.2
CFLAGS    := -Wall -Wextra -Werror -O2 -std=c11 $(ARCHFLAGS)
OBJCFLAGS := -Wall -Wextra -Werror -O2 -fobjc-arc $(ARCHFLAGS)
LDFLAGS   := $(ARCHFLAGS) -framework Hypervisor -framework ParavirtualizedGraphics -framework Metal \
             -framework Foundation -framework IOSurface -framework CoreGraphics \
             -framework ImageIO -framework AudioToolbox -framework AppKit -framework QuartzCore \
             -lcompression -lpthread

TARGET    := $(OUT)/vphone-hv
C_SRCS    := vphone_hv_main.c vphone_hv_fw.c vphone_hv_shadow.c vphone_hv_pci.c vphone_hv_periph.c vphone_hv_sep.c
M_SRCS    := vphone_hv_gpu.m
OBJS      := $(addprefix $(OUT)/,$(C_SRCS:.c=.o) $(M_SRCS:.m=.o))
HDRS      := vphone_hv.h vphone_hv_periph.h vphone_hv_ui.h

.PHONY: all clean loc

all: $(TARGET)

$(OUT)/%.o: %.c $(HDRS)
	@mkdir -p $(OUT)
	$(CC) $(CFLAGS) -c $< -o $@

$(OUT)/%.o: %.m $(HDRS)
	@mkdir -p $(OUT)
	$(CC) $(OBJCFLAGS) -c $< -o $@

$(TARGET): $(OBJS)
	@mkdir -p $(OUT)
	$(CC) $(OBJS) $(LDFLAGS) -o $@
ifeq ($(CODESIGN),1)
	codesign -s - --entitlements entitlements.plist -f $@
endif

loc:
	wc -l vphone_hv.h $(C_SRCS) $(M_SRCS)

clean:
	rm -f $(OBJS) $(TARGET)
