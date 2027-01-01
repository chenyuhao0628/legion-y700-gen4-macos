// SPDX-License-Identifier: BSD-2-Clause-Patent
// Local interactive sudo only. All other cases defer to the original PAM chain.
#define PAM_SM_AUTH
#include <security/pam_appl.h>
#include <security/pam_modules.h>
#include <libproc.h>
#include <sys/proc_info.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>
#include <fcntl.h>
#include <grp.h>
#include <pwd.h>
#include <stdio.h>
#include <string.h>
#include <signal.h>
#include <errno.h>
#include <stdlib.h>
#include <time.h>

static const char center_app[]="/Applications/EldenCenter.app/Contents/Helpers/EldenUnlock";
static const char legacy_app[]="/Applications/EldenUnlock.app/Contents/MacOS/EldenUnlock";
static const char *resolve_unlock_ui_path(void) {
    return access(center_app, X_OK)==0 ? center_app : legacy_app;
}
static const char *item(pam_handle_t *p,int key) {
    const void *v=NULL;
    return pam_get_item(p,key,&v)==PAM_SUCCESS && v ? (const char *)v : "";
}

static int local_terminal(void) {
    pid_t pid=getppid();
    for (int i=0; i<20 && pid>1; ++i) {
        char path[PROC_PIDPATHINFO_MAXSIZE]={0};
        struct proc_bsdinfo info;
        if(proc_pidpath(pid,path,sizeof path)<=0) return 0;
        if(!strcmp(path,"/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal") ||
           !strcmp(path,"/Applications/iTerm.app/Contents/MacOS/iTerm2")) return 1;
        if(strstr(path,"/sshd") || strstr(path,"/tmux")) return 0;
        if(proc_pidinfo(pid,PROC_PIDTBSDINFO,0,&info,sizeof info)!=sizeof info) return 0;
        pid=info.pbi_ppid;
    }
    return 0;
}

static int exchange(int fd, uid_t uid, gid_t gid, const char *tty) {
    struct sockaddr_un addr={0};
    addr.sun_family=AF_UNIX;
    strlcpy(addr.sun_path,"/var/run/org.elden.unlock.sock",sizeof addr.sun_path);
    uid_t owner; gid_t group;
    int yes=1;
    struct timeval tv={2,0};
    if(setsockopt(fd,SOL_SOCKET,SO_NOSIGPIPE,&yes,sizeof yes) ||
       setsockopt(fd,SOL_SOCKET,SO_RCVTIMEO,&tv,sizeof tv) ||
       setsockopt(fd,SOL_SOCKET,SO_SNDTIMEO,&tv,sizeof tv) ||
       connect(fd,(struct sockaddr *)&addr,sizeof addr) ||
       getpeereid(fd,&owner,&group) || owner!=0) return PAM_IGNORE;
    char msg[160], reply=0;
    int n=snprintf(msg,sizeof msg,"{\"cmd\":\"sudo_begin\",\"uid\":%u,\"terminal\":\"%s\"}\n",uid,tty);
    if(n<1 || (size_t)n>=sizeof msg || write(fd,msg,n)!=n || read(fd,&reply,1)!=1 || reply!='?')
        return PAM_IGNORE;
    // Only the daemon may approve. The unprivileged window never receives this
    // file descriptor and its exit status cannot authenticate the caller.
    pid_t parent=getpid(), child=fork();
    if(child<0) return PAM_IGNORE;
    if(!child) {
        close(fd);
        if(geteuid()==0 && (setgroups(1,&gid) || setgid(gid) || setuid(uid))) _exit(1);
        if(getuid()!=uid || geteuid()!=uid || getgid()!=gid || getegid()!=gid || getppid()!=parent) _exit(1);
        if(chdir("/") || setsid()<0) _exit(1);
        int nullfd=open("/dev/null",O_RDWR);
        if(nullfd<0) _exit(1);
        for(int i=0;i<3;i++) if(dup2(nullfd,i)<0) _exit(1);
        for(int i=getdtablesize()-1;i>=3;--i) close(i);
        const char *ui_path=resolve_unlock_ui_path();
        char *args[]={(char*)ui_path,"--sudo",NULL};
        char *env[]={"PATH=/usr/bin:/bin","LANG=zh_CN.UTF-8",NULL};
        execve(ui_path,args,env);
        _exit(1);
    }
    int result=PAM_IGNORE;
    const time_t until=time(NULL)+55;
    while(time(NULL)<until) {
        ssize_t r=read(fd,&reply,1);
        if(r==1 && reply=='Y') result=PAM_SUCCESS;
        if(r>=0 || (errno!=EAGAIN && errno!=EINTR)) break;
        if(waitpid(child,NULL,WNOHANG)==child) return PAM_IGNORE;
    }
    // Never leave a prompt behind if the daemon went away.
    if(waitpid(child,NULL,WNOHANG)==0) {
        kill(child,SIGKILL);
        while(waitpid(child,NULL,0)<0 && errno==EINTR) {}
    }
    return result;
}

int pam_sm_authenticate(pam_handle_t *p,int flags,int argc,const char **argv) {
    // macOS sudo sets PAM_SILENT even for an interactive terminal. We emit no
    // PAM conversation messages. Require the caller's own foreground tty.
    (void)flags; (void)argc; (void)argv;
    if (strcmp(item(p,PAM_SERVICE),"sudo") || !local_terminal()) return PAM_IGNORE;
    if (*item(p,PAM_RUSER) && strcmp(item(p,PAM_RUSER),item(p,PAM_USER))) return PAM_IGNORE;
    const char *tty=item(p,PAM_TTY);
    if(!strncmp(tty,"/dev/",5)) tty+=5;
    if(strncmp(tty,"ttys",4) || strlen(tty)>12 || !tty[4] || strspn(tty+4,"0123456789")!=strlen(tty+4)) return PAM_IGNORE;
    struct stat console,bin,term;
    struct passwd user, *found=NULL;
    char buf[16384],device[32];
    snprintf(device,sizeof device,"/dev/%s",tty);
    if(getpwnam_r(item(p,PAM_USER),&user,buf,sizeof buf,&found) || !found || user.pw_uid<501 ||
       stat("/dev/console",&console) || console.st_uid!=user.pw_uid ||
       lstat(device,&term) || !S_ISCHR(term.st_mode) || term.st_uid!=user.pw_uid ||
       lstat(resolve_unlock_ui_path(),&bin) || !S_ISREG(bin.st_mode) || bin.st_uid!=0 || (bin.st_mode&0022)) return PAM_IGNORE;
    int terminal=open("/dev/tty",O_RDONLY|O_NOCTTY);
    if(terminal<0) return PAM_IGNORE;
    int front=tcgetpgrp(terminal)==getpgrp();
    close(terminal);
    if(!front) return PAM_IGNORE;
    int fd=socket(AF_UNIX,SOCK_STREAM,0);
    if(fd<0)return PAM_IGNORE;
    int result=exchange(fd,user.pw_uid,user.pw_gid,tty);
    close(fd);
    return result;
}

int pam_sm_setcred(pam_handle_t *p,int flags,int argc,const char **argv) {
    (void)p; (void)flags; (void)argc; (void)argv;
    return PAM_IGNORE;
}
