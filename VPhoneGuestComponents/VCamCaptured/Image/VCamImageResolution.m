#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
#include <malloc/malloc.h>
#include <ptrauth.h>

#include "VCamImage.h"

// MARK: - runtime image resolution

int vcc_image_resolve(vcc_image_t *out, const char *anchor_sym) {
  memset(out, 0, sizeof(*out));
  void *anchor = dlsym(RTLD_DEFAULT, anchor_sym);
  if (!anchor) return -1;
  void *stripped = ptrauth_strip(anchor, ptrauth_key_function_pointer);
  Dl_info info;
  if (!dladdr(stripped, &info) || !info.dli_fbase) return -2;
  const struct mach_header_64 *mh =
      (const struct mach_header_64 *)info.dli_fbase;
  if (mh->magic != MH_MAGIC_64) return -3;
  out->mh = mh;

  uint32_t cnt = _dyld_image_count();
  for (uint32_t i = 0; i < cnt; i++) {
    if (_dyld_get_image_header(i) == (const struct mach_header *)mh) {
      out->slide = _dyld_get_image_vmaddr_slide(i);
      break;
    }
  }

  unsigned long sz = 0;
  uint8_t *text =
      getsectiondata((struct mach_header_64 *)mh, "__TEXT", "__text", &sz);
  if (!text || sz < 8) return -4;
  out->text = (const uint32_t *)text;
  out->text_words = sz / 4;

  // Capture bounds of every writable segment so the structural scan can
  // reject candidate targets that don't fall within a data segment.
  // Also stash the LC_SYMTAB pointers for later private-symbol lookups.
  const struct load_command *lc = (const struct load_command *)(mh + 1);
  const struct segment_command_64 *linkedit = NULL;
  const struct symtab_command *symtab_cmd = NULL;
  for (uint32_t i = 0; i < mh->ncmds; i++) {
    if (lc->cmd == LC_SEGMENT_64) {
      const struct segment_command_64 *seg =
          (const struct segment_command_64 *)lc;
      if (strcmp(seg->segname, "__LINKEDIT") == 0) {
        linkedit = seg;
      }
      // Skip __TEXT, __LINKEDIT — only consider writable/data segments.
      // segname comparisons are sufficient; __PAGEZERO has vmaddr 0 anyway.
      if (strcmp(seg->segname, "__TEXT") != 0 &&
          strcmp(seg->segname, "__LINKEDIT") != 0 &&
          strcmp(seg->segname, "__PAGEZERO") != 0 &&
          seg->vmsize > 0 &&
          out->data_range_count < VCC_MAX_DATA_RANGES) {
        uintptr_t start = (uintptr_t)seg->vmaddr + out->slide;
        out->data_ranges[out->data_range_count++] = (vcc_range_t){
            start, start + (uintptr_t)seg->vmsize};
      }
    } else if (lc->cmd == LC_SYMTAB) {
      symtab_cmd = (const struct symtab_command *)lc;
    }
    lc = (const struct load_command *)((const char *)lc + lc->cmdsize);
  }
  if (out->data_range_count == 0) return -5;

  // LC_SYMTAB pointers — file-offsets in the symtab_cmd are relative to the
  // DSC file layout; runtime addresses are recovered via the __LINKEDIT
  // segment's (vmaddr+slide) - fileoff base.
  if (symtab_cmd && linkedit && linkedit->fileoff <= symtab_cmd->symoff) {
    uintptr_t linkedit_base = (uintptr_t)linkedit->vmaddr + out->slide -
                              (uintptr_t)linkedit->fileoff;
    out->symtab = (const struct nlist_64 *)(linkedit_base +
                                            (uintptr_t)symtab_cmd->symoff);
    out->strtab = (const char *)(linkedit_base + (uintptr_t)symtab_cmd->stroff);
    out->nsyms  = symtab_cmd->nsyms;
  }
  return 0;
}

// Walk CMCapture's LC_SYMTAB for `name`. Returns slid VMA on match, or 0.
// On DSC dylibs the per-image symtab may be stripped of private symbols, in
// which case this returns 0 even for symbols that exist statically.
uintptr_t vcc_lookup_lc_symtab(const vcc_image_t *img, const char *name) {
  if (!img->symtab || !img->strtab || img->nsyms == 0) return 0;
  for (uint32_t i = 0; i < img->nsyms; i++) {
    if (img->symtab[i].n_un.n_strx == 0) continue;
    const char *nm = img->strtab + img->symtab[i].n_un.n_strx;
    if (strcmp(nm, name) == 0) {
      uintptr_t val = (uintptr_t)img->symtab[i].n_value;
      if (val == 0) continue;
      return val + img->slide;
    }
  }
  return 0;
}

// Decode ARM64 BL imm26 -> absolute branch target.
static uintptr_t vcc_bl_target(uintptr_t bl_pc, uint32_t bl) {
  int64_t imm = (int64_t)(bl & 0x03FFFFFFu) << 6;  // place 26 bits in top
  imm >>= 4;                                        // shift right 4 (sign-ext + *4)
  return bl_pc + (uintptr_t)imm;
}

// Scan __text for the per-source ownership filter inside
// _captureSourceServer_handleCopySourcesMessage. The compiler emits:
//
//   bl  <objc_msgSend$boolValue>     ; w0  = [prewarmingEnabledRet boolValue]
//   mov x25, x0                       ; 0xAA0003F9
//   ldr x2, [sp, #<imm>]              ; F9400000 | (imm12<<10) | (31<<5) | 2
//                                     ;   — copy of bundleID outparam; offset
//                                     ;   is compiler-chosen, so mask it off
//   mov x0, x22                       ; 0xAA1603E0 — clientSI string
//   bl  <objc_msgSend$isEqualToString:>; w0  = [clientSI isEqualToString:bundleID]
//   cbz w0,  SKIP                     ; (insn & 0xFF00001F) == 0x34000000  → patch
//   cbz w25, SKIP                     ; (insn & 0xFF00001F) == 0x34000019  → patch
//
// Both cbz branch targets are identical (same SKIP label). We patch both
// to NOP so every source survives the per-client ownership + prewarming-
// enabled filter and reaches the response serializer.
uintptr_t vcc_find_per_source_filter(const vcc_image_t *img) {
  if (!img->text || img->text_words < 6) return 0;
  for (size_t i = 0; i + 5 < img->text_words; i++) {
    if (img->text[i]     != 0xAA0003F9u) continue;          // mov x25, x0
    // ldr x2, [sp, #?] — any sp-relative 64-bit load into x2. The stack
    // offset is a compiler-chosen frame slot and shifts between builds.
    if ((img->text[i + 1] & 0xFFC003FFu) != 0xF94003E2u) continue;
    if (img->text[i + 2] != 0xAA1603E0u) continue;          // mov x0, x22
    if ((img->text[i + 3] & 0xFC000000u) != 0x94000000u)    // BL (don't care)
      continue;
    if ((img->text[i + 4] & 0xFF00001Fu) != 0x34000000u)    // cbz w0, ?
      continue;
    if ((img->text[i + 5] & 0xFF00001Fu) != 0x34000019u)    // cbz w25, ?
      continue;
    // Verify both cbz branch to the same target (same SKIP block).
    // CBZ encoding: bits 23..5 = imm19 (19-bit signed instruction offset).
    // Byte offset = sign_extend(imm19) * 4.
    int32_t imm0 = (int32_t)((img->text[i + 4] >> 5) & 0x7FFFFu);
    int32_t imm1 = (int32_t)((img->text[i + 5] >> 5) & 0x7FFFFu);
    if (imm0 & 0x40000) imm0 |= 0xFFF80000;
    if (imm1 & 0x40000) imm1 |= 0xFFF80000;
    uintptr_t tgt0 = (uintptr_t)&img->text[i + 4] + (intptr_t)imm0 * 4;
    uintptr_t tgt1 = (uintptr_t)&img->text[i + 5] + (intptr_t)imm1 * 4;
    if (tgt0 != tgt1) continue;
    return (uintptr_t)&img->text[i + 4];
  }
  return 0;
}

// Scan __text for the daemon's client-allowlist filter sequence:
//   bl  <FigCaptureCopyClientCodeSigningIdentifier>   ; X
//   bl  <objc_autorelease_stub>                       ; (don't care about target)
//   mov x22, x0                                       ; 0xAA0003F6
//   bl  <FigCaptureGetSupportedPrewarmingBundleIds>   ; Y
//   cbz x22, ...                                      ; (insn & 0xFF00001F) == 0xB4000016
//   mov x2, x22                                       ; 0xAA1603E2
//   bl  <objc_msgSend$containsObject:>                ; (don't care)
//   cbz w0,  ...                                      ; (insn & 0xFF00001F) == 0x34000000
//
// On a hit, writes the absolute (slid) target of the 1st and 4th BL into
// `*si_fn_out` and `*prewarm_fn_out`. Returns the PC of the first BL.
uintptr_t vcc_find_filter_chain(const vcc_image_t *img,
                                uintptr_t *si_fn_out,
                                uintptr_t *prewarm_fn_out) {
  if (!img->text || img->text_words < 8) return 0;
  *si_fn_out = 0;
  *prewarm_fn_out = 0;

  for (size_t i = 0; i + 7 < img->text_words; i++) {
    uint32_t bl1 = img->text[i];
    if ((bl1 & 0xFC000000u) != 0x94000000u) continue;       // BL

    uint32_t bl2 = img->text[i + 1];
    if ((bl2 & 0xFC000000u) != 0x94000000u) continue;       // BL

    uint32_t mov_x22 = img->text[i + 2];
    if (mov_x22 != 0xAA0003F6u) continue;                   // mov x22, x0

    uint32_t bl3 = img->text[i + 3];
    if ((bl3 & 0xFC000000u) != 0x94000000u) continue;       // BL

    uint32_t cbz_x22 = img->text[i + 4];
    if ((cbz_x22 & 0xFF00001Fu) != 0xB4000016u) continue;   // cbz x22, ...

    uint32_t mov_x2 = img->text[i + 5];
    if (mov_x2 != 0xAA1603E2u) continue;                    // mov x2, x22

    uint32_t bl4 = img->text[i + 6];
    if ((bl4 & 0xFC000000u) != 0x94000000u) continue;       // BL

    uint32_t cbz_w0 = img->text[i + 7];
    if ((cbz_w0 & 0xFF00001Fu) != 0x34000000u) continue;    // cbz w0, ...

    uintptr_t bl1_pc = (uintptr_t)&img->text[i];
    uintptr_t bl3_pc = (uintptr_t)&img->text[i + 3];
    *si_fn_out      = vcc_bl_target(bl1_pc, bl1);
    *prewarm_fn_out = vcc_bl_target(bl3_pc, bl3);
    return bl1_pc;
  }
  return 0;
}

// Decode ARM64 ADRP immediate from the instruction word.
// Returns the absolute page-aligned target of `adrp Xn, <page>`.
uintptr_t vcc_adrp_target(uintptr_t adrp_pc, uint32_t adrp) {
  int64_t immlo = (adrp >> 29) & 0x3;
  int64_t immhi = (adrp >> 5) & 0x7ffff;
  int64_t imm = (immhi << 2) | immlo;
  if (imm & (1LL << 20)) imm |= ~((1LL << 21) - 1);
  return (adrp_pc & ~(uintptr_t)0xfffULL) + (uintptr_t)(imm << 12);
}

// arm64e ISA class-pointer mask, per libobjc's objc-private.h:
// `#define ISA_MASK 0x00007ffffffffff8ULL`. Bits 0-2 are isa flags
// (has_assoc / has_cxx_dtor / is_indexed), bits 3-46 are the class
// pointer (44 bits), bits 47-63 are PAC + magic-signature bits.
#define VCC_ISA_CLASS_MASK 0x00007FFFFFFFFFF8ULL

// Returns YES if the value stored at `slot_addr` is a pointer to a
// heap-allocated CFArray instance. Uses malloc_zone_from_ptr to
// confirm the candidate pointer was returned by malloc (safe for any
// 64-bit value; never dereferences) before reading its isa. CFArray
// instances are always heap allocations from the default malloc zone,
// so a non-heap value can't be _sSourceList.
BOOL vcc_slot_value_is_cfarray(uintptr_t slot_addr) {
  if (!slot_addr) return NO;
  // The slot addresses read here are always in CMCapture's __DATA /
  // __DATA_CONST segments (filtered upstream by vcc_addr_in_data) so the read
  // itself is safe — those pages are mapped read-something into the process.
  uintptr_t val_ptr = *(uintptr_t *)slot_addr;
  if (!val_ptr) return NO;
  if (val_ptr < 0x100000000ULL || val_ptr > 0x800000000000ULL) return NO;
  // malloc_zone_from_ptr returns NULL for non-malloc pointers — this
  // is the safe pre-deref guard. CFArray instances are always heap-
  // allocated, so any candidate whose slot value isn't heap-owned is
  // definitionally not _sSourceList.
  malloc_zone_t *zone = malloc_zone_from_ptr((const void *)val_ptr);
  if (!zone) return NO;
  // Now safe to dereference: the value is a confirmed heap allocation.
  uintptr_t isa = *(uintptr_t *)val_ptr;
  uintptr_t isa_class = isa & VCC_ISA_CLASS_MASK;
  if (!isa_class) return NO;
  static const char *array_classes[] = {
      "__NSCFArray", "__NSArrayM", "__NSArrayI", "__NSArray0",
      "__NSSingleObjectArrayI", "NSArray", "NSMutableArray",
      "NSCFArray", NULL,
  };
  for (unsigned i = 0; array_classes[i]; i++) {
    Class c = objc_getClass(array_classes[i]);
    if (!c) continue;
    // Compare against the class object's raw address. Copy its bits into an
    // integer first so the mask runs on a plain uintptr_t: bit-twiddling an
    // Objective-C pointer directly is deprecated
    // (-Wdeprecated-objc-pointer-introspection).
    uintptr_t c_addr;
    memcpy(&c_addr, &c, sizeof(c_addr));
    uintptr_t c_class = c_addr & VCC_ISA_CLASS_MASK;
    if (isa_class == c_class) return YES;
  }
  return NO;
}

// Walk a function's body and collect every (BL <X> ; adrp + str x0,
// [Xn, #imm]) pair into `out_addrs`, returning the count. Useful for
// extracting the data-global init sequence of a static-init block —
// each pair represents one "store the result of a function call into
// a static global" site. The init block for CMCapture's source-list
// statics emits one such pair per global it initializes; the first
// one is `_sSourceList`.
unsigned vcc_collect_call_then_store_globals(
    uintptr_t func,
    unsigned maxInsns,
    unsigned lookahead,
    uintptr_t *out_addrs,
    unsigned cap) {
  if (!func || !out_addrs || !cap) return 0;
  func = (uintptr_t)ptrauth_strip((void *)func, ptrauth_key_function_pointer);
  uint32_t *ip = (uint32_t *)func;
  unsigned n = 0;
  for (unsigned i = 0; i < maxInsns && n < cap; i++) {
    uint32_t insn = ip[i];
    if ((insn & 0xFC000000u) != 0x94000000u) continue;  // BL
    for (unsigned j = 1; j <= lookahead && i + j + 1 < maxInsns; j++) {
      uint32_t adrp = ip[i + j];
      if ((adrp & 0x9F000000u) != 0x90000000u) continue;
      uint32_t rd_adrp = adrp & 0x1Fu;
      uint32_t str = ip[i + j + 1];
      if ((str & 0xFFC00000u) != 0xF9000000u) continue;
      uint32_t rt = str & 0x1Fu;
      uint32_t rn = (str >> 5) & 0x1Fu;
      uint32_t off = ((str >> 10) & 0xFFFu) * 8;
      if (rt != 0) continue;
      if (rn != rd_adrp) continue;
      uintptr_t adrp_pc = (uintptr_t)&ip[i + j];
      uintptr_t target = vcc_adrp_target(adrp_pc, adrp) + off;
      // Dedup
      BOOL dup = NO;
      for (unsigned k = 0; k < n; k++) {
        if (out_addrs[k] == target) { dup = YES; break; }
      }
      if (!dup) out_addrs[n++] = target;
      break;
    }
  }
  return n;
}

// Resolve a CFString constant by symbol name.
CFStringRef vcc_cfconst(const char *symname) {
  void **slot = dlsym(RTLD_DEFAULT, symname);
  if (!slot) {
    vcc_log(@"  dlsym FAIL: %s", symname);
    return NULL;
  }
  return (CFStringRef)*slot;
}

// Resolve a function symbol by name. On arm64e dlsym returns a PAC-signed
// pointer signed with key IA + discriminator 0 (the standard C ABI signing
// schema) — callable directly as a C function pointer. Returns NULL on miss.
void *vcc_dlsym_fn(const char *name) {
  void *p = dlsym(RTLD_DEFAULT, name);
  if (!p) vcc_log(@"  dlsym FAIL: %s", name);
  return p;
}
