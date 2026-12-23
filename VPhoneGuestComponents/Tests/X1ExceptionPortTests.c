// cloudOS 27 delivers the exceptions of a contained task only to a port made
// as an exception port, so the port launchdhook installs must be of that type.
// The Mach boundary is mocked; the port itself is also made once for real.
#include <assert.h>
#include <mach/mach.h>
#include <mach-o/loader.h>
#include <pthread.h>
#include <stdio.h>
#include <unistd.h>

enum { originalPort = 41, exceptionPort = 42, privilegedPort = 43 };

static kern_return_t constructResult;
static kern_return_t registrationResult;
static int threadResult;
static uint32_t constructedFlags;
static unsigned constructions, registrations, threads;
static mach_port_t registeredPort;
static unsigned originalReleases, droppedSends, droppedReceives;

static const struct mach_header *testExecuteHeader(void) {
    static const struct mach_header header = {
        .cputype = CPU_TYPE_ARM64, .cpusubtype = 12};
    return &header;
}

static kern_return_t testSpecialPort(host_t host, int node, int which,
    mach_port_t *port) {
    (void)host; (void)node; (void)which;
    *port = privilegedPort;
    return KERN_SUCCESS;
}

static kern_return_t testHostPorts(host_t host, exception_mask_t mask,
    exception_mask_t *masks, mach_msg_type_number_t *count, mach_port_t *ports,
    exception_behavior_t *behaviors, thread_state_flavor_t *flavors) {
    assert(host == privilegedPort && mask == EXC_MASK_BAD_INSTRUCTION);
    *count = 1;
    masks[0] = mask;
    ports[0] = originalPort;
    behaviors[0] = (exception_behavior_t)(EXCEPTION_DEFAULT | MACH_EXCEPTION_CODES);
    flavors[0] = 0;
    return KERN_SUCCESS;
}

static kern_return_t testConstruct(ipc_space_t task, mach_port_options_t *options,
    mach_port_context_t context, mach_port_name_t *name) {
    assert(task == mach_task_self() && context == 0);
    constructions++;
    constructedFlags = options->flags;
    if (constructResult == KERN_SUCCESS) *name = exceptionPort;
    return constructResult;
}

static kern_return_t testRegister(task_t task, exception_mask_t mask,
    mach_port_t port, exception_behavior_t behavior, thread_state_flavor_t flavor) {
    assert(task == mach_task_self() && mask == EXC_MASK_BAD_INSTRUCTION);
    assert(behavior == (exception_behavior_t)(EXCEPTION_DEFAULT | MACH_EXCEPTION_CODES));
    assert(flavor == 0);
    registrations++;
    registeredPort = port;
    return registrationResult;
}

static int testThread(pthread_t *thread, const pthread_attr_t *attributes,
    void *(*start)(void *), void *argument) {
    (void)attributes; (void)start;
    assert((uintptr_t)argument == exceptionPort);
    threads++;
    *thread = pthread_self();
    return threadResult;
}

static int testDetach(pthread_t thread) {
    (void)thread;
    return 0;
}

static kern_return_t testDeallocate(ipc_space_t task, mach_port_name_t port) {
    assert(task == mach_task_self() && port != exceptionPort);
    originalReleases += port == originalPort;
    return KERN_SUCCESS;
}

static kern_return_t testModRefs(ipc_space_t task, mach_port_name_t port,
    mach_port_right_t right, mach_port_delta_t delta) {
    assert(task == mach_task_self() && port == exceptionPort && delta == -1);
    droppedSends += right == MACH_PORT_RIGHT_SEND;
    droppedReceives += right == MACH_PORT_RIGHT_RECEIVE;
    return KERN_SUCCESS;
}

static kern_return_t constructForReal(uint32_t flags, mach_port_t *port) {
    mach_port_options_t options = {.flags = flags};
    return mach_port_construct(mach_task_self(), &options, 0, port);
}

static kern_return_t dropForReal(mach_port_t port, mach_port_right_t right) {
    return mach_port_mod_refs(mach_task_self(), port, right, -1);
}

#define _NSGetMachExecuteHeader testExecuteHeader
#define getpid() 1
#define fork() (-1) // A failed probe selects lowering on every host.
#define host_get_special_port testSpecialPort
#define host_get_exception_ports testHostPorts
#define mach_port_construct testConstruct
#define task_set_exception_ports testRegister
#define pthread_create testThread
#define pthread_detach testDetach
#define mach_port_deallocate testDeallocate
#define mach_port_mod_refs testModRefs
#include "../LaunchHook/VPhoneX1Exception.c"

boolean_t mach_exc_server(mach_msg_header_t *request, mach_msg_header_t *reply) {
    (void)request; (void)reply;
    return FALSE;
}

kern_return_t mach_exception_raise(mach_port_t port, mach_port_t thread,
    mach_port_t task, exception_type_t exception, mach_exception_data_t code,
    mach_msg_type_number_t codeCount) {
    (void)port; (void)thread; (void)task; (void)exception; (void)code;
    (void)codeCount;
    return KERN_FAILURE;
}

static void install(void) {
    vp_original_exception_port = vp_exception_port = MACH_PORT_NULL;
    constructions = registrations = threads = 0;
    originalReleases = droppedSends = droppedReceives = 0;
    registeredPort = MACH_PORT_NULL;
    vp_x1_exception_install();
    assert(constructions == 1);
}

static void checkDisposed(void) {
    assert(vp_exception_port == MACH_PORT_NULL);
    assert(vp_original_exception_port == MACH_PORT_NULL);
    assert(originalReleases == 1);
}

int main(void) {
    install();
    assert((constructedFlags & MPO_PORT_TYPE_MASK) == MPO_EXCEPTION_PORT);
    assert((constructedFlags & MPO_INSERT_SEND_RIGHT) != 0);
    assert(threads == 1 && registrations == 1);
    assert(registeredPort == exceptionPort && vp_exception_port == exceptionPort);
    assert(vp_original_exception_port == originalPort && originalReleases == 0);

    constructResult = KERN_INVALID_ARGUMENT;
    install();
    assert(threads == 0 && registrations == 0);
    assert(droppedSends == 0 && droppedReceives == 0);
    checkDisposed();
    constructResult = KERN_SUCCESS;

    threadResult = EAGAIN;
    install();
    assert(registrations == 0 && droppedSends == 1 && droppedReceives == 1);
    checkDisposed();
    threadResult = 0;

    registrationResult = KERN_DENIED;
    install();
    assert(registrations == 1 && droppedSends == 1 && droppedReceives == 1);
    checkDisposed();

    // The running kernel must accept these options, hand out both rights and
    // let vp_dispose_exception_service drop them again.
    mach_port_t port = MACH_PORT_NULL;
    mach_port_type_t type = 0;
    assert(constructForReal(constructedFlags, &port) == KERN_SUCCESS);
    assert(mach_port_type(mach_task_self(), port, &type) == KERN_SUCCESS);
    assert((type & MACH_PORT_TYPE_SEND_RECEIVE) == MACH_PORT_TYPE_SEND_RECEIVE);
    assert(dropForReal(port, MACH_PORT_RIGHT_SEND) == KERN_SUCCESS);
    assert(dropForReal(port, MACH_PORT_RIGHT_RECEIVE) == KERN_SUCCESS);
    assert(mach_port_type(mach_task_self(), port, &type) == KERN_INVALID_NAME);

    puts("X1ExceptionPortTests: port type, registration and failure cleanup passed");
    return 0;
}
