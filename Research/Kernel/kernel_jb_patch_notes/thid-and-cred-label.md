[Kernel JB Remaining Patches — Research Notes](../kernel_jb_patch_notes.md)

# thid_should_crash and cred_label_update_execve

## Patch 2: `patch_thid_should_crash` — FAILING

### Upstream Reference

```python
# patch _thid_should_crash to 0
patch(0x67EB50, 0x0)
```

Writes 4 bytes of zero at file offset `0x67EB50`.

### Analysis

- Offset `0x67EB50` is in a **DATA segment** (not code)
- The current value at this offset is **already 0x00000000** in the test kernel
- This is a sysctl boolean variable (`kern.thid_should_crash`)
- The patch is effectively a **no-op** on this kernel

### What I've Tried

1. **Symbol resolution** → 0 symbols, fails.
2. **"thid_should_crash" string** → Found, but has **no ADRP+ADD code references**. The string is in `__PRELINK_INFO` (XML plist), not in a standalone `__cstring` section.
3. **Sysctl structure search** → Searched for a raw VA pointer to the string in DATA segments. Failed because the string VA is in the plist text, not a standalone pointer.
4. **Pattern search for value=1** → The value is already 0 at the upstream offset, so searching for value=1 finds nothing.

### Proposed Dynamic Strategy

The variable at `0x67EB50` is in the kernel's `__DATA` segment (BSS or initialized data). Since:

- The string is only in `__PRELINK_INFO` (plist), not usable as a code anchor
- The variable has no symbols
- The value is already 0

**Option A: Skip this patch gracefully.** If the value is already 0, the patch has no effect. Log a message and return True (success, nothing to do).

**Option B: Find via sysctl table structure.** The sysctl_oid structure in \_\_DATA contains:

- A pointer to the name string
- A pointer to the data variable
- Various flags

But the name string pointer would be a chained fixup pointer to the string in \_\_PRELINK_INFO, which is hard to search for.

**Option C: Find via `__PRELINK_INFO` plist parsing.** Parse the XML plist to find the `_PrelinkKCID` or sysctl registration info. This is complex and fragile.

**Recommended: Option A** — the variable is already 0 in PCC kernels. Emit a write-zero anyway at the upstream-equivalent location if we can find it, or just return True if we can't find the variable (safe no-op).

Actually, better approach: search `__DATA` segments for a `sysctl_oid` struct. The struct layout includes:

```c
struct sysctl_oid {
    struct sysctl_oid_list *oid_parent;  // +0x00
    SLIST_ENTRY(sysctl_oid) oid_link;   // +0x08
    int oid_number;                      // +0x10
    int oid_kind;                        // +0x14
    void *oid_arg1;                      // +0x18 → points to the variable
    int oid_arg2;                        // +0x20
    const char *oid_name;               // +0x28 → points to "thid_should_crash" string
    ...
};
```

So search all `__DATA` segments for an 8-byte value at offset +0x28 that decodes to the "thid_should_crash" string offset. Then read +0x18 to get the variable pointer.

But the string is in \_\_PRELINK_INFO, which complicates decoding the chained fixup pointer.

---

## Patch 3: `patch_hook_cred_label_update_execve` — FAILING

### Upstream Reference

```python
# Shellcode at 0xAB17D8 (46 instructions, ~184 bytes)
# Two critical BL targets:
#   BL _vfs_context_current at idx 9:  0x940851AC → target = 0xCC5EAC
#   BL _vnode_getattr at idx 17:       0x94085E69 → target = 0xCC91C0
# Ops table patch at 0xA54518: redirect to shellcode
# B _hook_cred_label_update_execve at idx 44: 0x146420B7 → target = 0x239A0B4
```

### Why It Fails

The patch needs two kernel functions that have **no symbols**:

- `_vfs_context_current` at file offset `0xCC5EAC`
- `_vnode_getattr` at file offset `0xCC91C0`

Without these, the shellcode can't be assembled (the BL offsets depend on the target addresses).

### Analysis of \_vfs_context_current (0xCC5EAC)

```
Expected: A very short function (2-4 instructions) that:
  - Reads the current thread (mrs xN, TPIDR_EL1 or load from per-CPU data)
  - Loads the VFS context from the thread struct
  - Returns it in x0

Should have extremely high caller count (VFS is used everywhere).
```

Let me verify: check `bl_callers.get(0xCC5EAC, [])` — should have many callers.

### Analysis of \_vnode_getattr (0xCC91C0)

```
Expected: A moderate-sized function that:
  - Takes (vnode, vnode_attr, vfs_context) parameters
  - Calls the vnode op (VNOP_GETATTR)
  - Returns error code

Should have moderate caller count (hundreds).
```

### Finding Strategy for \_vfs_context_current

1. **From sandbox ops table**: We already have `_find_sandbox_ops_table_via_conf()`. The hook_cred_label_update_execve entry (index 16) in the ops table points to the original sandbox hook function (at `0x239A0B4` per upstream).

2. **From the original hook function**: Disassemble the original hook function. It likely calls `_vfs_context_current` (to get the VFS context for vnode operations). Find the BL target in the hook that has a very high caller count — that's likely `_vfs_context_current`.

3. **Pattern match**: Search kern_text for short functions (size < 0x20) with:
   - `mrs xN, TPIDR_EL1` instruction
   - Very high caller count (>1000)
   - Return type is pointer (loads from struct offset)

### Finding Strategy for \_vnode_getattr

1. **From the original hook function**: The hook function likely also calls `_vnode_getattr`. Find BL targets in the hook that have moderate caller count.

2. **String anchor**: Search for `"vnode_getattr"` string (not in plist but in `__cstring`). Find ADRP+ADD refs, trace to function.

3. **Pattern match**: The function signature includes a `vnode_attr` structure initialization with size `0x380`.

### Proposed Implementation

```
1. Find sandbox ops table → read entry at index 16 → get original hook func
2. Disassemble original hook function
3. Find _vfs_context_current: BL target in the hook with highest caller count (>1000)
4. Find _vnode_getattr: BL target that:
   - Has moderate callers (50-1000)
   - The calling site has nearby `mov wN, #0x380` (vnode_attr struct size)
5. With both functions found, build shellcode and patch ops table
```

---
