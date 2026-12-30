#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause-Patent
# The Docker API confers administrative access inside the guest. No extra shell.
case "$SSH_ORIGINAL_COMMAND" in
    'docker system dial-stdio') exec /usr/bin/docker system dial-stdio ;;
    elden-poweroff) exec /sbin/poweroff ;;
    *) exit 126 ;;
esac
