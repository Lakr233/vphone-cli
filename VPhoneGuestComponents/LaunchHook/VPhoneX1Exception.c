#include "VPhoneX1Exception.h"
#include "VPhoneX1Emulation.h"
#include "VPhoneX1Lowering.h"
#include "mach_exc.h"
#include "mach_excServer.h"

#include <mach-o/loader.h>
#include <mach-o/dyld.h>
#include <mach/arm/thread_status.h>
#include <mach/host_special_ports.h>
#include <mach/mach.h>
#include <mach/thread_act.h>
#include <ptrauth.h>
#include <errno.h>
#include <pthread.h>
#include <setjmp.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

extern const struct mach_header *_NSGetMachExecuteHeader(void);

static mach_port_t vp_original_exception_port = MACH_PORT_NULL;
static mach_port_t vp_exception_port = MACH_PORT_NULL;
static bool vp_enable_x1_lowering = false;
// Batching lowers PAuth_LR pairs found next to any fault, CPA ones included,
// which is safe only when no PAuth_LR word can run natively.
static bool vp_batch_pauth_pairs = false;
static bool vp_enable_simd_emulation = false;
static sigjmp_buf vp_probe_jump;
// The single exception-server thread owns these: the faulting page with the
// pages on either side, and the faulting page as it will be written back.
static uint32_t *vp_page_window = NULL;
static uint32_t *vp_page_lowered = NULL;
static vm_size_t vp_page_buffer_size = 0;

__attribute__((naked, noinline, used))
static void vp_probe_pauth_lr(void) {
    // Preserve LR because the probe has no matching X1 authentication.
    __asm__ volatile(
        "mov x9, x30\n"
        ".long 0xDAC1A7FE\n" // PACIBSPPC
        "mov x30, x9\n"
        "ret\n"
    );
}

__attribute__((naked, noinline, used))
static uintptr_t vp_probe_cpa(uintptr_t unused, uintptr_t base,
    uintptr_t offset) {
    __asm__ volatile(
        ".long 0x9A022020\n" // ADDPT x0, x1, x2
        "ret\n"
    );
}

__attribute__((naked, noinline, used))
static void vp_probe_gfni(void) {
    __asm__ volatile(
        "movi v0.16b, #0\n"
        "movi v1.16b, #0\n"
        ".long 0x00201820\n" // Apple GF2P8AFFINEQB v0, v1
        ".long 0x00201C20\n" // Apple GF2P8MULB v0, v1
        "ret\n"
    );
}

typedef struct {
    bool task_suspended;
    thread_act_array_t threads;
    mach_msg_type_number_t count;
    unsigned char *suspended;
} VPStoppedTarget;

static bool vp_suspend_target(mach_port_t task, mach_port_t faulting_thread,
    VPStoppedTarget *stopped) {
    memset(stopped, 0, sizeof(*stopped));

    // task_suspend closes the thread-creation race while execute is removed.
    if (task != mach_task_self()) {
        if (task_suspend(task) != KERN_SUCCESS) return false;
        stopped->task_suspended = true;
        return true;
    }

    // launchd cannot task_suspend itself while serving the exception.
    if (task_threads(task, &stopped->threads, &stopped->count) != KERN_SUCCESS)
        return false;
    stopped->suspended = calloc(stopped->count, sizeof(*stopped->suspended));
    if (stopped->suspended == NULL) return false;

    mach_port_t server_thread = mach_thread_self();
    bool complete = true;
    for (mach_msg_type_number_t index = 0; index < stopped->count; index++) {
        mach_port_t candidate = stopped->threads[index];
        if (candidate == faulting_thread || candidate == server_thread) continue;
        if (thread_suspend(candidate) == KERN_SUCCESS)
            stopped->suspended[index] = 1;
        else
            complete = false;
    }
    mach_port_deallocate(mach_task_self(), server_thread);
    return complete;
}

static void vp_resume_target(mach_port_t task, VPStoppedTarget *stopped) {
    if (stopped->task_suspended) (void)task_resume(task);
    if (stopped->threads != NULL) {
        for (mach_msg_type_number_t index = 0; index < stopped->count; index++) {
            if (stopped->suspended != NULL && stopped->suspended[index])
                thread_resume(stopped->threads[index]);
            mach_port_deallocate(mach_task_self(), stopped->threads[index]);
        }
        vm_deallocate(mach_task_self(), (vm_address_t)stopped->threads,
            stopped->count * sizeof(*stopped->threads));
    }
    free(stopped->suspended);
    memset(stopped, 0, sizeof(*stopped));
}

static bool vp_is_x1_launchd(void) {
    const struct mach_header *header = _NSGetMachExecuteHeader();
    uint32_t subtype = (uint32_t)header->cpusubtype & ~CPU_SUBTYPE_MASK;
    return header->cputype == CPU_TYPE_ARM64 && subtype == 12;
}

static void vp_read_neighbour(mach_port_t task, vm_address_t address,
    bool exists, vm_size_t size, uint32_t *words) {
    vm_size_t read = 0;
    if (!exists || vm_read_overwrite(task, address, size, (vm_address_t)words,
            &read) != KERN_SUCCESS || read != size) {
        // Zero is UDF, which pairs with nothing.
        memset(words, 0, size);
    }
}

// Every first execution of an X1 site costs one exception, served one at a
// time in launchd. A standalone binary such as locationd or each job's
// xpcproxy runs tens of thousands of sites as it starts, which kept this
// server saturated for the first minute of boot and starved processes
// past their watchdogs. One private copy can carry every site on the page
// that pairs up as code, so later sites on it never fault. Called with the
// target stopped, so the page cannot change between read and write.
typedef enum {
    VP_PAGE_UNREADABLE,
    VP_PAGE_READY,
    VP_PAGE_CHANGED,
} VPPageState;

static VPPageState vp_prepare_page(mach_port_t task, vm_address_t page,
    vm_address_t pc, uint32_t fault_word, uint32_t replacement) {
    vm_size_t page_size = vm_page_size;
    if (vp_page_window == NULL || vp_page_buffer_size != page_size) {
        return VP_PAGE_UNREADABLE;
    }
    size_t words = page_size / sizeof(uint32_t);
    uint32_t *faulting = vp_page_window + words;
    vm_size_t read = 0;
    if (vm_read_overwrite(task, page, page_size, (vm_address_t)faulting,
            &read) != KERN_SUCCESS || read != page_size) {
        return VP_PAGE_UNREADABLE;
    }
    size_t index = (size_t)(pc - page) / sizeof(uint32_t);
    if (faulting[index] != fault_word) return VP_PAGE_CHANGED;
    // Neighbouring pages only supply the other half of a pair.
    vp_read_neighbour(task, page - page_size, page >= page_size, page_size,
        vp_page_window);
    vp_read_neighbour(task, page + page_size, page + 2 * page_size > page,
        page_size, faulting + words);
    memcpy(vp_page_lowered, faulting, page_size);
    vp_page_lowered[index] = replacement;
    (void)vp_x1_lower_paired_page(vp_page_window, 3 * words, words, words,
        vp_page_lowered);
    return VP_PAGE_READY;
}

static bool vp_patch_fault(mach_port_t thread, mach_port_t task,
    const mach_exception_data_t code, mach_msg_type_number_t code_count) {
    if (code_count != 2) return false;

    arm_thread_state64_t state;
    mach_msg_type_number_t state_count = ARM_THREAD_STATE64_COUNT;
    if (thread_get_state(thread, ARM_THREAD_STATE64, (thread_state_t)&state,
            &state_count) != KERN_SUCCESS) return false;
    // The remote thread owns the PC signature; inspect a stripped copy.
    arm_thread_state64_ptrauth_strip(state);
    vm_address_t pc = (vm_address_t)arm_thread_state64_get_pc(state);
    if ((pc & 3) != 0) return false;

    uint32_t fault_word = (uint32_t)code[1];
    uint32_t replacement;
    if (!vp_x1_lower_instruction(fault_word, &replacement)) return false;

    uint32_t current = 0;
    vm_size_t read = 0;
    kern_return_t result = vm_read_overwrite(task, pc, sizeof(current),
        (vm_address_t)&current, &read);
    if (result != KERN_SUCCESS || read != sizeof(current) ||
        (current != fault_word && current != replacement)) {
        return false;
    }
    if (current == replacement) {
        return true;
    }

    // Stop peer threads while the private page is writable and non-executable.
    VPStoppedTarget stopped;
    if (!vp_suspend_target(task, thread, &stopped)) {
        vp_resume_target(task, &stopped);
        return false;
    }
    vm_size_t page_size = vm_page_size;
    vm_address_t page = pc & ~(page_size - 1);
    // Without batching or a readable page, lower the faulting word alone.
    vm_address_t write_address = pc;
    vm_offset_t write_data = (vm_offset_t)&replacement;
    mach_msg_type_number_t write_size = sizeof(replacement);
    VPPageState page_state = vp_batch_pauth_pairs ?
        vp_prepare_page(task, page, pc, fault_word, replacement) :
        VP_PAGE_UNREADABLE;
    if (page_state == VP_PAGE_CHANGED) {
        // The word changed after the first read. Write nothing and let the
        // thread run what is there now; an X1 word faults again.
        vp_resume_target(task, &stopped);
        return true;
    }
    if (page_state == VP_PAGE_READY) {
        write_address = page;
        write_data = (vm_offset_t)vp_page_lowered;
        write_size = (mach_msg_type_number_t)page_size;
    }
    result = vm_protect(task, page, page_size, false,
        VM_PROT_COPY | VM_PROT_READ | VM_PROT_WRITE);
    if (result == KERN_SUCCESS) {
        result = vm_write(task, write_address, write_data, write_size);
    }
    kern_return_t protected = vm_protect(task, page, page_size, false,
        VM_PROT_READ | VM_PROT_EXECUTE);
    if (result == KERN_SUCCESS && protected == KERN_SUCCESS) {
        vm_machine_attribute_val_t cache = MATTR_VAL_CACHE_FLUSH;
        result = vm_machine_attribute(task, page, page_size, MATTR_CACHE, &cache);
    } else if (result == KERN_SUCCESS) {
        result = protected;
    }
    vp_resume_target(task, &stopped);
    return result == KERN_SUCCESS;
}

static bool vp_emulate_simd_fault(mach_port_t thread, mach_port_t task,
    const mach_exception_data_t code, mach_msg_type_number_t code_count) {
    if (code_count != 2) return false;
    uint32_t fault_word = (uint32_t)code[1];
    if (!vp_x1_is_emulated_simd_instruction(fault_word)) return false;

    arm_thread_state64_t state;
    mach_msg_type_number_t state_count = ARM_THREAD_STATE64_COUNT;
    if (thread_get_state(thread, ARM_THREAD_STATE64, (thread_state_t)&state,
            &state_count) != KERN_SUCCESS) return false;

    arm_thread_state64_t stripped = state;
    arm_thread_state64_ptrauth_strip(stripped);
    vm_address_t pc = (vm_address_t)arm_thread_state64_get_pc(stripped);
    if ((pc & 3) != 0) return false;

    uint32_t current = 0;
    vm_size_t read = 0;
    kern_return_t result = vm_read_overwrite(task, pc, sizeof(current),
        (vm_address_t)&current, &read);
    if (result != KERN_SUCCESS || read != sizeof(current) ||
        current != fault_word) {
        return false;
    }

    arm_neon_state64_t neon;
    mach_msg_type_number_t neon_count = ARM_NEON_STATE64_COUNT;
    if (thread_get_state(thread, ARM_NEON_STATE64, (thread_state_t)&neon,
            &neon_count) != KERN_SUCCESS) return false;

    uint8_t vregs[32][16];
    memcpy(vregs, neon.__v, sizeof(vregs));
    if (!vp_x1_emulate_simd_instruction(fault_word, vregs)) return false;
    memcpy(neon.__v, vregs, sizeof(vregs));

    arm_thread_state64_t self_state;
    mach_msg_type_number_t self_count = ARM_THREAD_STATE64_COUNT;
    if (thread_convert_thread_state(thread, THREAD_CONVERT_THREAD_STATE_TO_SELF,
            ARM_THREAD_STATE64, (thread_state_t)&state, state_count,
            (thread_state_t)&self_state, &self_count) != KERN_SUCCESS) {
        return false;
    }
    void *next_pc = ptrauth_sign_unauthenticated((void *)(uintptr_t)(pc + 4),
        ptrauth_key_function_pointer, 0);
    arm_thread_state64_set_pc_fptr(self_state, next_pc);

    arm_thread_state64_t target_state;
    mach_msg_type_number_t target_count = ARM_THREAD_STATE64_COUNT;
    if (thread_convert_thread_state(thread,
            THREAD_CONVERT_THREAD_STATE_FROM_SELF, ARM_THREAD_STATE64,
            (thread_state_t)&self_state, self_count,
            (thread_state_t)&target_state, &target_count) != KERN_SUCCESS) {
        return false;
    }

    if (thread_set_state(thread, ARM_NEON_STATE64, (thread_state_t)&neon,
            neon_count) != KERN_SUCCESS) return false;
    return thread_set_state(thread, ARM_THREAD_STATE64,
        (thread_state_t)&target_state, target_count) == KERN_SUCCESS;
}

static kern_return_t vp_forward(mach_port_t thread, mach_port_t task,
    exception_type_t exception, mach_exception_data_t code,
    mach_msg_type_number_t code_count) {
    if (vp_original_exception_port == MACH_PORT_NULL) return KERN_FAILURE;
    return mach_exception_raise(vp_original_exception_port, thread, task,
        exception, code, code_count);
}

kern_return_t catch_mach_exception_raise(mach_port_t port, mach_port_t thread,
    mach_port_t task, exception_type_t exception, mach_exception_data_t code,
    mach_msg_type_number_t code_count) {
    (void)port;
    kern_return_t result = KERN_FAILURE;
    if (exception == EXC_BAD_INSTRUCTION &&
        ((vp_enable_x1_lowering && vp_patch_fault(thread, task, code, code_count)) ||
         (vp_enable_simd_emulation && vp_emulate_simd_fault(thread, task, code, code_count)))) {
        result = KERN_SUCCESS;
    } else {
        result = vp_forward(thread, task, exception, code, code_count);
    }
    // mach_msg_server destroys moved rights only when the callback fails.
    if (result == KERN_SUCCESS) {
        mach_port_deallocate(mach_task_self(), thread);
        mach_port_deallocate(mach_task_self(), task);
    }
    return result;
}

kern_return_t catch_mach_exception_raise_state(mach_port_t port,
    exception_type_t exception, const mach_exception_data_t code,
    mach_msg_type_number_t code_count, int *flavor,
    const thread_state_t old_state, mach_msg_type_number_t old_count,
    thread_state_t new_state, mach_msg_type_number_t *new_count) {
    (void)port; (void)exception; (void)code; (void)code_count; (void)flavor;
    (void)old_state; (void)old_count; (void)new_state; (void)new_count;
    return KERN_FAILURE;
}

kern_return_t catch_mach_exception_raise_state_identity(mach_port_t port,
    mach_port_t thread, mach_port_t task, exception_type_t exception,
    mach_exception_data_t code, mach_msg_type_number_t code_count, int *flavor,
    thread_state_t old_state, mach_msg_type_number_t old_count,
    thread_state_t new_state, mach_msg_type_number_t *new_count) {
    (void)port; (void)thread; (void)task; (void)exception; (void)code;
    (void)code_count; (void)flavor; (void)old_state; (void)old_count;
    (void)new_state; (void)new_count;
    return KERN_FAILURE;
}

static void *vp_exception_server(void *opaque) {
    mach_port_t port = (mach_port_t)(uintptr_t)opaque;
    (void)mach_msg_server(mach_exc_server, 8192, port, 0);
    return NULL;
}

static void vp_probe_sigill(int signal) {
    (void)signal;
    siglongjmp(vp_probe_jump, 1);
}

enum {
    VP_CAP_NATIVE_PAUTH_LR = 1u << 0,
    VP_CAP_NATIVE_GFNI = 1u << 1,
    VP_CAP_NATIVE_CPA = 1u << 2,
};

// Returns whether the probe ran; when it did not, every feature reads as
// missing.
static bool vp_probe_native_capabilities(bool *native_pauth_lr,
    bool *native_cpa, bool *native_gfni) {
    *native_pauth_lr = false;
    *native_cpa = false;
    *native_gfni = false;
    // Probe in a child; any setup or wait failure selects compatibility.
    int result_pipe[2];
    if (pipe(result_pipe) != 0) return false;
    pid_t child = fork();
    if (child < 0) {
        close(result_pipe[0]);
        close(result_pipe[1]);
        return false;
    }
    if (child == 0) {
        close(result_pipe[0]);
        struct sigaction action = {0};
        action.sa_handler = vp_probe_sigill;
        sigemptyset(&action.sa_mask);
        if (sigaction(SIGILL, &action, NULL) != 0) _exit(2);
        unsigned char caps = 0;
        if (sigsetjmp(vp_probe_jump, 1) == 0) {
            vp_probe_pauth_lr();
            caps |= VP_CAP_NATIVE_PAUTH_LR;
        }
        if (sigsetjmp(vp_probe_jump, 1) == 0) {
            uintptr_t marker = 0;
            (void)vp_probe_cpa(0, (uintptr_t)&marker, 0);
            caps |= VP_CAP_NATIVE_CPA;
        }
        if (sigsetjmp(vp_probe_jump, 1) == 0) {
            vp_probe_gfni();
            caps |= VP_CAP_NATIVE_GFNI;
        }
        (void)write(result_pipe[1], &caps, sizeof(caps));
        _exit(0);
    }

    close(result_pipe[1]);
    unsigned char caps = 0;
    ssize_t bytes;
    do {
        bytes = read(result_pipe[0], &caps, sizeof(caps));
    } while (bytes < 0 && errno == EINTR);
    close(result_pipe[0]);

    int status = 0;
    pid_t waited;
    do {
        waited = waitpid(child, &status, 0);
    } while (waited < 0 && errno == EINTR);
    bool reaped = waited == child || (waited < 0 && errno == ECHILD);
    if (bytes != sizeof(caps) || !reaped) return false;
    *native_pauth_lr = (caps & VP_CAP_NATIVE_PAUTH_LR) != 0;
    *native_cpa = (caps & VP_CAP_NATIVE_CPA) != 0;
    *native_gfni = (caps & VP_CAP_NATIVE_GFNI) != 0;
    return true;
}

static void vp_allocate_page_buffers(void) {
    vm_size_t page_size = vm_page_size;
    uint32_t *window = malloc(3 * page_size);
    uint32_t *lowered = malloc(page_size);
    if (window == NULL || lowered == NULL) {
        // Without them each fault lowers only its own word.
        free(window);
        free(lowered);
        return;
    }
    vp_page_window = window;
    vp_page_lowered = lowered;
    vp_page_buffer_size = page_size;
}

static void vp_dispose_exception_service(void) {
    mach_port_t port = vp_exception_port;
    vp_exception_port = MACH_PORT_NULL;
    if (port != MACH_PORT_NULL) {
        // The receive right is immovable, not guarded, so it can still go.
        (void)mach_port_mod_refs(
            mach_task_self(), port, MACH_PORT_RIGHT_SEND, -1);
        (void)mach_port_mod_refs(
            mach_task_self(), port, MACH_PORT_RIGHT_RECEIVE, -1);
    }
    if (vp_original_exception_port != MACH_PORT_NULL) {
        mach_port_deallocate(mach_task_self(), vp_original_exception_port);
        vp_original_exception_port = MACH_PORT_NULL;
    }
    // No exception reached the server: its port was never installed.
    free(vp_page_window);
    free(vp_page_lowered);
    vp_page_window = NULL;
    vp_page_lowered = NULL;
    vp_page_buffer_size = 0;
}

void vp_x1_exception_install(void) {
    if (getpid() != 1 || !vp_is_x1_launchd()) return;
    bool native_pauth_lr = false;
    bool native_cpa = false;
    bool native_gfni = false;
    bool probed = vp_probe_native_capabilities(
        &native_pauth_lr, &native_cpa, &native_gfni);
    vp_enable_x1_lowering = !native_pauth_lr || !native_cpa;
    vp_batch_pauth_pairs = probed && !native_pauth_lr;
    vp_enable_simd_emulation = !native_gfni;
    if (!vp_enable_x1_lowering && !vp_enable_simd_emulation) return;

    mach_port_t host = mach_host_self();
    mach_port_t privileged = MACH_PORT_NULL;
    if (host_get_special_port(host, HOST_LOCAL_NODE, HOST_PRIV_PORT,
            &privileged) != KERN_SUCCESS) return;

    exception_mask_t masks[EXC_TYPES_COUNT];
    mach_port_t ports[EXC_TYPES_COUNT];
    exception_behavior_t behaviors[EXC_TYPES_COUNT];
    thread_state_flavor_t flavors[EXC_TYPES_COUNT];
    mach_msg_type_number_t count = EXC_TYPES_COUNT;
    kern_return_t result = host_get_exception_ports(privileged,
        EXC_MASK_BAD_INSTRUCTION, masks, &count, ports, behaviors, flavors);
    if (result != KERN_SUCCESS || count != 1 ||
        (masks[0] & EXC_MASK_BAD_INSTRUCTION) == 0 ||
        behaviors[0] != (exception_behavior_t)(
            EXCEPTION_DEFAULT | MACH_EXCEPTION_CODES)) {
        if (result == KERN_SUCCESS) {
            for (mach_msg_type_number_t i = 0; i < count; i++) {
                if (ports[i] != MACH_PORT_NULL)
                    mach_port_deallocate(mach_task_self(), ports[i]);
            }
        }
        mach_port_deallocate(mach_task_self(), privileged);
        mach_port_deallocate(mach_task_self(), host);
        return;
    }

    vp_original_exception_port = ports[0];
    // For a task with containment.ipc, such as calaccessd, cloudOS 27 delivers
    // exceptions only to a port of this type. An ordinary port is refused at
    // each exception, and the task dies on its first X1 instruction.
    mach_port_options_t options = {
        .flags = MPO_EXCEPTION_PORT | MPO_INSERT_SEND_RIGHT,
    };
    result = mach_port_construct(mach_task_self(), &options, 0,
        &vp_exception_port);
    pthread_t server;
    if (result == KERN_SUCCESS) {
        if (vp_batch_pauth_pairs) vp_allocate_page_buffers();
        result = pthread_create(&server, NULL, vp_exception_server,
            (void *)(uintptr_t)vp_exception_port);
        if (result == 0) {
            pthread_detach(server);
        }
    }
    if (result == KERN_SUCCESS) {
        // Spawn hooks propagate this action; unsupported faults are forwarded.
        result = task_set_exception_ports(
            mach_task_self(),
            EXC_MASK_BAD_INSTRUCTION,
            vp_exception_port,
            EXCEPTION_DEFAULT | MACH_EXCEPTION_CODES,
            0
        );
    }
    if (result != KERN_SUCCESS) vp_dispose_exception_service();
    mach_port_deallocate(mach_task_self(), privileged);
    mach_port_deallocate(mach_task_self(), host);
}
