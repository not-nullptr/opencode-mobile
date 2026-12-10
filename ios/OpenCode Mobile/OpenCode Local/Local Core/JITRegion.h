/* The executable region a JIT needs on iOS, and the debugger handshake that makes it usable.
 *
 * This follows the sequence the crate reference app uses, which is the one the JIT providers on
 * iOS implement: map read-execute below 64 GiB, hand the pages to the attached debugger with
 * `brk #0x69` (it calls vm_protect and prepares them), then alias the same pages read-write so the
 * translator can write the code it runs. Anything that skips a step dies with
 * "CODESIGNING / Invalid Page" the moment a page runs.
 *
 * Below 64 GiB is not a preference: the debugger's scripts address a page in nine hex digits, so a
 * region above that limit is written to the wrong address and running from it kills the process.
 */

#ifndef LOCAL_JIT_REGION_H
#define LOCAL_JIT_REGION_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/* This process's code-signing flags: CS_DEBUGGED, CS_GET_TASK_ALLOW, ... */
bool local_jit_cs_flags(uint32_t *flags);

/* Whether a debugger is tracing this process right now. */
bool local_jit_traced(void);

typedef enum local_region_status {
    LOCAL_REGION_OK = 0,
    /* No gap in the address space was large enough. */
    LOCAL_REGION_NO_ROOM,
    /* The debugger would not authorize the pages, or they sat above its reach. */
    LOCAL_REGION_REFUSED,
    LOCAL_REGION_REMAP_FAILED,
    LOCAL_REGION_PROTECT_FAILED,
    LOCAL_REGION_TOO_SMALL,
} local_region_status;

typedef struct local_region {
    void *executable; /* where code runs */
    void *writable;   /* the same pages, writable */
    size_t size;
} local_region;

/* Maps `size` bytes read-execute where the debugger can reach it, shrinking to the largest such gap
 * no smaller than `min_size` when the requested size does not fit. */
local_region_status local_region_map(size_t size, size_t min_size, local_region *out);

/* Finishes the region: with `ask_debugger`, pauses in the debugger so it can authorize the pages,
 * then aliases them read-write. Frees the mapping on any failure. */
local_region_status local_region_finish(local_region *region, bool ask_debugger);

/* Runs `mov w0, #42; ret` from the region. Only safe once the debugger has authorized it. */
bool local_region_test(local_region *region);

/* Unmaps both halves. */
void local_region_free(local_region *region);

#endif /* LOCAL_JIT_REGION_H */
