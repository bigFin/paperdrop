/* SPDX-License-Identifier: GPL-3.0-only */
/* Opt-in fault injection; run only against the private Sway fixture. */
#include <dlfcn.h>
#include <EGL/egl.h>
#include <projectM-4/projectM.h>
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

void projectm_load_preset_data(projectm_handle instance, const char *data, bool smooth)
{
    void (*next)(projectm_handle, const char *, bool) = dlsym(RTLD_NEXT, "projectm_load_preset_data");
    const char *fail_on = getenv("PD_TEST_FAIL_SMOOTH_LOAD");
    if (fail_on && smooth && ++smooth_loads == strtoul(fail_on, NULL, 10)) {
        for (unsigned i = 0; i < callback_count; ++i) {
            if (switch_callbacks[i].handle == instance) {
                switch_callbacks[i].callback("fixture", "injected second-output load failure", switch_callbacks[i].user);
                return;
            }
        }
        abort();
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
