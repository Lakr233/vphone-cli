#pragma once
#include <stddef.h>
#include <stdint.h>

typedef struct {
    uint64_t slots, lock, unlock;
} VPhoneBTHCISites;

/// 1 and *out filled when every step of the locator matches exactly once; else 0.
/// Addresses are unslid virtual addresses of the `__TEXT,__text` and `__TEXT,__cstring` sections.
int VPhoneBTHCILocate(const uint8_t *text, uint64_t textAddress, size_t textSize,
                      const uint8_t *cstrings, uint64_t cstringAddress, size_t cstringSize,
                      VPhoneBTHCISites *out);
