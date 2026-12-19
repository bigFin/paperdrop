/* SPDX-License-Identifier: GPL-3.0-only */
/* Opt-in fault injection; run only against the private Sway fixture. */
#include <dlfcn.h>
#include <EGL/egl.h>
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
