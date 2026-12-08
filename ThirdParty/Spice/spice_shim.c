#include "spice_shim.h"

#include <spice-client.h>
#include <channel-main.h>
#include <spice-audio.h>
#include <channel-display.h>
#include <spice/vd_agent.h>
#include <glib.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Diagnostics, silent unless VMM_SPICE_DEBUG is set in the environment. */
#define SHIMLOG(...) do { if (getenv("VMM_SPICE_DEBUG")) { \
    fprintf(stderr, "VMMSPICE: " __VA_ARGS__); fputc('\n', stderr); fflush(stderr); } } while (0)

#define VMM_SPICE_MAX_DISPLAYS 4
#define VMM_SPICE_MAX_MONITORS 16

struct VMMSpiceSession {
    gatomicrefcount refs;
    gint stopping;
    char *host;
    int   port;
    char *password;
    VMMSpiceCallbacks cb;

    SpiceSession       *session;
    SpiceChannel       *main_channel;
    SpiceChannel       *display;
    SpiceChannel       *displays[VMM_SPICE_MAX_DISPLAYS];
    int active_channel_id;
    int active_monitor_id;
    VMMMonitorInfo monitors[VMM_SPICE_MAX_MONITORS];
    int monitor_count;
    SpiceInputsChannel *inputs;

    int announced_connected;
    int started;

    gint clipboard_epoch; /* atomic; odd while clipboard sharing is enabled */
    int host_grab_epoch;
    int guest_request_epoch;
    int clipboard_release_epoch;
    guint clipboard_release_src;

    int audio_enabled;
};

/* ---- Shared GLib runner ------------------------------------------------- *
 * spice-gtk schedules parts of its connect path with g_idle_add(), which only
 * ever attaches to GLib's *global default* main context. That context can be
 * owned (run) by exactly one thread. So we run it on ONE long-lived runner
 * thread and create/connect/destroy every SPICE session on it (virt-viewer
 * works the same way: a single main loop, many sessions). Spawning a thread
 * per session — each running the default context — corrupts the heap the
 * moment two sessions overlap (e.g. switching VMs). */
static GMutex        g_runner_mutex;
static GMainContext *g_runner_ctx = NULL;
static GMainLoop    *g_runner_loop = NULL;
static GThread      *g_runner_thread = NULL;

static gpointer runner_main(gpointer data) {
    (void)data;
    g_main_loop_run(g_runner_loop);   /* runs forever for the app's lifetime */
    return NULL;
}

static void ensure_runner(void) {
    g_mutex_lock(&g_runner_mutex);
    if (!g_runner_thread) {
        g_runner_ctx = g_main_context_ref(g_main_context_default());
        g_runner_loop = g_main_loop_new(g_runner_ctx, FALSE);
        g_runner_thread = g_thread_new("vmm-spice-runner", runner_main, NULL);
    }
    g_mutex_unlock(&g_runner_mutex);
}

static void post_to_runner(GSourceFunc callback, gpointer data, GDestroyNotify destroy) {
    GSource *source = g_idle_source_new();
    g_source_set_priority(source, G_PRIORITY_DEFAULT);
    g_source_set_callback(source, callback, data, destroy);
    g_source_attach(source, g_runner_ctx);
    g_source_unref(source);
}

static void session_unref(VMMSpiceSession *s) {
    if (!g_atomic_ref_count_dec(&s->refs))
        return;
    g_free(s->host);
    g_free(s->password);
    free(s);
}

typedef struct {
    VMMSpiceSession *session;
    GSourceFunc callback;
    gpointer data;
    GDestroyNotify destroy;
} RunnerOperation;

static gboolean run_operation(gpointer data) {
    RunnerOperation *op = data;
    if (!g_atomic_int_get(&op->session->stopping))
        op->callback(op->data);
    return G_SOURCE_REMOVE;
}

static void free_operation(gpointer data) {
    RunnerOperation *op = data;
    if (op->destroy)
        op->destroy(op->data);
    session_unref(op->session);
    g_free(op);
}

/* Each queued operation owns a reference until its source finishes. The stop
   operation can retire the SPICE channels and Swift callbacks immediately;
   work still in the queue only drops its reference and frees its payload. */
static void queue_operation(VMMSpiceSession *s, GSourceFunc callback,
                            gpointer data, GDestroyNotify destroy) {
    g_atomic_ref_count_inc(&s->refs);
    RunnerOperation *op = g_new(RunnerOperation, 1);
    *op = (RunnerOperation){s, callback, data, destroy};
    post_to_runner(run_operation, op, free_operation);
}

/* ---- display channel signals (run on the runner thread) ---- */

static void notify_gl_scanout(VMMSpiceSession *s, int active);

static void on_primary_create(SpiceChannel *channel, gint format, gint width,
                              gint height, gint stride, gint shmid,
                              gpointer imgdata, gpointer user_data) {
    (void)shmid;
    VMMSpiceSession *s = user_data;
    if (channel != s->display)
        return;
    SHIMLOG("primary-create %dx%d format=%d stride=%d", width, height, format, stride);
    if (s->cb.primary_create)
        s->cb.primary_create(s->cb.ctx, format, width, height, stride,
                             (const uint8_t *)imgdata);
    notify_gl_scanout(s, 0);
    if (!s->announced_connected && s->cb.state) {
        s->announced_connected = 1;
        s->cb.state(s->cb.ctx, 1, NULL);
    }
}

static void on_primary_destroy(SpiceChannel *channel, gpointer user_data) {
    VMMSpiceSession *s = user_data;
    if (channel != s->display)
        return;
    if (s->cb.primary_destroy) s->cb.primary_destroy(s->cb.ctx);
}

static void on_invalidate(SpiceChannel *channel, gint x, gint y, gint w, gint h,
                          gpointer user_data) {
    VMMSpiceSession *s = user_data;
    if (channel != s->display)
        return;
    if (s->cb.invalidate) s->cb.invalidate(s->cb.ctx, x, y, w, h);
}

static int main_display_id(VMMSpiceSession *s, int channel_id, int monitor_id) {
    (void)s;
    return channel_id + monitor_id;
}

static void refresh_primary_framebuffer(VMMSpiceSession *s) {
    if (!s->display || !s->cb.primary_create)
        return;
    SpiceDisplayPrimary primary;
    if (!spice_display_channel_get_primary(s->display, 0, &primary))
        return;
    if (!primary.data || primary.width <= 0 || primary.height <= 0)
        return;
    s->cb.primary_create(s->cb.ctx, primary.format, primary.width, primary.height,
                         primary.stride, (const uint8_t *)primary.data);
}

static void apply_active_monitor(VMMSpiceSession *s) {
    if (!s->main_channel)
        return;
    SpiceMainChannel *main = SPICE_MAIN_CHANNEL(s->main_channel);
    for (int i = 0; i < s->monitor_count; i++) {
        VMMMonitorInfo *m = &s->monitors[i];
        int slot = main_display_id(s, m->channel_id, m->monitor_id);
        gboolean on = (m->channel_id == s->active_channel_id
                       && m->monitor_id == s->active_monitor_id);
        spice_main_channel_update_display_enabled(main, slot, on, TRUE);
    }
    if (s->active_channel_id >= 0 && s->active_channel_id < VMM_SPICE_MAX_DISPLAYS)
        s->display = s->displays[s->active_channel_id];
    refresh_primary_framebuffer(s);
}

static void rebuild_monitor_list(VMMSpiceSession *s) {
    s->monitor_count = 0;
    for (int ch = 0; ch < VMM_SPICE_MAX_DISPLAYS; ch++) {
        SpiceChannel *channel = s->displays[ch];
        if (!channel)
            continue;
        GArray *mons = NULL;
        g_object_get(channel, "monitors", &mons, NULL);
        if (!mons)
            continue;
        for (guint i = 0; i < mons->len && s->monitor_count < VMM_SPICE_MAX_MONITORS; i++) {
            SpiceDisplayMonitorConfig *cfg =
                &g_array_index(mons, SpiceDisplayMonitorConfig, i);
            VMMMonitorInfo *m = &s->monitors[s->monitor_count++];
            m->channel_id = ch;
            m->monitor_id = (int)cfg->id;
            m->x = (int)cfg->x;
            m->y = (int)cfg->y;
            m->width = (int)cfg->width;
            m->height = (int)cfg->height;
        }
        g_array_unref(mons);
    }
    if (s->monitor_count == 0) {
        VMMMonitorInfo *m = &s->monitors[s->monitor_count++];
        m->channel_id = s->active_channel_id;
        m->monitor_id = s->active_monitor_id;
        m->x = m->y = 0;
        m->width = m->height = 0;
    }
}

static void notify_monitors_changed(VMMSpiceSession *s) {
    if (s->cb.monitors_changed)
        s->cb.monitors_changed(s->cb.ctx, s->monitors, s->monitor_count);
}

static void on_monitors_changed(GObject *obj, GParamSpec *pspec, gpointer user_data) {
    (void)obj; (void)pspec;
    VMMSpiceSession *s = user_data;
    rebuild_monitor_list(s);
    apply_active_monitor(s);
    notify_monitors_changed(s);
}

static void notify_gl_scanout(VMMSpiceSession *s, int active) {
    if (s->cb.gl_scanout_active)
        s->cb.gl_scanout_active(s->cb.ctx, active);
}

static void on_gl_scanout_changed(GObject *obj, GParamSpec *pspec, gpointer user_data) {
    (void)pspec;
    VMMSpiceSession *s = user_data;
    SpiceDisplayChannel *display = SPICE_DISPLAY_CHANNEL(obj);
    const SpiceGlScanout *scanout = spice_display_channel_get_gl_scanout(display);
    int active = (scanout != NULL && scanout->fd >= 0) ? 1 : 0;
    SHIMLOG("gl-scanout changed active=%d", active);
    notify_gl_scanout(s, active);
}

static void on_gl_draw(SpiceChannel *channel, guint32 x, guint32 y,
                       guint32 w, guint32 h, gpointer user_data) {
    (void)x; (void)y;
    VMMSpiceSession *s = user_data;
    if (channel != s->display)
        return;
    SHIMLOG("gl-draw %ux%u (GL scanout — releasing without EGL)", w, h);
    notify_gl_scanout(s, 1);
    spice_display_channel_gl_draw_done(SPICE_DISPLAY_CHANNEL(channel));
}

static void on_channel_event(SpiceChannel *channel, SpiceChannelEvent event,
                             gpointer user_data) {
    VMMSpiceSession *s = user_data;
    int type = -1;
    g_object_get(channel, "channel-type", &type, NULL);
    SHIMLOG("channel-event type=%d event=%d", type, (int)event);
    /* Only the main channel drives overall session state. */
    if (!s->cb.state || type != SPICE_CHANNEL_MAIN) return;
    switch (event) {
    case SPICE_CHANNEL_CLOSED:
        s->cb.state(s->cb.ctx, 0, NULL);
        break;
    case SPICE_CHANNEL_ERROR_CONNECT:
        s->cb.state(s->cb.ctx, 0, "Could not connect to SPICE server");
        break;
    case SPICE_CHANNEL_ERROR_TLS:
        s->cb.state(s->cb.ctx, 0, "SPICE TLS error");
        break;
    case SPICE_CHANNEL_ERROR_LINK:
        s->cb.state(s->cb.ctx, 0, "SPICE link error");
        break;
    case SPICE_CHANNEL_ERROR_AUTH:
        s->cb.state(s->cb.ctx, 0, "SPICE authentication failed (wrong password?)");
        break;
    case SPICE_CHANNEL_ERROR_IO:
        s->cb.state(s->cb.ctx, 0, "SPICE I/O error");
        break;
    default:
        break;
    }
}

/* ---- clipboard (UTF-8 text via vdagent) ---- */

#define CLIPBOARD_RELEASE_DELAY_MS 500

static gboolean clipboard_release_timeout(gpointer data) {
    VMMSpiceSession *s = data;
    s->clipboard_release_src = 0;
    if (s->clipboard_release_epoch == g_atomic_int_get(&s->clipboard_epoch) &&
        s->cb.clipboard_guest_release)
        s->cb.clipboard_guest_release(s->cb.ctx, s->clipboard_release_epoch);
    return G_SOURCE_REMOVE;
}

static gboolean on_clipboard_grab(SpiceMainChannel *main, guint selection,
                                  guint32 *types, guint32 ntypes,
                                  gpointer user_data) {
    (void)main;
    VMMSpiceSession *s = user_data;
    int epoch = g_atomic_int_get(&s->clipboard_epoch);
    if (!(epoch & 1) || selection != VD_AGENT_CLIPBOARD_SELECTION_CLIPBOARD ||
        !s->cb.clipboard_guest_grab)
        return TRUE;
    if (s->clipboard_release_src) {
        g_source_remove(s->clipboard_release_src);
        s->clipboard_release_src = 0;
    }
    s->host_grab_epoch = 0;
    s->guest_request_epoch = 0;
    s->cb.clipboard_guest_grab(s->cb.ctx, epoch, types, (int)ntypes);
    /* Guest grabbed — request UTF-8 so we can mirror it to the Mac pasteboard. */
    for (guint i = 0; i < ntypes; i++) {
        if (types[i] == VD_AGENT_CLIPBOARD_UTF8_TEXT) {
            s->guest_request_epoch = epoch;
            spice_main_channel_clipboard_selection_request(
                SPICE_MAIN_CHANNEL(s->main_channel),
                selection, VD_AGENT_CLIPBOARD_UTF8_TEXT);
            break;
        }
    }
    return TRUE;
}

static gboolean on_clipboard_request(SpiceMainChannel *main, guint selection,
                                     guint type, gpointer user_data) {
    (void)main;
    VMMSpiceSession *s = user_data;
    int epoch = g_atomic_int_get(&s->clipboard_epoch);
    if (!(epoch & 1) || epoch != s->host_grab_epoch ||
        selection != VD_AGENT_CLIPBOARD_SELECTION_CLIPBOARD || !s->cb.clipboard_guest_request)
        return FALSE;
    s->cb.clipboard_guest_request(s->cb.ctx, epoch, type);
    return TRUE;
}

static void on_clipboard_release(SpiceMainChannel *main, guint selection,
                                 gpointer user_data) {
    (void)main;
    VMMSpiceSession *s = user_data;
    int epoch = g_atomic_int_get(&s->clipboard_epoch);
    if (!(epoch & 1) || selection != VD_AGENT_CLIPBOARD_SELECTION_CLIPBOARD)
        return;
    if (s->clipboard_release_src)
        g_source_remove(s->clipboard_release_src);
    s->clipboard_release_epoch = epoch;
    s->clipboard_release_src = g_timeout_add(CLIPBOARD_RELEASE_DELAY_MS,
                                             clipboard_release_timeout, s);
}

static void on_clipboard_data(SpiceMainChannel *main, guint selection,
                              guint type, gpointer data, guint size,
                              gpointer user_data) {
    (void)main;
    VMMSpiceSession *s = user_data;
    int epoch = g_atomic_int_get(&s->clipboard_epoch);
    if (!(epoch & 1) || epoch != s->guest_request_epoch ||
        selection != VD_AGENT_CLIPBOARD_SELECTION_CLIPBOARD ||
        type != VD_AGENT_CLIPBOARD_UTF8_TEXT || !s->cb.clipboard_guest_data)
        return;
    s->guest_request_epoch = 0;
    s->cb.clipboard_guest_data(s->cb.ctx, epoch, type, (const uint8_t *)data, size);
}

static gboolean revoke_clipboard_cb(gpointer data) {
    VMMSpiceSession *s = data;
    int epoch = g_atomic_int_get(&s->clipboard_epoch);
    if (s->host_grab_epoch && s->host_grab_epoch != epoch) {
        s->host_grab_epoch = 0;
        if (s->main_channel)
            spice_main_channel_clipboard_selection_release(
                SPICE_MAIN_CHANNEL(s->main_channel), VD_AGENT_CLIPBOARD_SELECTION_CLIPBOARD);
    }
    return G_SOURCE_REMOVE;
}

typedef struct { VMMSpiceSession *s; int epoch; } ClipboardGrabOp;

static gboolean host_grab_cb(gpointer data) {
    ClipboardGrabOp *op = data;
    VMMSpiceSession *s = op->s;
    if (!s->main_channel || op->epoch != g_atomic_int_get(&s->clipboard_epoch))
        return G_SOURCE_REMOVE;
    guint32 types[] = { VD_AGENT_CLIPBOARD_UTF8_TEXT };
    spice_main_channel_clipboard_selection_grab(
        SPICE_MAIN_CHANNEL(s->main_channel),
        VD_AGENT_CLIPBOARD_SELECTION_CLIPBOARD, types, 1);
    s->host_grab_epoch = op->epoch;
    return G_SOURCE_REMOVE;
}

typedef struct { VMMSpiceSession *s; int epoch; uint32_t type; GByteArray *bytes; } NotifyOp;

static gboolean host_notify_cb(gpointer data) {
    NotifyOp *op = data;
    if (op->s->main_channel && op->epoch == g_atomic_int_get(&op->s->clipboard_epoch) &&
        op->epoch == op->s->host_grab_epoch) {
        spice_main_channel_clipboard_selection_notify(
            SPICE_MAIN_CHANNEL(op->s->main_channel),
            VD_AGENT_CLIPBOARD_SELECTION_CLIPBOARD,
            op->type, op->bytes->data, op->bytes->len);
    }
    return G_SOURCE_REMOVE;
}

static void free_notify(gpointer data) {
    NotifyOp *op = data;
    g_byte_array_unref(op->bytes);
    g_free(op);
}

/* ---- session channel discovery ---- */

static void on_cursor_set(SpiceChannel *channel, gint width, gint height,
                          gint x, gint y, gpointer rgba, gpointer data) {
    VMMSpiceSession *s = data;
    int id = 0;
    g_object_get(channel, "channel-id", &id, NULL);
    if (s->cb.cursor_shape)
        s->cb.cursor_shape(s->cb.ctx, id, width, height, x, y, rgba);
}

static void on_cursor_hide(SpiceChannel *channel, gpointer data) {
    on_cursor_set(channel, 0, 0, 0, 0, NULL, data);
}

static void on_channel_new(SpiceSession *session, SpiceChannel *channel,
                           gpointer user_data) {
    (void)session;
    VMMSpiceSession *s = user_data;
    int type = -1;
    g_object_get(channel, "channel-type", &type, NULL);
    SHIMLOG("channel-new type=%d", type);

    g_signal_connect(channel, "channel-event", G_CALLBACK(on_channel_event), s);

    if (type == SPICE_CHANNEL_MAIN) {
        s->main_channel = channel;
        g_signal_connect(channel, "main-clipboard-selection-grab",
                         G_CALLBACK(on_clipboard_grab), s);
        g_signal_connect(channel, "main-clipboard-selection-request",
                         G_CALLBACK(on_clipboard_request), s);
        g_signal_connect(channel, "main-clipboard-selection-release",
                         G_CALLBACK(on_clipboard_release), s);
        g_signal_connect(channel, "main-clipboard-selection",
                         G_CALLBACK(on_clipboard_data), s);
    } else if (type == SPICE_CHANNEL_DISPLAY) {
        int id = -1;
        g_object_get(channel, "channel-id", &id, NULL);
        if (id < 0 || id >= VMM_SPICE_MAX_DISPLAYS)
            return;
        s->displays[id] = channel;
        g_signal_connect(channel, "display-primary-create", G_CALLBACK(on_primary_create), s);
        g_signal_connect(channel, "display-primary-destroy", G_CALLBACK(on_primary_destroy), s);
        g_signal_connect(channel, "display-invalidate", G_CALLBACK(on_invalidate), s);
        g_signal_connect(channel, "gl-draw", G_CALLBACK(on_gl_draw), s);
        g_signal_connect(channel, "notify::gl-scanout", G_CALLBACK(on_gl_scanout_changed), s);
        g_signal_connect(channel, "notify::monitors", G_CALLBACK(on_monitors_changed), s);
        spice_channel_connect(channel);
        if (id == s->active_channel_id)
            s->display = channel;
        rebuild_monitor_list(s);
        apply_active_monitor(s);
        notify_monitors_changed(s);
    } else if (type == SPICE_CHANNEL_CURSOR) {
        g_signal_connect(channel, "cursor-set", G_CALLBACK(on_cursor_set), s);
        g_signal_connect(channel, "cursor-hide", G_CALLBACK(on_cursor_hide), s);
        g_signal_connect(channel, "cursor-reset", G_CALLBACK(on_cursor_hide), s);
        spice_channel_connect(channel);
    } else if (type == SPICE_CHANNEL_INPUTS) {
        s->inputs = SPICE_INPUTS_CHANNEL(channel);
        spice_channel_connect(channel);
    } else if (type == SPICE_CHANNEL_PLAYBACK || type == SPICE_CHANNEL_RECORD) {
        SHIMLOG("channel-new audio type=%d (handled by SpiceAudio)", type);
    }
}

static void on_channel_destroy(SpiceSession *session, SpiceChannel *channel,
                               gpointer user_data) {
    (void)session;
    VMMSpiceSession *s = user_data;
    g_signal_handlers_disconnect_by_data(channel, s);
    if (channel == s->display) s->display = NULL;
    for (int i = 0; i < VMM_SPICE_MAX_DISPLAYS; i++) {
        if (s->displays[i] == channel)
            s->displays[i] = NULL;
    }
    if (channel == s->main_channel) {
        s->main_channel = NULL;
        s->host_grab_epoch = 0;
        s->guest_request_epoch = 0;
    }
    if (SPICE_CHANNEL(s->inputs) == channel) s->inputs = NULL;
    rebuild_monitor_list(s);
    notify_monitors_changed(s);
}

static void apply_audio(VMMSpiceSession *s) {
    if (!s->session)
        return;
    gboolean enabled = g_atomic_int_get(&s->audio_enabled);
    g_object_set(s->session, "enable-audio", enabled, NULL);
    if (enabled) {
        SpiceAudio *audio = spice_audio_get(s->session, g_runner_ctx);
        SHIMLOG("audio %s (backend=%s)", audio ? "enabled" : "unavailable",
                audio ? "gstreamer" : "none");
    }
}

static gboolean audio_enable_cb(gpointer data) {
    VMMSpiceSession *s = data;
    apply_audio(s);
    return G_SOURCE_REMOVE;
}

static gboolean start_cb(gpointer data) {
    VMMSpiceSession *s = data;
    s->session = spice_session_new();
    char portstr[16];
    snprintf(portstr, sizeof(portstr), "%d", s->port);
    g_object_set(s->session, "host", s->host, "port", portstr,
                 "gl-scanout", FALSE, NULL);
    if (s->password)
        g_object_set(s->session, "password", s->password, NULL);

    g_signal_connect(s->session, "channel-new", G_CALLBACK(on_channel_new), s);
    g_signal_connect(s->session, "channel-destroy", G_CALLBACK(on_channel_destroy), s);

    apply_audio(s);
    /* USB redirection is intentionally disabled: claiming a host USB interface
       fails on macOS (LIBUSB_ERROR_ACCESS), so the feature was removed. */
    g_object_set(s->session, "enable-usbredir", FALSE, NULL);

    SHIMLOG("connecting to %s:%d (password=%s audio=%s)", s->host, s->port,
            s->password ? "yes" : "no", g_atomic_int_get(&s->audio_enabled) ? "on" : "off");
    rebuild_monitor_list(s);
    notify_monitors_changed(s);
    spice_session_connect(s->session);
    return G_SOURCE_REMOVE;
}

typedef struct { VMMSpiceSession *s; GMutex m; GCond c; int done; } StopOp;

/* Disconnect + free the session on the runner thread, then signal the caller. */
static gboolean stop_cb(gpointer data) {
    StopOp *op = data;
    VMMSpiceSession *s = op->s;
    if (s->session) {
        /* Sever every callback into `s` BEFORE disconnecting/unref'ing. Disconnecting
           a SPICE session schedules delayed channel unrefs that emit one last
           "channel-event" on the runner loop *after* this function returns — by which
           time the caller has freed `s`. Disconnecting the handlers here makes those
           late emissions harmless (no handler bound to the freed `s`). */
        GList *channels = spice_session_get_channels(s->session);
        for (GList *l = channels; l != NULL; l = l->next)
            g_signal_handlers_disconnect_by_data(l->data, s);
        g_list_free(channels);
        g_signal_handlers_disconnect_by_data(s->session, s);

        spice_session_disconnect(s->session);
        g_object_unref(s->session);
        s->session = NULL;
    }
    if (s->clipboard_release_src) {
        g_source_remove(s->clipboard_release_src);
        s->clipboard_release_src = 0;
    }
    s->inputs = NULL; s->display = NULL; s->main_channel = NULL;
    memset(s->displays, 0, sizeof(s->displays));
    s->monitor_count = 0;
    g_mutex_lock(&op->m);
    op->done = 1;
    g_cond_signal(&op->c);
    g_mutex_unlock(&op->m);
    return G_SOURCE_REMOVE;
}

/* ---- public API ---- */

VMMSpiceSession *vmm_spice_session_create(const char *host, int port,
                                          const char *password,
                                          VMMSpiceCallbacks callbacks) {
    VMMSpiceSession *s = calloc(1, sizeof(*s));
    if (!s)
        return NULL;
    g_atomic_ref_count_init(&s->refs);
    s->host = g_strdup(host);
    s->port = port;
    s->password = (password && *password) ? g_strdup(password) : NULL;
    s->cb = callbacks;
    s->active_channel_id = 0;
    s->active_monitor_id = 0;
    return s;
}

void vmm_spice_session_start(VMMSpiceSession *s) {
    if (!s || s->started) return;
    s->started = 1;
    ensure_runner();
    queue_operation(s, start_cb, s, NULL);
}

void vmm_spice_session_stop(VMMSpiceSession *s) {
    if (!s) return;
    /* Tear the session down on the runner thread and block until it's done, so
       the caller can safely release the callback context afterwards. */
    g_atomic_int_set(&s->stopping, TRUE);
    if (s->started) {
        StopOp op;
        op.s = s; op.done = 0;
        g_mutex_init(&op.m);
        g_cond_init(&op.c);
        post_to_runner(stop_cb, &op, NULL);
        g_mutex_lock(&op.m);
        while (!op.done) g_cond_wait(&op.c, &op.m);
        g_mutex_unlock(&op.m);
        g_mutex_clear(&op.m);
        g_cond_clear(&op.c);
    }
    session_unref(s);
}

/* ---- input (marshalled onto the runner thread) ---- */

typedef struct {
    VMMSpiceSession *s;
    uint32_t scancode;
    int a, b, c, d;
} InputEvent;

static gboolean key_cb(gpointer data) {
    InputEvent *e = data;
    if (e->s->inputs) {
        if (e->a) spice_inputs_channel_key_press(e->s->inputs, e->scancode);
        else      spice_inputs_channel_key_release(e->s->inputs, e->scancode);
    }
    return G_SOURCE_REMOVE;
}

static gboolean motion_cb(gpointer data) {
    InputEvent *e = data;
    if (e->s->inputs)
        spice_inputs_channel_position(e->s->inputs, e->a, e->b, 0, e->c);
    return G_SOURCE_REMOVE;
}

static gboolean button_cb(gpointer data) {
    InputEvent *e = data;
    if (e->s->inputs) {
        if (e->c) spice_inputs_channel_button_press(e->s->inputs, e->a, e->b);
        else      spice_inputs_channel_button_release(e->s->inputs, e->a, e->b);
    }
    return G_SOURCE_REMOVE;
}

static gboolean wheel_cb(gpointer data) {
    InputEvent *e = data;
    if (e->s->inputs) {
        int button = e->a ? 4 : 5; /* SPICE_MOUSE_BUTTON_UP / _DOWN */
        spice_inputs_channel_button_press(e->s->inputs, button, e->b);
        spice_inputs_channel_button_release(e->s->inputs, button, e->b);
    }
    return G_SOURCE_REMOVE;
}

static void invoke(VMMSpiceSession *s, GSourceFunc fn, InputEvent ev) {
    if (!s || !s->started) return;
    InputEvent *e = g_new(InputEvent, 1);
    *e = ev; e->s = s;
    queue_operation(s, fn, e, g_free);
}

void vmm_spice_key(VMMSpiceSession *s, uint32_t scancode, int down) {
    invoke(s, key_cb, (InputEvent){ .scancode = scancode, .a = down });
}

void vmm_spice_mouse_motion_abs(VMMSpiceSession *s, int x, int y, int button_mask) {
    invoke(s, motion_cb, (InputEvent){ .a = x, .b = y, .c = button_mask });
}

void vmm_spice_mouse_button(VMMSpiceSession *s, int button, int button_mask, int down) {
    invoke(s, button_cb, (InputEvent){ .a = button, .b = button_mask, .c = down });
}

void vmm_spice_mouse_wheel(VMMSpiceSession *s, int up, int button_mask) {
    invoke(s, wheel_cb, (InputEvent){ .a = up, .b = button_mask });
}

int vmm_spice_clipboard_enable(VMMSpiceSession *s, int enabled) {
    if (!s) return 0;
    int epoch = g_atomic_int_get(&s->clipboard_epoch);
    if ((epoch & 1) != (enabled != 0)) {
        epoch = epoch == G_MAXINT ? 0 : epoch + 1;
        g_atomic_int_set(&s->clipboard_epoch, epoch);
        if (!enabled && s->started)
            queue_operation(s, revoke_clipboard_cb, s, NULL);
    }
    return epoch;
}

void vmm_spice_clipboard_host_grab(VMMSpiceSession *s) {
    if (!s || !s->started) return;
    int epoch = g_atomic_int_get(&s->clipboard_epoch);
    if (!(epoch & 1)) return;
    ClipboardGrabOp *op = g_new(ClipboardGrabOp, 1);
    *op = (ClipboardGrabOp){s, epoch};
    queue_operation(s, host_grab_cb, op, g_free);
}

typedef struct {
    VMMSpiceSession *s;
    int channel_id;
    int monitor_id;
} MonitorSelectOp;

static gboolean monitor_select_cb(gpointer data) {
    MonitorSelectOp *op = data;
    VMMSpiceSession *s = op->s;
    s->active_channel_id = op->channel_id;
    s->active_monitor_id = op->monitor_id;
    apply_active_monitor(s);
    return G_SOURCE_REMOVE;
}

void vmm_spice_select_monitor(VMMSpiceSession *s, int channel_id, int monitor_id) {
    if (!s || !s->started)
        return;
    MonitorSelectOp *op = g_new(MonitorSelectOp, 1);
    op->s = s;
    op->channel_id = channel_id;
    op->monitor_id = monitor_id;
    queue_operation(s, monitor_select_cb, op, g_free);
}

void vmm_spice_audio_enable(VMMSpiceSession *s, int enabled) {
    if (!s)
        return;
    g_atomic_int_set(&s->audio_enabled, enabled != 0);
    if (s->started)
        queue_operation(s, audio_enable_cb, s, NULL);
}

void vmm_spice_clipboard_host_notify(VMMSpiceSession *s, uint32_t type,
                                     const uint8_t *data, size_t size) {
    if (!s || !s->started || !data || size == 0 || size > G_MAXUINT) return;
    int epoch = g_atomic_int_get(&s->clipboard_epoch);
    if (!(epoch & 1)) return;
    NotifyOp *op = g_new0(NotifyOp, 1);
    op->s = s;
    op->epoch = epoch;
    op->type = type;
    op->bytes = g_byte_array_sized_new((guint)size);
    g_byte_array_append(op->bytes, data, (guint)size);
    queue_operation(s, host_notify_cb, op, free_notify);
}

#define VMM_SPICE_VER_STR2(x) #x
#define VMM_SPICE_VER_STR(x) VMM_SPICE_VER_STR2(x)

const char *vmm_spice_version(void) {
    static char buf[64];
    /* Stringify macros so git-dirty version tags like (42-dirty) still compile. */
    snprintf(buf, sizeof(buf), "spice-gtk %s.%s",
             VMM_SPICE_VER_STR(SPICE_GTK_MAJOR_VERSION),
             VMM_SPICE_VER_STR(SPICE_GTK_MINOR_VERSION));
    return buf;
}
