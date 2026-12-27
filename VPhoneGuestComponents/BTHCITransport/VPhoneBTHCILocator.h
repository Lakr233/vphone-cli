#pragma once
#include <stddef.h>
#include <stdint.h>

typedef struct {
    uint64_t slots, lock, unlock;
    uint64_t lockCall, unlockCall;
} VPhoneBTHCISites;

typedef struct {
    uint64_t virtTable, virtualSend, copyPayload, handleRead;
} VPhoneBTHCISCOSites;

/// 1 and *out filled when every step of the locator matches exactly once; else 0.
/// Addresses are unslid virtual addresses of the `__TEXT,__text` and `__TEXT,__cstring` sections.
int VPhoneBTHCILocate(const uint8_t *text, uint64_t textAddress, size_t textSize,
                      const uint8_t *cstrings, uint64_t cstringAddress, size_t cstringSize,
                      VPhoneBTHCISites *out);

/// 1 and *out filled when every step of the SCO locator matches exactly once; else 0.
/// Addresses are unslid virtual addresses of the `__TEXT,__text` and `__TEXT,__cstring` sections.
int VPhoneBTHCILocateSCO(const uint8_t *text, uint64_t textAddress, size_t textSize,
                         const uint8_t *cstrings, uint64_t cstringAddress, size_t cstringSize,
                         VPhoneBTHCISCOSites *out);

/// Decodes an arm64e `__auth_stubs` or arm64 `__stubs` entry at `targetAddress` inside `stubs`
/// and writes the unslid GOT slot address to `*slotAddress`. Returns 1 on match, else 0.
int VPhoneBTHCIStubSlot(const uint8_t *stubs, uint64_t stubsAddress, size_t stubsSize,
                        uint64_t targetAddress, uint64_t *slotAddress);
