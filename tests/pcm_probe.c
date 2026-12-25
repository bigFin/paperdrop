/* SPDX-License-Identifier: GPL-3.0-only */
/* Observe PCM delivered to projectM in the private PipeWire fixture. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <projectM-4/projectM.h>
#include <stdio.h>

void projectm_pcm_add_float(projectm_handle handle, const float *pcm,
                           unsigned int frames, projectm_channels channels)
{
    static void (*next)(projectm_handle, const float *, unsigned int, projectm_channels);
    static float peak;
    static unsigned int calls;
    if (!next) next = dlsym(RTLD_NEXT, "projectm_pcm_add_float");
    unsigned int count = frames * (channels == PROJECTM_STEREO ? 2 : 1);
    for (unsigned int i = 0; i < count; ++i) {
        float sample = pcm[i] < 0 ? -pcm[i] : pcm[i];
        if (sample > peak) peak = sample;
    }
    if (++calls == 12) {
        fprintf(stderr, "fixture pcm %.5f\n", peak);
        calls = 0;
        peak = 0;
    }
    next(handle, pcm, frames, channels);
}
