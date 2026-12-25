/* SPDX-License-Identifier: GPL-3.0-only */
/* Opt-in fault injection; run only against the private Sway fixture. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <EGL/egl.h>
#include <projectM-4/projectM.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wayland-client.h>

static struct wl_proxy *layer;
static wl_dispatcher_func_t dispatch_layer;
static const void *layer_impl;
static int injected;
static int reject_current;
static EGLDisplay current_display;

static struct {
    projectm_handle handle;
    projectm_preset_switch_failed_event callback;
    void *user;
} switch_callbacks[8];
static unsigned callback_count;
static unsigned smooth_loads;
static bool reject_restore;
static bool track_reopen;
static projectm_handle quarantined_deck;
static projectm_handle reopened_deck;

projectm_handle projectm_create(void)
{
    projectm_handle (*next)(void) = dlsym(RTLD_NEXT, "projectm_create");
    projectm_handle handle = next();
    if (track_reopen && handle) {
        track_reopen = false;
        reopened_deck = handle;
    }
    if (getenv("PD_TEST_DECK_RESOURCES")) {
        if (eglGetCurrentContext() == EGL_NO_CONTEXT) abort();
        if (handle) fprintf(stderr, "fixture resource: deck + %p\n", (void *)handle);
    }
    return handle;
}

void projectm_destroy(projectm_handle instance)
{
    void (*next)(projectm_handle) = dlsym(RTLD_NEXT, "projectm_destroy");
    next(instance);
    if (instance == quarantined_deck) {
        fputs("fixture: quarantined deck destroyed\n", stderr);
        quarantined_deck = NULL;
        track_reopen = true;
    }
    if (getenv("PD_TEST_DECK_RESOURCES")) {
        if (eglGetCurrentContext() == EGL_NO_CONTEXT) abort();
        fprintf(stderr, "fixture resource: deck - %p\n", (void *)instance);
    }
    for (unsigned i = 0; i < callback_count; ++i) {
        if (switch_callbacks[i].handle == instance) {
            switch_callbacks[i] = switch_callbacks[--callback_count];
            break;
        }
    }
}

static void gl_resources(void *caller, const char *kind, char action, int n, const unsigned int *names)
{
    Dl_info info;
    if (!getenv("PD_TEST_DECK_RESOURCES") || !dladdr(caller, &info)) return;
    const char *name = strrchr(info.dli_fname, '/');
    name = name ? name + 1 : info.dli_fname;
    /* Only count compositor resources, not projectM internals. */
    if (strcmp(name, "paperdrop") && strcmp(name, ".paperdrop-wrapped")) return;
    if (eglGetCurrentContext() == EGL_NO_CONTEXT) abort();
    for (int i = 0; i < n; ++i) fprintf(stderr, "fixture resource: %s %c %u\n", kind, action, names[i]);
}

#define GEN_GL(fn, kind) \
    void fn(int n, unsigned int *names) { \
        void (*next)(int, unsigned int *) = dlsym(RTLD_NEXT, #fn); \
        next(n, names); \
        gl_resources(__builtin_return_address(0), kind, '+', n, names); \
    }
#define DEL_GL(fn, kind) \
    void fn(int n, const unsigned int *names) { \
        void (*next)(int, const unsigned int *) = dlsym(RTLD_NEXT, #fn); \
        next(n, names); \
        gl_resources(__builtin_return_address(0), kind, '-', n, names); \
    }
GEN_GL(glGenFramebuffers, "fbo")
DEL_GL(glDeleteFramebuffers, "fbo")
GEN_GL(glGenTextures, "texture")
DEL_GL(glDeleteTextures, "texture")

void projectm_set_preset_switch_failed_event_callback(projectm_handle instance,
                                                      projectm_preset_switch_failed_event callback, void *user)
{
    void (*next)(projectm_handle, projectm_preset_switch_failed_event, void *) =
        dlsym(RTLD_NEXT, "projectm_set_preset_switch_failed_event_callback");
    if (getenv("PD_TEST_FAIL_SMOOTH_LOAD")) {
        if (callback_count == sizeof(switch_callbacks) / sizeof(switch_callbacks[0])) abort();
        switch_callbacks[callback_count].handle = instance;
        switch_callbacks[callback_count].callback = callback;
        switch_callbacks[callback_count++].user = user;
    }
    next(instance, callback, user);
}

static void reject_load(projectm_handle instance, const char *reason)
{
    for (unsigned i = 0; i < callback_count; ++i) {
        if (switch_callbacks[i].handle == instance) {
            switch_callbacks[i].callback("fixture", reason, switch_callbacks[i].user);
            return;
        }
    }
    abort();
}

void projectm_opengl_render_frame(projectm_handle instance)
{
    void (*next)(projectm_handle) = dlsym(RTLD_NEXT, "projectm_opengl_render_frame");
    if (instance == quarantined_deck) fputs("fixture: rendered quarantined deck\n", stderr);
    if (instance == reopened_deck) {
        fputs("fixture: replacement deck drew its first frame\n", stderr);
        reopened_deck = NULL;
    }
    next(instance);
}

void projectm_load_preset_data(projectm_handle instance, const char *data, bool smooth)
{
    void (*next)(projectm_handle, const char *, bool) = dlsym(RTLD_NEXT, "projectm_load_preset_data");
    if (getenv("PD_TEST_PRESET_BYTES")) {
        size_t size = strlen(data);
        uint64_t hash = UINT64_C(14695981039346656037);
        for (size_t i = 0; i < size; ++i) hash = (hash ^ (unsigned char)data[i]) * UINT64_C(1099511628211);
        fprintf(stderr, "fixture source: %zu %016" PRIx64 "\n", size, hash);
    }
    const char *fail_on = getenv("PD_TEST_FAIL_SMOOTH_LOAD");
    const char *also_match_hard = getenv("PD_TEST_FAIL_LOAD_CONTAINS");
    if (reject_restore && !smooth) {
        reject_restore = false;
        quarantined_deck = instance;
        reject_load(instance, "injected first-output restoration failure");
        return;
    }
    if (fail_on && (smooth || (also_match_hard && strstr(data, also_match_hard))) &&
            ++smooth_loads == strtoul(fail_on, NULL, 10)) {
        reject_restore = getenv("PD_TEST_FAIL_RESTORE") != NULL;
        reject_load(instance, "injected second-output load failure");
        return;
    }
    next(instance, data, smooth);
}

int wl_proxy_add_dispatcher(struct wl_proxy *proxy, wl_dispatcher_func_t dispatcher,
                            const void *implementation, void *data)
{
    int (*next)(struct wl_proxy *, wl_dispatcher_func_t, const void *, void *) =
        dlsym(RTLD_NEXT, "wl_proxy_add_dispatcher");
    if (getenv("PD_TEST_CLOSE_LAYER") && !strcmp(wl_proxy_get_class(proxy), "zwlr_layer_surface_v1")) {
        if (injected) {
            fputs("fixture: replacement layer created\n", stderr);
        } else {
            layer = proxy;
            dispatch_layer = dispatcher;
            layer_impl = implementation;
        }
    }
    return next(proxy, dispatcher, implementation, data);
}

EGLBoolean eglMakeCurrent(EGLDisplay display, EGLSurface draw, EGLSurface read, EGLContext ctx)
{
    PFNEGLMAKECURRENTPROC next = dlsym(RTLD_NEXT, "eglMakeCurrent");
    if (reject_current && ctx != EGL_NO_CONTEXT) return EGL_FALSE;
    EGLBoolean result = next(display, draw, read, ctx);
    if (result && ctx != EGL_NO_CONTEXT) current_display = display;
    return result;
}

int wl_display_roundtrip(struct wl_display *display)
{
    int (*next)(struct wl_display *) = dlsym(RTLD_NEXT, "wl_display_roundtrip");
    int result = next(display);
    if (result >= 0 && layer && !injected) {
        injected = 1;
        if (getenv("PD_TEST_REJECT_CURRENT")) {
            if (!eglMakeCurrent(current_display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT)) abort();
            reject_current = 1;
        }
        const struct wl_message message = { "closed", "", NULL };
        union wl_argument args[1] = {{0}};
        fputs("fixture: injected layer closed before roundtrip returned\n", stderr);
        /* A closed layer need not be accompanied by wl_registry.global_remove. */
        dispatch_layer(layer_impl, layer, 1, &message, args);
    }
    return result;
}

EGLDisplay eglGetPlatformDisplay(EGLenum platform, void *native, const EGLAttrib *attrs)
{
    PFNEGLGETPLATFORMDISPLAYPROC next = dlsym(RTLD_NEXT, "eglGetPlatformDisplay");
    if (platform == 0x31DD /* EGL_PLATFORM_SURFACELESS_MESA */ && getenv("PD_TEST_EGL_DEVICE")) {
        return EGL_NO_DISPLAY;
    }
    return next(platform, native, attrs);
}

void glDeleteProgram(unsigned int program)
{
    void (*next)(unsigned int) = dlsym(RTLD_NEXT, "glDeleteProgram");
    if (reject_current) {
        fputs("fixture: invalid GL deletion after make-current failure\n", stderr);
        abort();
    }
    next(program);
}
