/* IronPet: utime for QuickJS on Windows. */
#ifndef IRONPET_WIN_UTIME_H
#define IRONPET_WIN_UTIME_H
#include <sys/utime.h>
#define utime _utime
#define utimbuf _utimbuf
#endif
