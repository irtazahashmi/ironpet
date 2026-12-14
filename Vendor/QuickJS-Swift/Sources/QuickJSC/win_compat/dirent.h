/* IronPet: opendir, readdir and closedir on FindFirstFile, for QuickJS on Windows. */
#ifndef IRONPET_WIN_DIRENT_H
#define IRONPET_WIN_DIRENT_H

#include <windows.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>

#define DT_UNKNOWN 0
#define DT_DIR 4
#define DT_REG 8

struct dirent {
    unsigned char d_type;
    char d_name[MAX_PATH * 3];
};

typedef struct DIR {
    HANDLE handle;
    WIN32_FIND_DATAW data;
    int first;
    struct dirent entry;
} DIR;

static inline DIR *opendir(const char *path) {
    wchar_t wide[MAX_PATH + 3];
    DIR *d;
    int n = MultiByteToWideChar(CP_UTF8, 0, path, -1, wide, MAX_PATH);
    if (n <= 0 || n + 2 > MAX_PATH + 3) { errno = ENOENT; return NULL; }
    n--; /* without the terminator */
    if (n > 0 && wide[n - 1] != L'\\' && wide[n - 1] != L'/') wide[n++] = L'\\';
    wide[n++] = L'*';
    wide[n] = 0;
    d = (DIR *)malloc(sizeof *d);
    if (!d) { errno = ENOMEM; return NULL; }
    d->handle = FindFirstFileW(wide, &d->data);
    if (d->handle == INVALID_HANDLE_VALUE) { free(d); errno = ENOENT; return NULL; }
    d->first = 1;
    return d;
}

static inline struct dirent *readdir(DIR *d) {
    if (d->first) {
        d->first = 0;
    } else if (!FindNextFileW(d->handle, &d->data)) {
        return NULL;
    }
    if (WideCharToMultiByte(CP_UTF8, 0, d->data.cFileName, -1, d->entry.d_name, sizeof d->entry.d_name, NULL, NULL) <= 0)
        d->entry.d_name[0] = 0;
    d->entry.d_type = (d->data.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) ? DT_DIR : DT_REG;
    return &d->entry;
}

static inline int closedir(DIR *d) {
    FindClose(d->handle);
    free(d);
    return 0;
}

#endif
