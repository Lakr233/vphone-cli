#include "VPhoneBTHCIQueue.h"
#include <string.h>

int VPhoneBTHCIQueueAppend(VPhoneBTHCIQueue *queue, const uint8_t *bytes, size_t length) {
    if (length > VPHONE_BTHCI_QUEUE_CAPACITY - queue->length)
        return 0;
    memcpy(queue->bytes + queue->length, bytes, length);
    queue->length += length;
    return 1;
}

unsigned VPhoneBTHCIBackoffMilliseconds(unsigned attempt) {
    return attempt >= 5 ? 2000 : 100u << attempt;
}
