/* SPDX-License-Identifier: GPL-3.0-only */
/* Give only projectM's create and render calls a known, nonuniform wall clock. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdlib.h>
#include <time.h>

static _Thread_local int controlled;
static _Thread_local unsigned long frame;
static _Thread_local unsigned long milliseconds;

int clock_gettime(clockid_t clock, struct timespec *out)
{
    if (controlled && clock == CLOCK_REALTIME) {
        out->tv_sec = 1000 + milliseconds / 1000;
        out->tv_nsec = (milliseconds % 1000) * 1000000;
        return 0;
    }
    int (*real)(clockid_t, struct timespec *) = dlsym(RTLD_NEXT, "clock_gettime");
    if (!real) abort();
    return real(clock, out);
}

void *projectm_create(void)
{
    void *(*real)(void) = dlsym(RTLD_NEXT, "projectm_create");
    if (!real) abort();
    frame = milliseconds = 0;
    controlled = 1;
    void *result = real();
    controlled = 0;
    return result;
}

void projectm_opengl_render_frame(void *instance)
{
    void (*real)(void *) = dlsym(RTLD_NEXT, "projectm_opengl_render_frame");
    if (!real) abort();
    milliseconds = frame * 23 + (frame % 4) * 4;
    ++frame;
    controlled = 1;
    real(instance);
    controlled = 0;
}
