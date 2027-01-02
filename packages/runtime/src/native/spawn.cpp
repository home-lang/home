// Bun's own process spawning, for builds without Bun's native objects.
//
// With `-Denable_jsc` these symbols come from Bun's compiled bindings. Other
// builds compile the same sources here. They only need `root.h` for its
// platform macros, so those are set below and the WebKit headers stay out.
#define BUN__ROOT__H

#if defined(__linux__)
#define HOME_OS_LINUX 1
#else
#define HOME_OS_LINUX 0
#endif
#if defined(__APPLE__)
#define HOME_OS_DARWIN 1
#else
#define HOME_OS_DARWIN 0
#endif
#if defined(__FreeBSD__)
#define HOME_OS_FREEBSD 1
#else
#define HOME_OS_FREEBSD 0
#endif
#if defined(__ANDROID__)
#define HOME_OS_ANDROID 1
#else
#define HOME_OS_ANDROID 0
#endif
#if defined(_WIN32)
#define HOME_OS_WINDOWS 1
#else
#define HOME_OS_WINDOWS 0
#endif
#define OS(NAME) HOME_OS_##NAME

#include <algorithm>
#include <cerrno>
#include <climits>
#include <cstddef>
#include <cstdint>

#if !OS(WINDOWS)
#include <pthread.h>
#include <sys/types.h>
#include <unistd.h>
#endif

#if OS(LINUX)
#include <sys/syscall.h>

#ifndef __NR_close_range
#define __NR_close_range 436
#endif

extern "C" ssize_t bun_close_range(unsigned int start, unsigned int end, unsigned int flags)
{
    return syscall(__NR_close_range, start, end, flags);
}
#endif

#include "../../upstream/src/jsc/bindings/bun-spawn.cpp"
#include "../../upstream/src/jsc/bindings/spawn.cpp"
