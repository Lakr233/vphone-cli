#pragma once
#include <stddef.h>
#include <stdint.h>

#define VPHONE_BTHCI_QUEUE_CAPACITY 65536

typedef struct {
    uint8_t bytes[VPHONE_BTHCI_QUEUE_CAPACITY];
    size_t length;
} VPhoneBTHCIQueue;

/// 1 when the packet was appended in full; 0 (queue unchanged) when it does not fit.
int VPhoneBTHCIQueueAppend(VPhoneBTHCIQueue *queue, const uint8_t *bytes, size_t length);

/// Reconnect delay for the attempt-th consecutive failure (0-based): 2000 ms when `attempt >= 5`,
/// else `100 << attempt` ms.
unsigned VPhoneBTHCIBackoffMilliseconds(unsigned attempt);
