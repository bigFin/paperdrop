/* SPDX-License-Identifier: GPL-3.0-only */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <inttypes.h>
#include <pipewire/pipewire.h>
#include <spa/param/audio/format-utils.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <sys/stat.h>
#include <unistd.h>

#define PW_FUNCTIONS(X) \
    X(pw_init) X(pw_deinit) X(pw_main_loop_new) X(pw_main_loop_get_loop) \
    X(pw_main_loop_destroy) X(pw_context_new) X(pw_context_connect) \
    X(pw_context_destroy) X(pw_core_disconnect) X(pw_proxy_destroy) \
    X(pw_properties_new) X(pw_stream_new) X(pw_stream_add_listener) \
    X(pw_stream_connect) X(pw_stream_destroy) X(pw_stream_dequeue_buffer) \
    X(pw_stream_queue_buffer)

struct api {
#define MEMBER(fn) __typeof__(&fn) fn;
    PW_FUNCTIONS(MEMBER)
#undef MEMBER
};

extern unsigned int pd_audio_app_match(const char *name, const char *candidate);
extern bool pd_audio_app_prefer(unsigned int rank, uint64_t serial,
                               unsigned int best_rank, uint64_t best_serial);

enum { ring_frames = 8192 };
struct app_capture {
    pthread_t thread;
    atomic_bool stop;
    pthread_mutex_t pcm_lock;
    float pcm[ring_frames][2];
    size_t head, count;
    bool streaming;
    char *name;
};

struct session;
struct entry {
    struct entry *next;
    struct session *session;
    struct pw_proxy *proxy;
    struct spa_hook hook;
    uint32_t id, client;
    uint64_t serial;
    unsigned int rank;
    bool node, playback;
};

struct session {
    struct app_capture *app;
    struct api *api;
    struct pw_core *core;
    struct pw_registry *registry;
    struct pw_stream *stream;
    struct spa_hook core_hook, registry_hook, stream_hook;
    struct entry *entries;
    uint32_t target;
    int sync;
    bool dirty, synced, dead, stream_failed;
};

static void *open_library(void)
{
    const char *soname = "libpipewire-0.3.so.0";
    void *lib = dlopen(soname, RTLD_LAZY | RTLD_LOCAL);
    if (lib) return lib;
    char *dirs = getenv("PATH") ? strdup(getenv("PATH")) : NULL;
    if (!dirs) return NULL;
    char *next = dirs, *dir;
    while ((dir = strsep(&next, ":"))) {
        char *candidate = NULL;
        if (asprintf(&candidate, "%s/pw-record", *dir ? dir : ".") < 0) break;
        struct stat st;
        const bool executable = access(candidate, X_OK) == 0 && stat(candidate, &st) == 0 && S_ISREG(st.st_mode);
        char *resolved = executable ? realpath(candidate, NULL) : NULL;
        free(candidate);
        if (!resolved) continue;
        char *last = strrchr(resolved, '/');
        if (last) {
            *last = '\0';
            char *path = NULL;
            if (asprintf(&path, "%s/../lib/%s", resolved, soname) >= 0) {
                lib = dlopen(path, RTLD_LAZY | RTLD_LOCAL);
                free(path);
            }
        }
        free(resolved);
        break;
    }
    free(dirs);
    return lib;
}

static const char *prop(const struct spa_dict *props, const char *key)
{
    const char *value = props ? spa_dict_lookup(props, key) : NULL;
    return value ? value : "";
}

static uint64_t number(const char *text, uint64_t missing)
{
    if (!*text || strspn(text, "0123456789") != strlen(text)) return missing;
    errno = 0;
    unsigned long long n = strtoull(text, NULL, 10);
    return errno ? missing : n;
}

static unsigned int rank(const struct session *s, const struct spa_dict *props, bool node)
{
    const char *name = s->app->name;
    unsigned int best = pd_audio_app_match(name, prop(props, PW_KEY_APP_NAME));
    unsigned int binary = pd_audio_app_match(name, prop(props, PW_KEY_APP_PROCESS_BINARY));
    if (binary > best) best = binary;
    unsigned int nodename = node ? pd_audio_app_match(name, prop(props, PW_KEY_NODE_NAME)) : 0;
    return nodename > best ? nodename : best;
}

static void clear_pcm(struct app_capture *app, bool streaming)
{
    pthread_mutex_lock(&app->pcm_lock);
    app->streaming = streaming;
    app->head = app->count = 0;
    pthread_mutex_unlock(&app->pcm_lock);
}

static void close_stream(struct session *s)
{
    clear_pcm(s->app, false);
    if (s->stream) {
        spa_hook_remove(&s->stream_hook);
        s->api->pw_stream_destroy(s->stream);
        s->stream = NULL;
    }
    s->target = PW_ID_ANY;
}

static void node_info(void *data, const struct pw_node_info *info)
{
    struct entry *e = data;
    if (!(info->change_mask & PW_NODE_CHANGE_MASK_PROPS) || !info->props) return;
    const char *media = prop(info->props, PW_KEY_MEDIA_CLASS);
    if (*media && strcmp(media, "Stream/Output/Audio") != 0) {
        e->playback = false;
        if (e->session->target == e->id) close_stream(e->session);
    }
    const uint64_t client = number(prop(info->props, PW_KEY_CLIENT_ID), e->client);
    e->client = client < PW_ID_ANY ? (uint32_t)client : PW_ID_ANY;
    e->rank = rank(e->session, info->props, true);
    e->session->dirty = true;
}

static void client_info(void *data, const struct pw_client_info *info)
{
    struct entry *e = data;
    if (!(info->change_mask & PW_CLIENT_CHANGE_MASK_PROPS) || !info->props) return;
    e->rank = rank(e->session, info->props, false);
    e->session->dirty = true;
}

static const struct pw_node_events node_events = { PW_VERSION_NODE_EVENTS, .info = node_info };
static const struct pw_client_events client_events = { PW_VERSION_CLIENT_EVENTS, .info = client_info };

static void global(void *data, uint32_t id, uint32_t permissions, const char *type,
                   uint32_t version, const struct spa_dict *props)
{
    (void)permissions;
    struct session *s = data;
    const bool node = strcmp(type, PW_TYPE_INTERFACE_Node) == 0;
    if (!node && strcmp(type, PW_TYPE_INTERFACE_Client) != 0) return;
    if (node && strcmp(prop(props, PW_KEY_MEDIA_CLASS), "Stream/Output/Audio") != 0) return;
    const uint64_t serial = number(prop(props, PW_KEY_OBJECT_SERIAL), 0);
    if (node && !serial) return;
    struct entry *e = calloc(1, sizeof(*e));
    if (!e) return;
    const uint64_t client = number(prop(props, PW_KEY_CLIENT_ID), PW_ID_ANY);
    *e = (struct entry){ .next = s->entries, .session = s, .id = id, .node = node,
                        .client = client < PW_ID_ANY ? (uint32_t)client : PW_ID_ANY,
                        .serial = serial, .playback = node, .rank = rank(s, props, node) };
    s->entries = e;
    s->dirty = true;
    // Full application metadata is not always published on the registry
    // global. Bind only playback nodes and their possible client metadata.
    uint32_t supported = node ? PW_VERSION_NODE : PW_VERSION_CLIENT;
    e->proxy = pw_registry_bind(s->registry, id, type, SPA_MIN(version, supported), 0);
    if (e->proxy) {
        if (node) pw_node_add_listener((struct pw_node *)e->proxy, &e->hook, &node_events, e);
        else pw_client_add_listener((struct pw_client *)e->proxy, &e->hook, &client_events, e);
    }
}

static void free_entry(struct session *s, struct entry *e)
{
    if (e->proxy) {
        spa_hook_remove(&e->hook);
        s->api->pw_proxy_destroy(e->proxy);
    }
    free(e);
}

static void global_remove(void *data, uint32_t id)
{
    struct session *s = data;
    if (s->target == id) close_stream(s);
    for (struct entry **p = &s->entries; *p; p = &(*p)->next) {
        if ((*p)->id != id) continue;
        struct entry *e = *p;
        *p = e->next;
        free_entry(s, e);
        s->dirty = true;
        break;
    }
}

static void sync_done(void *data, uint32_t id, int seq)
{
    struct session *s = data;
    if (id == PW_ID_CORE && seq == s->sync) {
        s->sync = -1;
        s->synced = true;
    }
}

static void core_error(void *data, uint32_t id, int seq, int res, const char *message)
{
    (void)id; (void)seq; (void)res; (void)message;
    struct session *s = data;
    s->dead = true;
    clear_pcm(s->app, false);
}

static const struct pw_registry_events registry_events = {
    PW_VERSION_REGISTRY_EVENTS, .global = global, .global_remove = global_remove,
};
static const struct pw_core_events core_events = { PW_VERSION_CORE_EVENTS, .done = sync_done, .error = core_error };

static void stream_state(void *data, enum pw_stream_state old, enum pw_stream_state state, const char *error)
{
    (void)old; (void)error;
    struct session *s = data;
    if (!s->dead) clear_pcm(s->app, state == PW_STREAM_STATE_STREAMING);
    if (state == PW_STREAM_STATE_ERROR || state == PW_STREAM_STATE_UNCONNECTED) s->stream_failed = true;
}

static void stream_process(void *data)
{
    struct session *s = data;
    struct pw_buffer *pwbuf = s->api->pw_stream_dequeue_buffer(s->stream);
    if (!pwbuf) return;
    struct spa_buffer *buf = pwbuf->buffer;
    if (!s->dead && buf->n_datas == 1) {
        struct spa_data *samples = &buf->datas[0];
        const struct spa_chunk *chunk = samples->chunk;
        // Accept only the negotiated packed stereo format and mapped bounds.
        if (samples->data && chunk && chunk->offset <= samples->maxsize &&
            chunk->size <= samples->maxsize - chunk->offset &&
            (chunk->stride == 0 || chunk->stride == 2 * sizeof(float)) &&
            !(chunk->flags & (SPA_CHUNK_FLAG_CORRUPTED | SPA_CHUNK_FLAG_EMPTY))) {
            struct app_capture *app = s->app;
            size_t frames = chunk->size / (2 * sizeof(float));
            const unsigned char *pcm = (unsigned char *)samples->data + chunk->offset;
            if (frames > ring_frames) {
                pcm += (frames - ring_frames) * 2 * sizeof(float);
                frames = ring_frames;
            }
            pthread_mutex_lock(&app->pcm_lock);
            if (app->streaming) {
                size_t index = (app->head + app->count) % ring_frames;
                size_t first = SPA_MIN(frames, ring_frames - index);
                memcpy(app->pcm[index], pcm, first * 2 * sizeof(float));
                memcpy(app->pcm[0], pcm + first * 2 * sizeof(float), (frames - first) * 2 * sizeof(float));
                app->count += frames;
                if (app->count > ring_frames) {
                    app->head = (app->head + app->count - ring_frames) % ring_frames;
                    app->count = ring_frames;
                }
            }
            pthread_mutex_unlock(&app->pcm_lock);
        }
    }
    s->api->pw_stream_queue_buffer(s->stream, pwbuf);
}

static const struct pw_stream_events stream_events = {
    PW_VERSION_STREAM_EVENTS, .state_changed = stream_state, .process = stream_process,
};

static const struct entry *best_target(const struct session *s)
{
    const struct entry *best = NULL;
    unsigned int score = 0;
    for (const struct entry *e = s->entries; e; e = e->next) {
        if (!e->playback) continue;
        unsigned int n = e->rank;
        for (const struct entry *c = s->entries; c; c = c->next) {
            if (!c->node && c->id == e->client) {
                n = SPA_MAX(n, c->rank);
                break;
            }
        }
        if (pd_audio_app_prefer(n, e->serial, score, best ? best->serial : 0)) {
            best = e;
            score = n;
        }
    }
    return best;
}

static bool open_stream(struct session *s, const struct entry *target)
{
    char serial[32];
    snprintf(serial, sizeof(serial), "%" PRIu64, target->serial);
    struct pw_properties *props = s->api->pw_properties_new(
        PW_KEY_NODE_NAME, "paperdrop.audio-app",
        PW_KEY_MEDIA_TYPE, "Audio", PW_KEY_MEDIA_CATEGORY, "Capture",
        PW_KEY_TARGET_OBJECT, serial, PW_KEY_NODE_LATENCY, "960/48000",
        "node.dont-fallback", "true", "node.dont-move", "true",
        PW_KEY_NODE_DONT_RECONNECT, "true", PW_KEY_STREAM_CAPTURE_SINK, "false", NULL);
    if (!props) return false;
    // This core is the same connection that supplied the registry and sync.
    // A serial must never be carried out of this session across server restarts.
    s->stream = s->api->pw_stream_new(s->core, "PaperDrop app audio", props);
    if (!s->stream) return false;
    s->target = target->id;
    s->api->pw_stream_add_listener(s->stream, &s->stream_hook, &stream_events, s);
    uint8_t data[1024];
    struct spa_pod_builder builder = SPA_POD_BUILDER_INIT(data, sizeof(data));
    const struct spa_pod *params[] = { spa_format_audio_raw_build(&builder, SPA_PARAM_EnumFormat,
        &SPA_AUDIO_INFO_RAW_INIT(.format = SPA_AUDIO_FORMAT_F32, .rate = 48000, .channels = 2,
                               .position = { SPA_AUDIO_CHANNEL_FL, SPA_AUDIO_CHANNEL_FR })) };
    if (s->api->pw_stream_connect(s->stream, PW_DIRECTION_INPUT, PW_ID_ANY,
          PW_STREAM_FLAG_AUTOCONNECT | PW_STREAM_FLAG_MAP_BUFFERS, params, 1) < 0) return false;
    fprintf(stderr, "info: PipeWire app capture: %s (serial %s)\n", s->app->name, serial);
    return true;
}

static void run_session(struct app_capture *app, struct api *api, bool *reported)
{
    struct session s = { .app = app, .api = api, .target = PW_ID_ANY, .sync = -1, .dirty = true };
    struct pw_main_loop *main_loop = api->pw_main_loop_new(NULL);
    if (!main_loop) return;
    struct pw_loop *loop = api->pw_main_loop_get_loop(main_loop);
    struct pw_context *context = api->pw_context_new(loop, NULL, 0);
    if (!context) goto loop_done;
    s.core = api->pw_context_connect(context, NULL, 0);
    if (!s.core) goto context_done;
    pw_core_add_listener(s.core, &s.core_hook, &core_events, &s);
    s.registry = pw_core_get_registry(s.core, PW_VERSION_REGISTRY, 0);
    if (!s.registry) goto core_done;
    pw_registry_add_listener(s.registry, &s.registry_hook, &registry_events, &s);
    bool missing = false;
    pw_loop_enter(loop);
    while (!s.dead && !atomic_load(&app->stop)) {
        if (s.stream_failed) break;
        if (s.sync < 0 && s.dirty) {
            s.dirty = s.synced = false;
            s.sync = pw_core_sync(s.core, PW_ID_CORE, 0);
            if (s.sync < 0) break;
        }
        if (!s.stream && s.synced) {
            s.synced = false;
            *reported = false;
            const struct entry *target = best_target(&s);
            if (target) {
                missing = false;
                if (!open_stream(&s, target)) break;
            } else if (!missing) {
                fprintf(stderr, "info: PipeWire app '%s' has no playback stream; waiting in silence\n", app->name);
                missing = true;
            }
        }
        int result = pw_loop_iterate(loop, 100);
        if (result < 0 && result != -EINTR) break;
    }
    close_stream(&s);
    pw_loop_leave(loop);
    while (s.entries) {
        struct entry *e = s.entries;
        s.entries = e->next;
        free_entry(&s, e);
    }
    spa_hook_remove(&s.registry_hook);
    api->pw_proxy_destroy((struct pw_proxy *)s.registry);
core_done:
    spa_hook_remove(&s.core_hook);
    api->pw_core_disconnect(s.core);
context_done:
    api->pw_context_destroy(context);
loop_done:
    api->pw_main_loop_destroy(main_loop);
}

static const char *routing_override(void)
{
    // pw_stream_connect replaces target.object even for an empty PIPEWIRE_NODE.
    if (getenv("PIPEWIRE_NODE")) return "PIPEWIRE_NODE";
    const char *props = getenv("PIPEWIRE_PROPS");
    if (props && *props) return "PIPEWIRE_PROPS";
    const char *autoconnect = getenv("PIPEWIRE_AUTOCONNECT");
    if (autoconnect && *autoconnect) return "PIPEWIRE_AUTOCONNECT";
    return NULL;
}

static void *worker(void *data)
{
    struct app_capture *app = data;
    // The process does not mutate these inherited variables. Do not change
    // the environment from this worker or let PipeWire override the pin.
    const char *override = routing_override();
    if (override) {
        fprintf(stderr, "warning: PipeWire app capture disabled by %s routing override; continuing in silence\n", override);
        return NULL;
    }
    void *lib = open_library();
    if (!lib) {
        fprintf(stderr, "warning: PipeWire app capture library unavailable; continuing in silence\n");
        return NULL;
    }
    struct api api;
#define LOAD(fn) if (!(api.fn = (__typeof__(api.fn))dlsym(lib, #fn))) goto missing_symbol;
    PW_FUNCTIONS(LOAD)
#undef LOAD
    api.pw_init(NULL, NULL);
    bool reported = false;
    while (!atomic_load(&app->stop)) {
        run_session(app, &api, &reported);
        if (!atomic_load(&app->stop) && !reported) {
            fprintf(stderr, "info: PipeWire app connection unavailable or stopped; retrying in silence\n");
            reported = true;
        }
        for (unsigned int i = 0; i < 10 && !atomic_load(&app->stop); i++) poll(NULL, 0, 100);
    }
    api.pw_deinit();
    dlclose(lib);
    return NULL;
missing_symbol:
    fprintf(stderr, "warning: PipeWire app capture library is incompatible; continuing in silence\n");
    dlclose(lib);
    return NULL;
}

struct app_capture *pd_audio_app_start(const char *name)
{
    struct app_capture *app = calloc(1, sizeof(*app));
    if (!app) return NULL;
    atomic_init(&app->stop, false);
    app->name = strdup(name);
    if (!app->name || pthread_mutex_init(&app->pcm_lock, NULL) != 0) goto failed;
    if (pthread_create(&app->thread, NULL, worker, app) != 0) {
        pthread_mutex_destroy(&app->pcm_lock);
        goto failed;
    }
    return app;
failed:
    free(app->name);
    free(app);
    return NULL;
}

size_t pd_audio_app_read(struct app_capture *app, float *pcm, size_t frames, bool *streaming)
{
    pthread_mutex_lock(&app->pcm_lock);
    *streaming = app->streaming;
    frames = SPA_MIN(frames, app->count);
    size_t first = SPA_MIN(frames, ring_frames - app->head);
    memcpy(pcm, app->pcm[app->head], first * 2 * sizeof(float));
    memcpy(pcm + 2 * first, app->pcm[0], (frames - first) * 2 * sizeof(float));
    app->head = (app->head + frames) % ring_frames;
    app->count -= frames;
    pthread_mutex_unlock(&app->pcm_lock);
    return frames;
}

void pd_audio_app_stop(struct app_capture *app)
{
    atomic_store(&app->stop, true);
    pthread_join(app->thread, NULL);
    pthread_mutex_destroy(&app->pcm_lock);
    free(app->name);
    free(app);
}
