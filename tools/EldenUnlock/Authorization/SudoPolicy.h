// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include <fcntl.h>
#include <unistd.h>
#include <sys/stat.h>
#include <string>

namespace elden_sudo {
constexpr char config[]="/private/etc/pam.d/sudo_local";
constexpr char module[]="/Library/Security/EldenUnlock/pam_elden.so";
constexpr char entry[]="# Managed by EldenUnlock\n"
    "auth       sufficient     /Library/Security/EldenUnlock/pam_elden.so\n";

enum class State { absent, enabled, foreign };
inline bool owned(const char *path, bool directory=false) {
    struct stat st{};
    return lstat(path,&st)==0 && (directory?S_ISDIR(st.st_mode):S_ISREG(st.st_mode)) &&
           st.st_uid==0 && !(st.st_mode&0022);
}
inline bool available() {
    return owned("/Library/Security/EldenUnlock",true) && owned(module) && access(module,X_OK)==0;
}
inline State state(const char *path=config) {
    struct stat st{};
    if(lstat(path,&st)) return errno==ENOENT ? State::absent : State::foreign;
    if(!owned(path) || st.st_size!=sizeof(entry)-1)return State::foreign;
    int fd=open(path,O_RDONLY|O_NOFOLLOW|O_CLOEXEC);
    if(fd<0)return State::foreign;
    char buf[sizeof entry]={};
    ssize_t n=read(fd,buf,sizeof buf);
    close(fd);
    return n==sizeof(entry)-1 && !memcmp(buf,entry,sizeof(entry)-1) ? State::enabled : State::foreign;
}
inline bool configure(bool enable) {
    const auto current=state();
    if(current==State::foreign)return false;
    if(!enable)return current==State::absent || unlink(config)==0;
    if(!available())return false;
    if(current==State::enabled)return true;
    char tmp[]="/private/etc/pam.d/.elden.XXXXXX";
    int fd=mkstemp(tmp);
    if(fd<0)return false;
    bool ok=fchmod(fd,0644)==0 && write(fd,entry,sizeof(entry)-1)==sizeof(entry)-1 && fsync(fd)==0;
    close(fd);
    if(ok)ok=link(tmp,config)==0;
    unlink(tmp);
    return ok;
}
}
