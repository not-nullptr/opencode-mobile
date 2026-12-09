#include "JITRegion.h"

#include <errno.h>
#include <libkern/OSCacheControl.h>
#include <mach/mach.h>
#include <sys/mman.h>
#include <string.h>
#include <sys/sysctl.h>
#include <unistd.h>

/* Not in the public SDK, but a stable libSystem wrapper of the csops syscall. */
extern int csops(pid_t pid, unsigned int operations, void *buffer, size_t size);

#define CS_OPS_STATUS 0
#define CS_DEBUGGED 0x10000000u

/* The debugger's scripts write a page's address in nine hex digits. */
#define AUTHORIZABLE_END (64ULL << 30)

bool local_jit_cs_flags(uint32_t *flags) {
    return csops(getpid(), CS_OPS_STATUS, flags, sizeof *flags) == 0;
}

bool local_jit_traced(void) {
    struct kinfo_proc info;
    size_t size = sizeof info;
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
    if (sysctl(mib, 4, &info, &size, NULL, 0) != 0) return false;
    return (info.kp_proc.p_flag & P_TRACED) != 0;
}

/* Stops in the debugger, which prepares the pages and resumes past the instruction. Its answer is
 * in x0: the address it was given, or an error code. */
static uint64_t authorize_with_debugger(void *start, size_t size) {
#if defined(__arm64__)
    register uint64_t x0 __asm__("x0") = (uint64_t)start;
    register uint64_t x1 __asm__("x1") = (uint64_t)size;
    __asm__ volatile("brk #0x69" : "+r"(x0) : "r"(x1) : "memory");
    return x0;
#else
    (void)size;
    return (uint64_t)start;
#endif
}

/* The largest gap seen during the last walk, in bytes. */
static uint64_t last_largest_gap;

/* The lowest page-aligned gap of at least `size` bytes between `from` and `to`, or 0. Also records
 * the largest gap it walked past, which is what a request that does not fit can settle for. */
static uint64_t find_gap(uint64_t from, uint64_t to, size_t size) {
    vm_address_t address = (vm_address_t)from;
    uint64_t cursor = from;
    last_largest_gap = 0;
    for (;;) {
        vm_size_t region_size = 0;
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t object = MACH_PORT_NULL;
        kern_return_t result = vm_region_64(mach_task_self(), &address, &region_size, VM_REGION_BASIC_INFO_64,
                                           (vm_region_info_t)&info, &count, &object);
        uint64_t next = result == KERN_SUCCESS ? (uint64_t)address : to;
        if (next > to) next = to;
        if (next > cursor) {
            uint64_t gap = next - cursor;
            if (gap > last_largest_gap) last_largest_gap = gap;
            if (gap >= size) return cursor;
        }
        if (result != KERN_SUCCESS || (uint64_t)address >= to) return 0;
        cursor = (uint64_t)address + region_size;
        address = (vm_address_t)cursor;
    }
}

/* Maps read-execute where the debugger can authorize it. */
static void *map_executable(size_t *size, size_t min_size) {
    void *exec = mmap(NULL, *size, PROT_READ | PROT_EXEC, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (exec != MAP_FAILED) {
        if ((uint64_t)exec + *size <= AUTHORIZABLE_END) return exec;
        /* iOS placed it out of the debugger's reach, which with extended virtual addressing it
         * often does, and a hint lower is not always taken: place it exactly instead. */
        munmap(exec, *size);
    }

    uint64_t gap = find_gap(4ULL << 30, AUTHORIZABLE_END, *size);
    if (gap == 0) {
        /* Settle for the largest gap there is, when it is still worth having: how much room is left
         * below the limit depends on everything else this launch mapped. */
        size_t largest = (size_t)(last_largest_gap >> 20 << 20);
        if (largest == 0 || largest < min_size) return MAP_FAILED;
        *size = largest;
        gap = find_gap(4ULL << 30, AUTHORIZABLE_END, *size);
        if (gap == 0) return MAP_FAILED;
    }
    return mmap((void *)gap, *size, PROT_READ | PROT_EXEC, MAP_PRIVATE | MAP_ANON | MAP_FIXED, -1, 0);
}

local_region_status local_region_map(size_t size, size_t min_size, local_region *out) {
    size_t page = (size_t)getpagesize();
    size = (size + page - 1) / page * page;
    if (size < min_size) return LOCAL_REGION_TOO_SMALL;

    void *exec = map_executable(&size, min_size);
    if (exec == MAP_FAILED) return LOCAL_REGION_NO_ROOM;
    out->executable = exec;
    out->writable = NULL;
    out->size = size;
    return LOCAL_REGION_OK;
}

local_region_status local_region_finish(local_region *region, bool ask_debugger) {
    void *exec = region->executable;
    size_t size = region->size;

    if (ask_debugger) {
        if ((uint64_t)exec + size > AUTHORIZABLE_END) {
            munmap(exec, size);
            return LOCAL_REGION_REFUSED;
        }
        if (authorize_with_debugger(exec, size) != (uint64_t)exec) {
            munmap(exec, size);
            return LOCAL_REGION_REFUSED;
        }
    }

    /* A writable alias of the same pages, via vm_remap rather than mach_vm_remap, whose header the
     * iOS SDK refuses; on arm64 they take the same 64-bit addresses. FALSE shares the pages. */
    vm_address_t write = 0;
    vm_prot_t current = 0;
    vm_prot_t maximum = 0;
    kern_return_t result = vm_remap(mach_task_self(), &write, size, 0, VM_FLAGS_ANYWHERE,
                                    mach_task_self(), (vm_address_t)exec, FALSE,
                                    &current, &maximum, VM_INHERIT_NONE);
    if (result != KERN_SUCCESS) {
        munmap(exec, size);
        return LOCAL_REGION_REMAP_FAILED;
    }
    if (mprotect((void *)write, size, PROT_READ | PROT_WRITE) != 0) {
        int saved = errno;
        munmap((void *)write, size);
        munmap(exec, size);
        errno = saved;
        return LOCAL_REGION_PROTECT_FAILED;
    }
    region->writable = (void *)write;
    return LOCAL_REGION_OK;
}

bool local_region_test(local_region *region) {
#if defined(__arm64__)
    static const uint32_t code[] = {0x52800540u, 0xd65f03c0u}; /* mov w0, #42; ret */
    if (region->writable == NULL) return false;
    memcpy(region->writable, code, sizeof code);
    sys_icache_invalidate(region->executable, sizeof code);
    int (*answer)(void) = (int (*)(void))region->executable;
    bool ok = answer() == 42;
    memset(region->writable, 0, sizeof code);
    sys_icache_invalidate(region->executable, sizeof code);
    return ok;
#else
    (void)region;
    return false;
#endif
}

void local_region_free(local_region *region) {
    if (region->writable != NULL) munmap(region->writable, region->size);
    if (region->executable != NULL) munmap(region->executable, region->size);
    region->writable = NULL;
    region->executable = NULL;
    region->size = 0;
}
