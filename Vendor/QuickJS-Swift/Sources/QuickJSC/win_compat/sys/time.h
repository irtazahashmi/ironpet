/* IronPet: gettimeofday and clock_gettime for QuickJS on Windows. */
#ifndef IRONPET_WIN_SYS_TIME_H
#define IRONPET_WIN_SYS_TIME_H

#include <winsock2.h>
#include <windows.h>
#include <time.h>
#include <malloc.h> /* alloca, which quickjs.c takes from <malloc.h> on Linux only */

#ifndef CLOCK_REALTIME
#define CLOCK_REALTIME 0
#define CLOCK_MONOTONIC 1
#endif

/* struct timeval comes from winsock2.h. */
static inline int gettimeofday(struct timeval *tv, void *tz) {
    FILETIME ft;
    ULARGE_INTEGER t;
    (void)tz;
    GetSystemTimeAsFileTime(&ft);
    t.LowPart = ft.dwLowDateTime;
    t.HighPart = ft.dwHighDateTime;
    t.QuadPart -= 116444736000000000ULL; /* 1601 to 1970, in 100 ns */
    tv->tv_sec = (long)(t.QuadPart / 10000000ULL);
    tv->tv_usec = (long)((t.QuadPart % 10000000ULL) / 10);
    return 0;
}

static inline int clock_gettime(int clock, struct timespec *ts) {
    if (clock == CLOCK_MONOTONIC) {
        LARGE_INTEGER freq, count;
        QueryPerformanceFrequency(&freq);
        QueryPerformanceCounter(&count);
        ts->tv_sec = (time_t)(count.QuadPart / freq.QuadPart);
        ts->tv_nsec = (long)((count.QuadPart % freq.QuadPart) * 1000000000LL / freq.QuadPart);
    } else {
        struct timeval tv;
        gettimeofday(&tv, NULL);
        ts->tv_sec = tv.tv_sec;
        ts->tv_nsec = tv.tv_usec * 1000;
    }
    return 0;
}

#endif
