// SPDX-License-Identifier: BSD-2-Clause-Patent
// Manual Y700 launch only. No service registration, automatic retries, or setuid bit.
// Detach from the terminal before the VMM installs its signal handlers. The tablet's
// USB console has no controlling terminal for nohup, and uses Ctrl-C between commands.
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#define BASE "/Library/EldenDocker"

int main(int argc, char **argv)
{
    if (getuid() || geteuid() || argc != 3 || (strcmp(argv[2], "1024") && strcmp(argv[2], "2048"))) {
        fputs("usage: spawn-guest owner-uid 1024|2048\n", stderr);
        return 2;
    }
    const char *uid = argv[1];
    if (!*uid || strlen(uid) > 5 || strspn(uid, "0123456789") != strlen(uid) ||
        atoi(uid) < 500 || atoi(uid) >= 65534)
        return 2;
    char owner[32];
    snprintf(owner, sizeof owner, "SUDO_UID=%s", uid);
    char *env[] = {"PATH=/usr/bin:/bin:/usr/sbin:/sbin", "HOME=/var/root", owner, NULL};
    umask(0077);
    const char *machine = access(BASE "/bin/elden-init", X_OK) == 0
        ? BASE "/instance/machine" : BASE "/machine";
    if (chdir(machine) || !freopen("/dev/null", "r", stdin))
        return 1;
    int fd = open("console.log", O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0600);
    if (fd < 0)
        return 1;
    pid_t child = fork();
    if (child < 0)
        return 1;
    if (child) {
        close(fd);
        printf("%ld\n", (long)child);
        return 0;
    }
    if (setsid() < 0 || dup2(fd, STDOUT_FILENO) < 0 || dup2(fd, STDERR_FILENO) < 0)
        _exit(126);
    close(fd);
    // Keep automatic idle sleep from interrupting disk I/O only while this VM is up.
    execle("/usr/bin/caffeinate", "caffeinate", "-i", BASE "/bin/erhai-virt", "-s", "-c", "4",
           "-m", argv[2], "Image", "docker.img", (char *)NULL, env);
    dprintf(STDERR_FILENO, "caffeinate: %s\n", strerror(errno));
    _exit(127);
}
