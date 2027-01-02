/* SPDX-License-Identifier: BSD-2-Clause-Patent */
/*
 * Minimal freestanding Linux/aarch64 CLI for invoking F2FS_IOC_RESIZE_FS.
 *
 * Build:
 *   aarch64-linux-gnu-gcc -nostdlib -static -O2 -fno-builtin \
 *       -fno-stack-protector -o f2fs-resize f2fs-resize.c
 */

typedef __UINT64_TYPE__ u64;
typedef __INT64_TYPE__ s64;
typedef __UINTPTR_TYPE__ uptr;

/* Linux arm64 UAPI constants (<asm-generic/unistd.h>, <asm/fcntl.h>, f2fs) */
enum {
    LINUX_SYS_IOCTL  = 29,
    LINUX_SYS_OPENAT = 56,
    LINUX_SYS_CLOSE  = 57,
    LINUX_SYS_WRITE  = 64,
    LINUX_SYS_EXIT   = 93,

    LINUX_AT_FDCWD      = -100,
    LINUX_O_RDONLY      = 0,
    LINUX_O_DIRECTORY   = 040000, /* arm64 0x4000 */
    LINUX_EINTR         = 4,

    FD_STDOUT = 1,
    FD_STDERR = 2,
};

#define F2FS_IOC_RESIZE_FS 0x4008f510UL /* _IOW(0xf5, 16, __u64) */
#define PROBE_BLOCK_COUNT  (1ULL << 40) /* > 32-bit F2FS block_t limit */
#define U64_MAX_VAL        (~(u64)0)

static inline s64 sys_call1(s64 nr, s64 a0) {
    register s64 x8 __asm__("x8") = nr;
    register s64 x0 __asm__("x0") = a0;
    __asm__ volatile("svc #0"
                     : "+r"(x0)
                     : "r"(x8)
                     : "memory");
    return x0;
}

static inline s64 sys_call3(s64 nr, s64 a0, s64 a1, s64 a2) {
    register s64 x8 __asm__("x8") = nr;
    register s64 x0 __asm__("x0") = a0;
    register s64 x1 __asm__("x1") = a1;
    register s64 x2 __asm__("x2") = a2;
    __asm__ volatile("svc #0"
                     : "+r"(x0)
                     : "r"(x8), "r"(x1), "r"(x2)
                     : "memory");
    return x0;
}

static inline s64 sys_call4(s64 nr, s64 a0, s64 a1, s64 a2, s64 a3) {
    register s64 x8 __asm__("x8") = nr;
    register s64 x0 __asm__("x0") = a0;
    register s64 x1 __asm__("x1") = a1;
    register s64 x2 __asm__("x2") = a2;
    register s64 x3 __asm__("x3") = a3;
    __asm__ volatile("svc #0"
                     : "+r"(x0)
                     : "r"(x8), "r"(x1), "r"(x2), "r"(x3)
                     : "memory");
    return x0;
}

static s64 raw_write_all(int fd, const char *buf, u64 len) {
    u64 off = 0;
    while (off < len) {
        s64 n = sys_call3(LINUX_SYS_WRITE,
                          (s64)fd,
                          (s64)(uptr)(buf + off),
                          (s64)(len - off));
        if (n < 0) {
            if (n == -LINUX_EINTR) {
                continue;
            }
            return n;
        }
        if (n == 0) {
            break;
        }
        off += (u64)n;
    }
    return (s64)off;
}

struct line_writer {
    int fd;
    u64 used;
    char buf[256];
};

static void lw_init(struct line_writer *w, int fd) {
    w->fd = fd;
    w->used = 0;
}

static __attribute__((noinline)) void lw_flush(struct line_writer *w) {
    if (w->used > 0) {
        (void)raw_write_all(w->fd, w->buf, w->used);
        w->used = 0;
    }
}

static void lw_putc(struct line_writer *w, char ch) {
    if (w->used == sizeof(w->buf)) {
        lw_flush(w);
    }
    w->buf[w->used++] = ch;
}

static __attribute__((noinline)) void lw_puts(struct line_writer *w, const char *s) {
    if (!s) {
        return;
    }
    while (*s != '\0') {
        lw_putc(w, *s++);
    }
}

static void lw_put_u64(struct line_writer *w, u64 val) {
    char rev[20];
    u64 count = 0;
    do {
        rev[count++] = (char)('0' + (val % 10ULL));
        val /= 10ULL;
    } while (val != 0ULL);

    while (count > 0) {
        lw_putc(w, rev[--count]);
    }
}

static int str_matches(const char *a, const char *b) {
    if (!a || !b) {
        return 0;
    }
    while (*a != '\0' && *a == *b) {
        a++;
        b++;
    }
    return (*a == *b);
}

static int parse_positive_u64(const char *text, u64 *out) {
    u64 acc = 0;
    if (!text || *text == '\0') {
        return 0;
    }
    for (const char *p = text; *p != '\0'; p++) {
        if (*p < '0' || *p > '9') {
            return 0;
        }
        u64 digit = (u64)(*p - '0');
        if (acc > (U64_MAX_VAL - digit) / 10ULL) {
            return 0;
        }
        acc = acc * 10ULL + digit;
    }
    if (acc == 0ULL) {
        return 0;
    }
    *out = acc;
    return 1;
}

static const char *kernel_errno_tag(u64 err) {
    switch (err) {
    case 1:   return " (EPERM)";
    case 11:  return " (EAGAIN)";
    case 13:  return " (EACCES)";
    case 22:  return " (EINVAL)";
    case 25:  return " (ENOTTY)";
    case 28:  return " (ENOSPC)";
    case 30:  return " (EROFS)";
    case 117: return " (EFSCORRUPTED)";
    default:  return "";
    }
}

int f2fs_resize_entry(s64 argc, char **argv);

int f2fs_resize_entry(s64 argc, char **argv) {
    struct line_writer w;

    if (argc != 3 || !argv || !argv[1] || !argv[2]) {
        lw_init(&w, FD_STDERR);
        lw_puts(&w, "usage: f2fs-resize <mount_dir> <target_4k_blocks|probe>\n");
        lw_flush(&w);
        return 2;
    }

    const char *mount_dir = argv[1];
    const char *target_arg = argv[2];
    u64 target_blocks = 0;

    if (str_matches(target_arg, "probe")) {
        target_blocks = PROBE_BLOCK_COUNT;
    } else if (!parse_positive_u64(target_arg, &target_blocks)) {
        lw_init(&w, FD_STDERR);
        lw_puts(&w, "f2fs-resize: invalid target block count: ");
        lw_puts(&w, target_arg);
        lw_putc(&w, '\n');
        lw_flush(&w);
        return 2;
    }

    s64 open_res = sys_call4(LINUX_SYS_OPENAT,
                             (s64)LINUX_AT_FDCWD,
                             (s64)(uptr)mount_dir,
                             (s64)(LINUX_O_RDONLY | LINUX_O_DIRECTORY),
                             0);
    if (open_res < 0) {
        u64 err = (u64)0 - (u64)open_res;
        lw_init(&w, FD_STDERR);
        lw_puts(&w, "f2fs-resize: openat ");
        lw_puts(&w, mount_dir);
        lw_puts(&w, " failed: errno ");
        lw_put_u64(&w, err);
        lw_putc(&w, '\n');
        lw_flush(&w);
        return 1;
    }

    s64 ioctl_res = sys_call3(LINUX_SYS_IOCTL,
                              open_res,
                              (s64)(u64)F2FS_IOC_RESIZE_FS,
                              (s64)(uptr)&target_blocks);
    (void)sys_call1(LINUX_SYS_CLOSE, open_res);

    if (ioctl_res == 0) {
        lw_init(&w, FD_STDOUT);
        lw_puts(&w, "f2fs-resize: F2FS_IOC_RESIZE_FS to ");
        lw_put_u64(&w, target_blocks);
        lw_puts(&w, " blocks: done\n");
        lw_flush(&w);
        return 0;
    }

    u64 err = (ioctl_res < 0) ? ((u64)0 - (u64)ioctl_res) : (u64)ioctl_res;
    lw_init(&w, FD_STDERR);
    lw_puts(&w, "f2fs-resize: F2FS_IOC_RESIZE_FS to ");
    lw_put_u64(&w, target_blocks);
    lw_puts(&w, " blocks: errno ");
    lw_put_u64(&w, err);
    lw_puts(&w, kernel_errno_tag(err));
    lw_putc(&w, '\n');
    lw_flush(&w);
    return 1;
}

__asm__(
    ".text\n"
    ".global _start\n"
    ".type _start, %function\n"
    "_start:\n"
    "  mov x29, xzr\n"
    "  ldr x0, [sp]\n"
    "  add x1, sp, #8\n"
    "  bl f2fs_resize_entry\n"
    "  mov x8, #93\n"
    "  svc #0\n"
    "  brk #0\n"
    ".size _start, . - _start\n"
);
