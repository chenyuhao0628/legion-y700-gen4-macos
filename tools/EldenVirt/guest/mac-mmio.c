// SPDX-License-Identifier: BSD-2-Clause-Patent
// Developer Mac only. Run the real ARM64 guest through the tablet's MMIO and virtio code.
#define __STDC_WANT_LIB_EXT1__ 1
#include <vmnet/vmnet.h>
static vmnet_return_t test_read(interface_ref, struct vmpktdesc *, int *);
static vmnet_return_t test_write(interface_ref, struct vmpktdesc *, int *);
#define vmnet_read test_read
#define vmnet_write test_write
#define main elden_tablet_main
#define ELDEN_GUNYAH_ABI "mac-test-only"
#include "erhai-virt.c"
#undef main
#undef vmnet_write
#undef vmnet_read
#include "test-link.h"
#include <Hypervisor/Hypervisor.h>
#include <sys/mman.h>
#include <libfdt.h>
#define CHECK(expr)                                                                                                          \
    do {                                                                                                                     \
        int result_ = (int)(expr);                                                                                           \
        if (result_ != 0) {                                                                                                  \
            fprintf(stderr, "%s failed: 0x%x\n", #expr, result_);                                                            \
            exit(1);                                                                                                         \
        }                                                                                                                    \
    } while (0)
static _Atomic unsigned traps, irqs;
static pthread_mutex_t power = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t changed = PTHREAD_COND_INITIALIZER;
static unsigned cpus, created;
static atomic_bool poweroff;
static struct {
    hv_vcpu_t id;
    uint64_t entry, context;
    bool stopped;
} cores[4];
static void irq_test(struct device *d)
{
    ++irqs;
    CHECK(hv_gic_set_spi(32 + GUEST_VIRTIO_SPI + (unsigned)(d - devices), true));
}
static uint64_t get(hv_vcpu_t cpu, hv_reg_t reg)
{
    uint64_t val = 0;
    CHECK(hv_vcpu_get_reg(cpu, reg, &val));
    return val;
}
static bool psci_call(hv_vcpu_t cpu)
{
    const uint32_t id = (uint32_t)get(cpu, HV_REG_X0);
    uint64_t value = ~0ull;
    switch (id) {
    case 0x84000000:
        value = 0x10000;
        break;
    case 0x84000002: // PSCI CPU_OFF
        return false;
    case 0xc4000003: { // PSCI CPU_ON (64-bit)
        uint64_t target = get(cpu, HV_REG_X1);
        pthread_mutex_lock(&power);
        if (target >= cpus)
            value = (uint64_t)-2;
        else if (cores[target].entry)
            value = (uint64_t)-4;
        else {
            cores[target].entry = get(cpu, HV_REG_X2);
            cores[target].context = get(cpu, HV_REG_X3);
            pthread_cond_broadcast(&changed);
            value = 0;
        }
        pthread_mutex_unlock(&power);
        break;
    }
    case 0x84000008:
        pthread_mutex_lock(&power);
        poweroff = true;
        pthread_cond_broadcast(&changed);
        pthread_mutex_unlock(&power);
        return false;
    case 0x8400000a: {
        const uint32_t function = (uint32_t)get(cpu, HV_REG_X1);
        if (function == 0x84000000 || function == 0x84000008 || function == 0x8400000a ||
            function == 0x84000002 || function == 0xc4000003)
            value = 0;
        break;
    }
    }
    CHECK(hv_vcpu_set_reg(cpu, HV_REG_X0, value));
    return true;
}
static void run(hv_vcpu_t cpu, hv_vcpu_exit_t *reason)
{
    while (!poweroff) {
        CHECK(hv_vcpu_run(cpu));
        if (reason->reason == HV_EXIT_REASON_CANCELED && poweroff)
            return;
        const uint64_t esr = reason->exception.syndrome;
        const uint64_t addr = reason->exception.physical_address;
        const unsigned ec = esr >> 26;
        if (reason->reason == HV_EXIT_REASON_EXCEPTION && ec == 0x16) {
            if (!psci_call(cpu))
                return;
            continue;
        }
        uint64_t pc = get(cpu, HV_REG_PC);
        if (reason->reason == HV_EXIT_REASON_EXCEPTION && ec == 0x24 && (esr & (1u << 24))) {
            const bool store = esr & (1u << 6);
            hv_reg_t reg = (hv_reg_t)((esr >> 16) & 31);
            const unsigned width = 1 << ((esr >> 22) & 3);
            if (!((addr >= GUEST_UART && addr < GUEST_UART + 4096) ||
                  (addr >= GUEST_VIRTIO && addr < GUEST_VIRTIO + 4096 * device_count))) {
                fprintf(stderr, "Unexpected MMIO %llx\n", addr);
                exit(1);
            }
            ++traps;
            const uint64_t value = mmio(addr, store, store && reg != 31 ? get(cpu, reg) : 0, width);
            if (!store && reg != 31)
                CHECK(hv_vcpu_set_reg(cpu, reg, value));
        } else if (reason->reason == HV_EXIT_REASON_EXCEPTION && ec == 0x18 && ((esr >> 20) & 3) == 2 &&
                   ((esr >> 14) & 7) == 0 && ((esr >> 10) & 15) < 3) {
            // No virtual hardware debug registers (Linux clear_os_lock).
            hv_reg_t reg = (hv_reg_t)((esr >> 5) & 31);
            if ((esr & 1) && reg != 31)
                CHECK(hv_vcpu_set_reg(cpu, reg, 0));
        } else if (reason->reason == HV_EXIT_REASON_EXCEPTION && ec == 1) {
            // WFI/WFE, when not already handled by Apple's in-kernel GIC.
        } else {
            fprintf(stderr, "CPU exit %u, syndrome %llx, address %llx, pc %llx\n", reason->reason, esr, addr, pc);
            exit(1);
        }
        CHECK(hv_vcpu_set_reg(cpu, HV_REG_PC, pc + 4));
    }
}
static void *run_core(void *arg)
{
    const unsigned index = (unsigned)(uintptr_t)arg;
    hv_vcpu_t cpu;
    hv_vcpu_exit_t *reason;
    CHECK(hv_vcpu_create(&cpu, &reason, NULL));
    CHECK(hv_vcpu_set_sys_reg(cpu, HV_SYS_REG_MPIDR_EL1, 0x80000000 | index));
    pthread_mutex_lock(&power);
    cores[index].id = cpu;
    // Finish the GIC topology before any processor executes guest code.
    ++created;
    pthread_cond_broadcast(&changed);
    while ((created != cpus || !cores[index].entry) && !poweroff)
        pthread_cond_wait(&changed, &power);
    CHECK(hv_vcpu_set_reg(cpu, HV_REG_PC, cores[index].entry));
    CHECK(hv_vcpu_set_reg(cpu, HV_REG_X0, cores[index].context));
    CHECK(hv_vcpu_set_reg(cpu, HV_REG_CPSR, 0x3c5));
    pthread_mutex_unlock(&power);
    run(cpu, reason);
    pthread_mutex_lock(&power);
    cores[index].stopped = true;
    while (!poweroff)
        pthread_cond_wait(&changed, &power);
    pthread_mutex_unlock(&power);
    CHECK(hv_vcpu_destroy(cpu));
    return NULL;
}
int main(int argc, char **argv)
{
    if (argc != 5 ||
        (strcmp(argv[1], "first") && strcmp(argv[1], "docker") && strcmp(argv[1], "ssh") &&
         strcmp(argv[1], "link") && strcmp(argv[1], "vsock")))
        return 2;
    alarm(300);
    signal(SIGPIPE, SIG_IGN);
    bool first = !strcmp(argv[1], "first");
    cpus = first ? 1 : 4;
    if (first ? strcmp(argv[4], "512") : (strcmp(argv[4], "1024") && strcmp(argv[4], "2048")))
        return 2;
    uint64_t memory = (uint64_t)atoi(argv[4]) << 20;
    uint64_t total = memory + SHARED;
    const uint64_t image_limit = 32ull << 20;
    uint8_t *space = mmap(NULL, total, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (space == MAP_FAILED)
        fail("guest memory", 0);
    int fd = open(argv[2], O_RDONLY);
    struct stat st;
    if (fd < 0 || fstat(fd, &st) || st.st_size < 64 || (uint64_t)st.st_size > image_limit ||
        read(fd, space, st.st_size) != st.st_size || memcmp(space + 56, "ARM\x64", 4) || load(space + 8, 8) ||
        load(space + 16, 8) > image_limit)
        return 2;
    close(fd);
    const uint64_t footprint = load(space + 16, 8) > (uint64_t)st.st_size ? load(space + 16, 8) : (uint64_t)st.st_size;
    const uint64_t dtb = (footprint + 0x1fffff) & ~0x1fffffull;
    open_disk(argv[3], first);
    bool online = !strcmp(argv[1], "ssh");
    bool link = !strcmp(argv[1], "link");
    socket_mode = !strcmp(argv[1], "vsock");
    device_count = (online || socket_mode || link) ? DEVICES : NET;
    shared = (struct region){space + memory, GUEST_RAM + memory, SHARED};
    CHECK(pipe(wake));
    CHECK(fcntl(wake[1], F_SETFL, O_NONBLOCK));
    setup_devices(first, irq_test);
    if (online)
        net_open();
    if (link)
        test_net_open();
    if (socket_mode && !vs_listen(&devices[NET], &locks[NET]))
        fail("private socket", 0);
    CHECK(hv_vm_create(NULL));
    CHECK(hv_vm_map(space, GUEST_RAM, memory, HV_MEMORY_READ | HV_MEMORY_WRITE | HV_MEMORY_EXEC));
    CHECK(hv_vm_map(space + memory, GUEST_RAM + memory, SHARED, HV_MEMORY_READ | HV_MEMORY_WRITE));
    hv_gic_config_t config = hv_gic_config_create();
    const uint32_t dist = 0x8000000, redist = 0x8200000;
    CHECK(hv_gic_config_set_distributor_base(config, dist));
    CHECK(hv_gic_config_set_redistributor_base(config, redist));
    CHECK(hv_gic_create(config));
    os_release(config);
    size_t ds, rs;
    CHECK(hv_gic_get_distributor_size(&ds));
    CHECK(hv_gic_get_redistributor_size(&rs));
    uint8_t seed[32];
    arc4random_buf(seed, sizeof seed);
    char cmd[320];
    snprintf(cmd, sizeof cmd,
             "earlycon=uart8250,mmio32,%#llx console=hvc0 root=/dev/vda rootwait %s elden.epoch=%lld elden.test=%s %s",
             GUEST_UART, first ? "ro" : "rw", (long long)time(NULL), argv[1], socket_mode ? "elden.transport=vsock" : "");
    uint8_t *tree = space + dtb;
    if (!guest_tree(tree, 16384, memory, SHARED, SM8750_GUNYAH_SHARED_LABEL, cpus, device_count, cmd, seed))
        return 2;
    // Supply only the Apple GIC addresses. Leave the guest memory/pool
    // description exactly as it is in the native VMM.
    CHECK(fdt_open_into(tree, tree, TREE_ROOM));
    uint32_t gic[] = {0, htonl(dist), 0, htonl(ds), 0, htonl(redist), 0, htonl(rs * cpus)};
    CHECK(fdt_setprop(tree, fdt_path_offset(tree, "/interrupt-controller"), "reg", gic, sizeof gic));
    CHECK(fdt_pack(tree));
    pthread_t workers[4];
    cores[0].entry = GUEST_RAM;
    cores[0].context = GUEST_RAM + dtb;
    if (socket_mode && !vs_start())
        fail("worker", 0);
    for (uintptr_t i = 0; i < cpus; ++i)
        CHECK(pthread_create(&workers[i], NULL, run_core, (void *)i));
    pthread_mutex_lock(&power);
    while (!poweroff)
        pthread_cond_wait(&changed, &power);
    for (unsigned i = 0; i < cpus; ++i)
        if (!cores[i].stopped)
            CHECK(hv_vcpus_exit(&cores[i].id, 1));
    pthread_mutex_unlock(&power);
    for (unsigned i = 0; i < cpus; ++i)
        CHECK(pthread_join(workers[i], NULL));
    if (socket_mode)
        vs_stop();
    CHECK(hv_vm_destroy());
    printf("MAC_MMIO_GUEST_STOPPED mmio=%u irqs=%u cpus=%u\n", traps, irqs, cpus);
    return 0;
}
