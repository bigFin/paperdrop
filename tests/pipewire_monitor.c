/* SPDX-License-Identifier: GPL-3.0-only */
/* Listen to registry globals, including links that disappear before a dump. */
#include <errno.h>
#include <pipewire/pipewire.h>
#include <signal.h>
#include <stdio.h>

struct monitor {
    struct pw_main_loop *loop;
    bool stop_armed;
    int status;
};

static const char *value(const struct spa_dict *props, const char *key)
{
    const char *v = props ? spa_dict_lookup(props, key) : NULL;
    return v ? v : "-";
}

static void global(void *unused, uint32_t id, uint32_t permissions, const char *type,
                   uint32_t version, const struct spa_dict *props)
{
    (void)unused; (void)permissions; (void)version;
    if (strcmp(type, PW_TYPE_INTERFACE_Link) == 0)
        printf("link\t%u\t%s\t%s\n", id, value(props, PW_KEY_LINK_INPUT_NODE), value(props, PW_KEY_LINK_OUTPUT_NODE));
    else if (strcmp(type, PW_TYPE_INTERFACE_Node) == 0)
        printf("node\t%u\t%s\t%s\n", id, value(props, PW_KEY_NODE_NAME), value(props, PW_KEY_MEDIA_CLASS));
}

static void removed(void *unused, uint32_t id)
{
    (void)unused;
    printf("remove\t%u\n", id);
}

static void done(void *unused, uint32_t id, int seq)
{
    (void)unused; (void)id; (void)seq;
    puts("ready");
}

static void arm_stop(void *data, int signal)
{
    (void)signal;
    struct monitor *monitor = data;
    monitor->stop_armed = true;
    puts("stop-armed");
}

static void error(void *data, uint32_t id, int seq, int res, const char *msg)
{
    (void)seq;
    struct monitor *monitor = data;
    if (monitor->stop_armed && id == PW_ID_CORE && (res == -EPIPE || res == -ECONNRESET)) {
        monitor->status = 0;
    } else {
        fprintf(stderr, "PipeWire monitor lost coverage: object %u, error %d (%s)\n", id, res, msg);
    }
    pw_main_loop_quit(monitor->loop);
}

int main(void)
{
    setvbuf(stdout, NULL, _IOLBF, 0);
    pw_init(NULL, NULL);
    struct pw_main_loop *loop = pw_main_loop_new(NULL);
    if (!loop) return 1;
    struct monitor monitor = { .loop = loop, .status = 1 };
    struct spa_source *stop_signal = pw_loop_add_signal(pw_main_loop_get_loop(loop), SIGUSR1, arm_stop, &monitor);
    if (!stop_signal) return 1;
    struct pw_context *context = pw_context_new(pw_main_loop_get_loop(loop), NULL, 0);
    if (!context) return 1;
    struct pw_core *core = pw_context_connect(context, NULL, 0);
    if (!core) return 1;
    struct pw_registry *registry = pw_core_get_registry(core, PW_VERSION_REGISTRY, 0);
    if (!registry) return 1;
    const struct pw_core_events core_events = { PW_VERSION_CORE_EVENTS, .done = done, .error = error };
    const struct pw_registry_events registry_events = { PW_VERSION_REGISTRY_EVENTS, .global = global, .global_remove = removed };
    struct spa_hook core_hook = {0}, registry_hook = {0};
    pw_core_add_listener(core, &core_hook, &core_events, &monitor);
    pw_registry_add_listener(registry, &registry_hook, &registry_events, NULL);
    if (pw_core_sync(core, PW_ID_CORE, 0) < 0) return 1;
    int result = pw_main_loop_run(loop);
    pw_proxy_destroy((struct pw_proxy *)registry);
    pw_core_disconnect(core);
    pw_context_destroy(context);
    pw_loop_destroy_source(pw_main_loop_get_loop(loop), stop_signal);
    pw_main_loop_destroy(loop);
    pw_deinit();
    return result < 0 ? 1 : monitor.status;
}
