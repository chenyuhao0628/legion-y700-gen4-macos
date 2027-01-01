// SPDX-License-Identifier: BSD-2-Clause-Patent
// Minimal arm64 Linux PID 1. No shell, writable disk, network or dynamic loader.
// Linux asm-generic/unistd.h and linux/reboot.h. Refuse to run outside PID 1.
.section .text
.global _start
_start:
    mov x8, #172                 // getpid
    svc #0
    cmp x0, #1
    b.ne refuse
    mov x0, #1
    adr x1, message
    mov x2, #(end_message-message)
    mov x8, #64                  // write stdout (console=hvc0)
    svc #0
    ldr w0, =0xfee1dead
    ldr w1, =672274793
    ldr w2, =0x4321fedc          // LINUX_REBOOT_CMD_POWER_OFF
    mov x3, #0
    mov x8, #142                 // reboot inside the Linux guest
    svc #0
    // PID 1 must never exit. Leave the console available if PSCI failed.
wait:
    mov x0, #0
    mov x1, #0
    mov x2, #0
    mov x3, #0
    mov x4, #0
    mov x8, #73                  // ppoll with no descriptors and no timeout
    svc #0
    b wait
refuse:
    mov x0, #1
    mov x8, #93
    svc #0
message:
    .ascii "ELDEN_GUEST_PID1_OK\n"
end_message:
