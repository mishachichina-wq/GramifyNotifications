#ifndef GN_SERVICE_H
#define GN_SERVICE_H
#include <sys/file.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>
#include <stdio.h>
#include <time.h>
#define GN_APP_LOCK "/var/mobile/Library/Caches/gn-app-v18.lock"
#define GN_SERVICE_LOCK "/var/mobile/Library/Caches/gn-service-v18.lock"
#define GN_APP_EVENT "com.gramifynotifications.app.open.v18"
#define GN_STATUS "/var/mobile/Library/Caches/GramifyService.log"
static inline int GNOpenLock(const char *path) {
    int fd=open(path,O_RDWR|O_CREAT|O_NOFOLLOW,0600);
    if(fd<0) return -1;
    struct stat s;
    if(fstat(fd,&s)||!S_ISREG(s.st_mode)||s.st_uid!=501||(s.st_mode&077)) {close(fd);errno=EPERM;return -1;}
    if(fcntl(fd,F_SETFD,FD_CLOEXEC)<0){close(fd);return -1;}
    return fd;
}
// Fail closed if unable to inspect the normal app marker.
static inline int GNAppAbsent(void) {
    int fd=GNOpenLock(GN_APP_LOCK);
    if(fd<0) return 0;
    int freeLock=flock(fd,LOCK_EX|LOCK_NB)==0;
    if(freeLock) flock(fd,LOCK_UN);
    close(fd);return freeLock;
}
// Only fixed, non-sensitive status strings are passed here. Bounded file.
static inline void GNStatus(const char *message) {
    int fd=open(GN_STATUS,O_WRONLY|O_CREAT|O_APPEND|O_NOFOLLOW,0600);
    if(fd<0)return;
    struct stat s;
    if(fstat(fd,&s)||!S_ISREG(s.st_mode)||s.st_uid!=501||(s.st_mode&077)){close(fd);return;}
    if(flock(fd,LOCK_EX|LOCK_NB)!=0){close(fd);return;}
    if(s.st_size>65536) ftruncate(fd,0);
    char line[256]; int n=snprintf(line,sizeof(line),"%ld %s\n",(long)time(NULL),message);
    if(n>0 && n<(int)sizeof(line)) (void)write(fd,line,(size_t)n);
    close(fd);
}
#endif
