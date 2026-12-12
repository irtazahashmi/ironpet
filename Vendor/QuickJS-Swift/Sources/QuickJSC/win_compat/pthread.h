/* IronPet: the part of POSIX threads QuickJS uses, on the Win32 API. Only included when building for Windows. */
#ifndef IRONPET_WIN_PTHREAD_H
#define IRONPET_WIN_PTHREAD_H

#include <windows.h>
#include <process.h>
#include <stdlib.h>
#include <errno.h>
#include <time.h>

typedef SRWLOCK pthread_mutex_t;
typedef CONDITION_VARIABLE pthread_cond_t;
typedef HANDLE pthread_t;
typedef int pthread_attr_t;
typedef int pthread_mutexattr_t;
typedef int pthread_condattr_t;

#define PTHREAD_MUTEX_INITIALIZER SRWLOCK_INIT
#define PTHREAD_CREATE_DETACHED 1

static inline int pthread_mutex_init(pthread_mutex_t *m, const pthread_mutexattr_t *a) { (void)a; InitializeSRWLock(m); return 0; }
static inline int pthread_mutex_destroy(pthread_mutex_t *m) { (void)m; return 0; }
static inline int pthread_mutex_lock(pthread_mutex_t *m) { AcquireSRWLockExclusive(m); return 0; }
static inline int pthread_mutex_unlock(pthread_mutex_t *m) { ReleaseSRWLockExclusive(m); return 0; }

static inline int pthread_cond_init(pthread_cond_t *c, const pthread_condattr_t *a) { (void)a; InitializeConditionVariable(c); return 0; }
static inline int pthread_cond_destroy(pthread_cond_t *c) { (void)c; return 0; }
static inline int pthread_cond_signal(pthread_cond_t *c) { WakeConditionVariable(c); return 0; }
static inline int pthread_cond_wait(pthread_cond_t *c, pthread_mutex_t *m) {
    return SleepConditionVariableSRW(c, m, INFINITE, 0) ? 0 : EINVAL;
}
/* The deadline is an absolute CLOCK_REALTIME time, as in POSIX. */
static inline int pthread_cond_timedwait(pthread_cond_t *c, pthread_mutex_t *m, const struct timespec *ts) {
    FILETIME ft;
    ULARGE_INTEGER now;
    long long now_ms, deadline_ms, wait;
    GetSystemTimeAsFileTime(&ft);
    now.LowPart = ft.dwLowDateTime;
    now.HighPart = ft.dwHighDateTime;
    now_ms = (long long)(now.QuadPart / 10000ULL) - 11644473600000LL; /* 1601 to 1970 */
    deadline_ms = (long long)ts->tv_sec * 1000 + ts->tv_nsec / 1000000;
    wait = deadline_ms - now_ms;
    if (wait < 0) wait = 0;
    if (SleepConditionVariableSRW(c, m, (DWORD)wait, 0)) return 0;
    return GetLastError() == ERROR_TIMEOUT ? ETIMEDOUT : EINVAL;
}

static inline int pthread_attr_init(pthread_attr_t *a) { *a = 0; return 0; }
static inline int pthread_attr_destroy(pthread_attr_t *a) { (void)a; return 0; }
static inline int pthread_attr_setdetachstate(pthread_attr_t *a, int state) { *a = state; return 0; }

struct ironpet_thread_start { void *(*fn)(void *); void *arg; };
static inline unsigned __stdcall ironpet_thread_main(void *p) {
    struct ironpet_thread_start s = *(struct ironpet_thread_start *)p;
    free(p);
    s.fn(s.arg);
    return 0;
}
/* Threads are only created detached in QuickJS, so the handle is closed at once. */
static inline int pthread_create(pthread_t *t, const pthread_attr_t *a, void *(*fn)(void *), void *arg) {
    struct ironpet_thread_start *s = (struct ironpet_thread_start *)malloc(sizeof *s);
    uintptr_t h;
    (void)a;
    if (!s) return ENOMEM;
    s->fn = fn;
    s->arg = arg;
    h = _beginthreadex(NULL, 0, ironpet_thread_main, s, 0, NULL);
    if (!h) { free(s); return EAGAIN; }
    CloseHandle((HANDLE)h);
    if (t) *t = NULL;
    return 0;
}

#endif
