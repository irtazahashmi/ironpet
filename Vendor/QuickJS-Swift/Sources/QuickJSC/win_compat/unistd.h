/* IronPet: the POSIX names QuickJS takes from <unistd.h>, mapped to the C runtime on Windows. */
#ifndef IRONPET_WIN_UNISTD_H
#define IRONPET_WIN_UNISTD_H

#include <stdio.h>
#include <malloc.h>
#include <io.h>
#include <direct.h>
#include <process.h>
#include <stdlib.h>
#include <stdint.h>
#include <sys/types.h>
#include <sys/stat.h>

#ifndef _SSIZE_T_DEFINED
typedef intptr_t ssize_t;
#define _SSIZE_T_DEFINED
#endif
#ifndef _MODE_T_
typedef unsigned short mode_t;
#define _MODE_T_
#endif

#ifndef S_ISDIR
#define S_ISDIR(m) (((m) & 0xF000) == 0x4000)
#endif
#ifndef S_ISREG
#define S_ISREG(m) (((m) & 0xF000) == 0x8000)
#endif
#ifndef S_ISCHR
#define S_ISCHR(m) (((m) & 0xF000) == 0x2000)
#endif
#ifndef S_ISFIFO
#define S_ISFIFO(m) (((m) & 0xF000) == 0x1000)
#endif
#ifndef S_ISBLK
#define S_ISBLK(m) 0
#endif
#ifndef S_ISLNK
#define S_ISLNK(m) 0
#endif
#ifndef S_ISSOCK
#define S_ISSOCK(m) 0
#endif

#ifndef S_IFIFO
#define S_IFIFO 0x1000
#endif
#ifndef S_IFBLK
#define S_IFBLK 0x6000
#endif

#define popen _popen
#define pclose _pclose
#define lstat stat
#define usleep(us) Sleep((us) / 1000)

#endif
