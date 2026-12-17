CC      := clang
CFLAGS  := -Wall -Wextra -Werror -O2 -std=c11
OBJCFLAGS := -Wall -Wextra -Werror -O2 -fobjc-arc
LDFLAGS := -framework Hypervisor -framework ParavirtualizedGraphics -framework Metal \
           -framework Foundation -framework IOSurface -framework CoreGraphics \
           -framework ImageIO -lcompression -lpthread

TARGET  := vphone-hv
C_SRCS  := vphone_hv_main.c vphone_hv_fw.c vphone_hv_shadow.c vphone_hv_pci.c vphone_hv_sep.c
M_SRCS  := vphone_hv_gpu.m
OBJS    := $(C_SRCS:.c=.o) $(M_SRCS:.m=.o)

.PHONY: all clean loc

all: $(TARGET)

%.o: %.c vphone_hv.h
	$(CC) $(CFLAGS) -c $< -o $@

%.o: %.m vphone_hv.h
	$(CC) $(OBJCFLAGS) -c $< -o $@

$(TARGET): $(OBJS)
	$(CC) $(OBJS) $(LDFLAGS) -o $@
	codesign -s - --entitlements entitlements.plist -f $@

loc:
	wc -l vphone_hv.h $(C_SRCS) $(M_SRCS)

clean:
	rm -f $(OBJS) $(TARGET)
