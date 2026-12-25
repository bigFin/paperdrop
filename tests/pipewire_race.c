/* SPDX-License-Identifier: GPL-3.0-only */
/* Fixture only: redirect the library lookup, or pause its stream entry point. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <pipewire/pipewire.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#ifdef STREAM_PROXY
int pw_stream_connect(struct pw_stream *stream, enum pw_direction direction,
                      uint32_t target_id, enum pw_stream_flags flags,
                      const struct spa_pod **params, uint32_t n_params)
{
    __typeof__(&pw_stream_connect) real = dlsym(RTLD_NEXT, "pw_stream_connect");
    if (!real) abort();
    const char *entered = getenv("PD_PW_ENTERED");
    const char *release = getenv("PD_PW_RELEASE");
    if (entered && release) {
        FILE *file = fopen(entered, "wx");
        if (file) {
            const struct pw_properties *properties = pw_stream_get_properties(stream);
            fprintf(file, "%s\n", pw_properties_get(properties, PW_KEY_TARGET_OBJECT));
            fclose(file);
            for (unsigned int i = 0; access(release, F_OK) != 0; ++i) {
                if (i == 1500) abort();
                usleep(20000);
            }
        } else if (errno != EEXIST) abort();
    }
    return real(stream, direction, target_id, flags, params, n_params);
}
#else
void *dlopen(const char *path, int flags)
{
    __typeof__(&dlopen) real = dlsym(RTLD_NEXT, "dlopen");
    if (!real) abort();
    const char *name = path ? strrchr(path, '/') : NULL;
    name = name ? name + 1 : path;
    if (name && strcmp(name, "libpipewire-0.3.so.0") == 0) {
        const char *trace = getenv("PD_PW_DLOPEN_TRACE");
        if (trace) {
            FILE *file = fopen(trace, "a");
            if (!file) abort();
            fprintf(file, "%s\n", path);
            fclose(file);
        }
        if (getenv("PD_PW_DENY_LIBRARY") ||
            (!strchr(path, '/') && getenv("PD_PW_FORCE_FALLBACK"))) return NULL;
        const char *proxy = getenv("PD_PW_STREAM_PROXY");
        if (proxy) return real(proxy, flags);
    }
    return real(path, flags);
}
#endif
