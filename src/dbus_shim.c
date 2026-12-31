#define _GNU_SOURCE
#include "dbus_shim.h"

#include <gio/gio.h>
#include <gio/gunixfdlist.h>
#include <glib-unix.h>
#include <pthread.h>
#include <stdarg.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <signal.h>
#include <errno.h>
#include <fcntl.h>
#include <dirent.h>
#include <poll.h>
#include <ifaddrs.h>
#include <arpa/inet.h>
#include <net/if.h>
#include <unistd.h>
#include <sys/reboot.h>
#include <unistd.h>
#include <sys/ioctl.h>
#include <linux/input.h>
#include <limits.h>
#include <termios.h>
#include <sys/mount.h>
#include <sys/mman.h>
#include <stdint.h>
#include <sys/statvfs.h>

struct ZDisplay {
    GDBusConnection *ctl;
    GDBusConnection *lst;
    ZDisplayCallbacks cb;
    char *bus_name;
    char *console_path;
    /* GL/virgl DMABUF scanout (QEMU -display dbus,gl=on) */
    int dma_fd;
    void *dma_map;
    size_t dma_map_len;
    uint8_t *dma_copy;
    size_t dma_copy_cap;
    uint8_t *dma_update;
    size_t dma_update_cap;
    uint32_t dma_w, dma_h, dma_stride, dma_fourcc;
    uint64_t dma_modifier;
    int dma_y0_top;
    int dma_valid;
    int dma_logged;
    int dma_gpu; /* buffer imported by the renderer; no CPU copy */

    /* Display callbacks are coalesced into a bounded mailbox owned by the
     * listener thread and drained by the UI thread via zdisplay_poll().  This
     * keeps a slow/blocked UI from letting QEMU Scanout/Update messages pile
     * up in the GLib main context (the old 8MB-per-frame unbounded queue). */
    pthread_mutex_t mb_mu;
    int mb_stop;
    GMainContext *disp_ctx;
    pthread_t disp_thread;
    int disp_started;
    uint8_t *mb_frame;
    size_t mb_frame_cap;
    uint32_t mb_w, mb_h, mb_stride, mb_fmt;
    int mb_have_frame;
    int mb_scanout_new;
    int mb_dirty;
    int mb_dx0, mb_dy0, mb_dx1, mb_dy1;
    int mb_disable;
    int mb_mouse_pending;
    int mb_mouse_x, mb_mouse_y, mb_mouse_on;
    uint8_t *mb_cursor;
    size_t mb_cursor_len;
    int mb_cursor_pending;
    int mb_cw, mb_ch, mb_cx, mb_cy;
    int mb_dma_fd;
    uint32_t mb_dma_w, mb_dma_h, mb_dma_stride, mb_dma_fourcc;
    uint64_t mb_dma_modifier;
    int mb_dma_y0_top;
    int mb_dma_new;
    int mb_dma_upd;
    int mb_du_x, mb_du_y, mb_du_w, mb_du_h;
    int mb_accept; /* 0 while VM is background in fullscreen mode: discard */
    int mb_cursor_accept; /* VM pointer/cursor events only in focused fullscreen */
};

static void zdisplay_dma_cleanup(ZDisplay *d)
{
    if (d->dma_map && d->dma_map != MAP_FAILED) munmap(d->dma_map, d->dma_map_len);
    d->dma_map = NULL;
    d->dma_map_len = 0;
    if (d->dma_fd >= 0) close(d->dma_fd);
    d->dma_fd = -1;
    d->dma_valid = 0;
}

#define ZVMM_FOURCC(a, b, c, d) ((uint32_t)(a) | ((uint32_t)(b) << 8) | ((uint32_t)(c) << 16) | ((uint32_t)(d) << 24))
#define ZVMM_DRM_FORMAT_XRGB8888 ZVMM_FOURCC('X','R','2','4')
#define ZVMM_DRM_FORMAT_ARGB8888 ZVMM_FOURCC('A','R','2','4')
#define ZVMM_DRM_FORMAT_XBGR8888 ZVMM_FOURCC('X','B','2','4')
#define ZVMM_DRM_FORMAT_ABGR8888 ZVMM_FOURCC('A','B','2','4')

#define ZVMM_MOD_LINEAR 0ULL
#define ZVMM_MOD_I915_X_TILED 0x0100000000000001ULL
#define ZVMM_MOD_I915_Y_TILED 0x0100000000000002ULL

static inline size_t zdisplay_dma_offset(const ZDisplay *d, uint32_t x, uint32_t y)
{
    if (d->dma_modifier == ZVMM_MOD_I915_X_TILED) {
        uint32_t tiles_per_row = d->dma_stride / 512;
        if (tiles_per_row == 0) tiles_per_row = 1;
        size_t tile = (size_t)(y / 8) * tiles_per_row + (x / 128);
        return tile * 4096 + (size_t)(y % 8) * 512 + (size_t)(x % 128) * 4;
    }
    if (d->dma_modifier == ZVMM_MOD_I915_Y_TILED) {
        uint32_t tiles_per_row = d->dma_stride / 128;
        if (tiles_per_row == 0) tiles_per_row = 1;
        size_t tile = (size_t)(y / 32) * tiles_per_row + (x / 32);
        size_t in_tile = (size_t)((x % 32) / 4) * 512 + (size_t)(y % 32) * 16 + (size_t)(x % 4) * 4;
        return tile * 4096 + in_tile;
    }
    return (size_t)y * d->dma_stride + (size_t)x * 4;
}

static void zdisplay_dma_copy_rect(const ZDisplay *d, uint8_t *dst, uint32_t dst_stride,
                                   int sx, int sy, uint32_t w, uint32_t h)
{
    const uint8_t *src = (const uint8_t *)d->dma_map;
    int swap_rb = (d->dma_fourcc == ZVMM_DRM_FORMAT_XBGR8888 || d->dma_fourcc == ZVMM_DRM_FORMAT_ABGR8888);
    if (d->dma_modifier == ZVMM_MOD_LINEAR) {
        for (uint32_t row = 0; row < h; row++) {
            uint32_t y = (uint32_t)(sy + (int)row);
            const uint32_t *srow = (const uint32_t *)(src + (size_t)y * d->dma_stride + (size_t)sx * 4);
            uint32_t *drow = (uint32_t *)(dst + (size_t)row * dst_stride);
            if (swap_rb) {
                for (uint32_t col = 0; col < w; col++) {
                    uint32_t v = srow[col];
                    drow[col] = ((v & 0x000000FFu) << 16) | (v & 0x0000FF00u) | ((v >> 16) & 0x000000FFu) | 0xFF000000u;
                }
            } else {
                for (uint32_t col = 0; col < w; col++) drow[col] = srow[col] | 0xFF000000u;
            }
        }
        return;
    }
    for (uint32_t row = 0; row < h; row++) {
        int y = sy + (int)row;
        uint8_t *drow = dst + (size_t)row * dst_stride;
        for (uint32_t col = 0; col < w; col++) {
            uint32_t x = (uint32_t)(sx + (int)col);
            const uint8_t *sp = src + zdisplay_dma_offset(d, x, (uint32_t)y);
            uint8_t b = sp[0];
            uint8_t g = sp[1];
            uint8_t r = sp[2];
            if (swap_rb) { uint8_t t = r; r = b; b = t; }
            drow[col * 4 + 0] = b;
            drow[col * 4 + 1] = g;
            drow[col * 4 + 2] = r;
            drow[col * 4 + 3] = 0xFF;
        }
    }
}

static gpointer display_dispatch_thread(gpointer p)
{
    ZDisplay *d = p;
    for (;;) {
        pthread_mutex_lock(&d->mb_mu);
        int stop = d->mb_stop;
        pthread_mutex_unlock(&d->mb_mu);
        if (stop) break;
        if (!g_main_context_iteration(d->disp_ctx, TRUE)) {
            /* no source dispatched; loop re-checks stop */
        }
    }
    return NULL;
}

static gboolean display_dispatch_wake(gpointer p)
{
    (void)p;
    return G_SOURCE_REMOVE;
}

static const char listener_xml[] =
    "<node>"
    "<interface name='org.qemu.Display1.Listener'>"
    "<method name='Scanout'>"
    "<arg type='u' direction='in'/><arg type='u' direction='in'/>"
    "<arg type='u' direction='in'/><arg type='u' direction='in'/>"
    "<arg type='ay' direction='in'/></method>"
    "<method name='Update'>"
    "<arg type='i' direction='in'/><arg type='i' direction='in'/>"
    "<arg type='i' direction='in'/><arg type='i' direction='in'/>"
    "<arg type='u' direction='in'/><arg type='u' direction='in'/>"
    "<arg type='ay' direction='in'/></method>"
    "<method name='Disable'/>"
    "<method name='MouseSet'>"
    "<arg type='i' direction='in'/><arg type='i' direction='in'/>"
    "<arg type='i' direction='in'/></method>"
    "<method name='CursorDefine'>"
    "<arg type='i' direction='in'/><arg type='i' direction='in'/>"
    "<arg type='i' direction='in'/><arg type='i' direction='in'/>"
    "<arg type='ay' direction='in'/></method>"
    "<method name='ScanoutDMABUF'>"
    "<arg type='h' direction='in'/><arg type='u' direction='in'/>"
    "<arg type='u' direction='in'/><arg type='u' direction='in'/>"
    "<arg type='u' direction='in'/><arg type='t' direction='in'/>"
    "<arg type='b' direction='in'/></method>"
    "<method name='UpdateDMABUF'>"
    "<arg type='i' direction='in'/><arg type='i' direction='in'/>"
    "<arg type='i' direction='in'/><arg type='i' direction='in'/></method>"
    "<property name='Interfaces' type='as' access='read'/>"
    "</interface>"
    "</node>";

static GVariant *on_get_property(GDBusConnection *conn, const gchar *sender,
                                 const gchar *path, const gchar *iface,
                                 const gchar *property, GError **error,
                                 gpointer user_data)
{
    ZDisplay *d = user_data;
    if (g_strcmp0(property, "Interfaces") == 0) {
        const gchar *arr[] = { NULL };
        return g_variant_new_strv(arr, 0);
    }
    (void)d;
    return NULL;
}

static inline unsigned int zdisplay_fmt_bpp(uint32_t fmt)
{
    unsigned int bits = (fmt >> 24) & 0xFF;
    if (bits == 0) return 4;
    return bits / 8;
}

static void on_method_call(GDBusConnection *conn, const gchar *sender,
                           const gchar *path, const gchar *iface,
                           const gchar *method, GVariant *params,
                           GDBusMethodInvocation *inv, gpointer user_data)
{
    ZDisplay *d = user_data;

    if (g_strcmp0(method, "Scanout") == 0) {
        guint32 w = 0, h = 0, stride = 0, fmt = 0;
        GVariant *data = NULL;
        g_variant_get(params, "(uuuu@ay)", &w, &h, &stride, &fmt, &data);
        gsize len = 0;
        const guchar *ptr = g_variant_get_fixed_array(data, &len, 1);
        if (w > 0 && h > 0 && stride >= w * 4) {
            size_t need = (size_t)stride * (size_t)h;
            pthread_mutex_lock(&d->mb_mu);
            if (d->mb_accept && need > d->mb_frame_cap) {
                uint8_t *nb = realloc(d->mb_frame, need);
                if (nb) { d->mb_frame = nb; d->mb_frame_cap = need; }
            }
            if (d->mb_accept && d->mb_frame && d->mb_frame_cap >= need && len >= (gsize)need) {
                memcpy(d->mb_frame, ptr, need);
                d->mb_w = w; d->mb_h = h; d->mb_stride = stride; d->mb_fmt = fmt;
                d->mb_have_frame = 1;
                d->mb_scanout_new = 1;
                d->mb_dirty = 0;
            }
            pthread_mutex_unlock(&d->mb_mu);
        }
        g_variant_unref(data);
        g_dbus_method_invocation_return_value(inv, NULL);
        return;
    }

    if (g_strcmp0(method, "Update") == 0) {
        gint32 x = 0, y = 0, w = 0, h = 0;
        guint32 stride = 0, fmt = 0;
        GVariant *data = NULL;
        g_variant_get(params, "(iiiiuu@ay)", &x, &y, &w, &h, &stride, &fmt, &data);
        gsize len = 0;
        const guchar *ptr = g_variant_get_fixed_array(data, &len, 1);
        if (w > 0 && h > 0 && ptr && len > 0) {
            unsigned int bpp = zdisplay_fmt_bpp(fmt);
            pthread_mutex_lock(&d->mb_mu);
            if (d->mb_accept && d->mb_have_frame && d->mb_frame && bpp > 0) {
                int x0 = x, y0 = y, x1 = x + w, y1 = y + h;
                if (x0 < 0) x0 = 0;
                if (y0 < 0) y0 = 0;
                if (x1 > (int)d->mb_w) x1 = (int)d->mb_w;
                if (y1 > (int)d->mb_h) y1 = (int)d->mb_h;
                if (x0 < x1 && y0 < y1) {
                    size_t cw = (size_t)(x1 - x0), ch = (size_t)(y1 - y0);
                    size_t src_x0 = (size_t)(x0 - x), src_y0 = (size_t)(y0 - y);
                    for (size_t row = 0; row < ch; row++) {
                        size_t src_off = (src_y0 + row) * (size_t)stride + src_x0 * bpp;
                        if (src_off + cw * bpp > len) break;
                        size_t dst_off = ((size_t)y0 + row) * (size_t)d->mb_stride + (size_t)x0 * bpp;
                        if (dst_off + cw * bpp > d->mb_frame_cap) break;
                        memcpy(d->mb_frame + dst_off, ptr + src_off, cw * bpp);
                    }
                    if (d->mb_dirty) {
                        if (x0 < d->mb_dx0) d->mb_dx0 = x0;
                        if (y0 < d->mb_dy0) d->mb_dy0 = y0;
                        if (x1 > d->mb_dx1) d->mb_dx1 = x1;
                        if (y1 > d->mb_dy1) d->mb_dy1 = y1;
                    } else {
                        d->mb_dx0 = x0; d->mb_dy0 = y0; d->mb_dx1 = x1; d->mb_dy1 = y1;
                        d->mb_dirty = 1;
                    }
                }
            }
            pthread_mutex_unlock(&d->mb_mu);
        }
        g_variant_unref(data);
        g_dbus_method_invocation_return_value(inv, NULL);
        return;
    }

    if (g_strcmp0(method, "ScanoutDMABUF") == 0) {
        gint32 fd_idx = -1;
        guint32 dw = 0, dh = 0, stride = 0, fourcc = 0;
        guint64 modifier = 0;
        gboolean y0_top = TRUE;
        g_variant_get(params, "(huuuutb)", &fd_idx, &dw, &dh, &stride, &fourcc, &modifier, &y0_top);
        GDBusMessage *msg = g_dbus_method_invocation_get_message(inv);
        GUnixFDList *fds = msg ? g_dbus_message_get_unix_fd_list(msg) : NULL;
        int fd = (fds && fd_idx >= 0) ? g_unix_fd_list_get(fds, fd_idx, NULL) : -1;
        if (fd < 0 || dw == 0 || dh == 0 || stride < dw * 4) {
            if (fd >= 0) close(fd);
            g_dbus_method_invocation_return_value(inv, NULL);
            return;
        }
        if (!d->dma_logged) {
            fprintf(stderr, "zvmm: dmabuf scanout %ux%u stride=%u fourcc=0x%08x modifier=0x%llx y0_top=%d\n",
                    dw, dh, stride, fourcc, (unsigned long long)modifier, y0_top ? 1 : 0);
            d->dma_logged = 1;
        }
        pthread_mutex_lock(&d->mb_mu);
        if (!d->mb_accept) {
            close(fd);
        } else {
            if (d->mb_dma_fd >= 0) close(d->mb_dma_fd);
            d->mb_dma_fd = fd;
            d->mb_dma_w = dw; d->mb_dma_h = dh; d->mb_dma_stride = stride;
            d->mb_dma_fourcc = fourcc; d->mb_dma_modifier = modifier;
            d->mb_dma_y0_top = y0_top ? 1 : 0;
            d->mb_dma_new = 1;
        }
        pthread_mutex_unlock(&d->mb_mu);
        g_dbus_method_invocation_return_value(inv, NULL);
        return;
    }

    if (g_strcmp0(method, "UpdateDMABUF") == 0) {
        gint32 ux = 0, uy = 0, uw = 0, uh = 0;
        g_variant_get(params, "(iiii)", &ux, &uy, &uw, &uh);
        if (ux >= 0 && uy >= 0 && uw > 0 && uh > 0) {
            pthread_mutex_lock(&d->mb_mu);
            if (!d->mb_accept) {
                /* drop background VM update */
            } else if (d->mb_dma_upd) {
                if (ux < d->mb_du_x) d->mb_du_x = ux;
                if (uy < d->mb_du_y) d->mb_du_y = uy;
                if (ux + uw > d->mb_du_x + d->mb_du_w) d->mb_du_w = ux + uw - d->mb_du_x;
                if (uy + uh > d->mb_du_y + d->mb_du_h) d->mb_du_h = uy + uh - d->mb_du_y;
            } else {
                d->mb_du_x = ux; d->mb_du_y = uy; d->mb_du_w = uw; d->mb_du_h = uh;
                d->mb_dma_upd = 1;
            }
            pthread_mutex_unlock(&d->mb_mu);
        }
        g_dbus_method_invocation_return_value(inv, NULL);
        return;
    }

    if (g_strcmp0(method, "Disable") == 0) {
        pthread_mutex_lock(&d->mb_mu);
        if (d->mb_accept) {
            if (d->mb_dma_fd >= 0) { close(d->mb_dma_fd); d->mb_dma_fd = -1; }
            d->mb_dma_new = 0;
            d->mb_dma_upd = 0;
            d->mb_have_frame = 0;
            d->mb_scanout_new = 0;
            d->mb_dirty = 0;
            d->mb_disable = 1;
        }
        pthread_mutex_unlock(&d->mb_mu);
        g_dbus_method_invocation_return_value(inv, NULL);
        return;
    }

    if (g_strcmp0(method, "MouseSet") == 0) {
        gint32 x = 0, y = 0, on = 0;
        g_variant_get(params, "(iii)", &x, &y, &on);
        pthread_mutex_lock(&d->mb_mu);
        if (d->mb_accept && d->mb_cursor_accept) {
            d->mb_mouse_x = x; d->mb_mouse_y = y; d->mb_mouse_on = on;
            d->mb_mouse_pending = 1;
        }
        pthread_mutex_unlock(&d->mb_mu);
        g_dbus_method_invocation_return_value(inv, NULL);
        return;
    }

    if (g_strcmp0(method, "CursorDefine") == 0) {
        gint32 w = 0, h = 0, hx = 0, hy = 0;
        GVariant *data = NULL;
        g_variant_get(params, "(iiii@ay)", &w, &h, &hx, &hy, &data);
        gsize len = 0;
        const guchar *ptr = g_variant_get_fixed_array(data, &len, 1);
        if (ptr && len > 0 && len < 4 * 1024 * 1024) {
            pthread_mutex_lock(&d->mb_mu);
            if (d->mb_accept && d->mb_cursor_accept) {
                uint8_t *copy = malloc(len);
                if (copy) {
                    memcpy(copy, ptr, len);
                    free(d->mb_cursor);
                    d->mb_cursor = copy;
                    d->mb_cursor_len = len;
                    d->mb_cw = w; d->mb_ch = h; d->mb_cx = hx; d->mb_cy = hy;
                    d->mb_cursor_pending = 1;
                }
            }
            pthread_mutex_unlock(&d->mb_mu);
        }
        g_variant_unref(data);
        g_dbus_method_invocation_return_value(inv, NULL);
        return;
    }

    g_dbus_method_invocation_return_error(inv, G_DBUS_ERROR,
                                          G_DBUS_ERROR_UNKNOWN_METHOD,
                                          "unknown method %s", method);
}

static const GDBusInterfaceVTable listener_vtable = {
    .method_call = on_method_call,
    .get_property = on_get_property,
    .set_property = NULL,
};

typedef struct {
    ZDisplay *d;
    int fd;
    int ok;
    char err[256];
    pthread_mutex_t mu;
    pthread_cond_t cv;
    int done;
    int abandoned; /* connector stopped waiting: never publish into d */
} ListenerThreadArg;

static void listener_arg_free(ListenerThreadArg *a)
{
    pthread_mutex_destroy(&a->mu);
    pthread_cond_destroy(&a->cv);
    free(a);
}

/* Wait for the listener thread to finish its setup. Returns !0 when done. */
static int listener_wait(ListenerThreadArg *a, int timeout_ms)
{
    struct timespec ts;
    int done;
    clock_gettime(CLOCK_REALTIME, &ts);
    ts.tv_sec += timeout_ms / 1000;
    ts.tv_nsec += (long)(timeout_ms % 1000) * 1000000L;
    if (ts.tv_nsec >= 1000000000L) {
        ts.tv_sec++;
        ts.tv_nsec -= 1000000000L;
    }
    done = 0;
    pthread_mutex_lock(&a->mu);
    while (!a->done) {
        if (pthread_cond_timedwait(&a->cv, &a->mu, &ts) != 0) {
            break;
        }
    }
    done = a->done;
    pthread_mutex_unlock(&a->mu);
    return done;
}

/* Give up on a listener handshake that never completes (misbehaving display
 * server): wake the thread by shutting the socket down and let it release the
 * argument itself. The ZDisplay is intentionally leaked because the thread
 * may still reference it. */
static void listener_abandon(ListenerThreadArg *a)
{
    pthread_mutex_lock(&a->mu);
    a->abandoned = 1;
    pthread_mutex_unlock(&a->mu);
    shutdown(a->fd, SHUT_RDWR);
}

static gpointer listener_thread(gpointer p)
{
    ListenerThreadArg *a = p;
    GError *err = NULL;
    GSocket *sock = NULL;
    GSocketConnection *sc = NULL;
    GDBusConnection *conn = NULL;
    GDBusNodeInfo *node = NULL;
    GMainContext *ctx = NULL;
    int pushed = 0;
    int abandon = 0;

    sock = g_socket_new_from_fd(a->fd, &err);
    if (!sock) {
        snprintf(a->err, sizeof(a->err), "g_socket_new_from_fd: %s", err->message);
        g_error_free(err);
        goto out;
    }
    sc = g_socket_connection_factory_create_connection(sock);
    if (!sc) {
        snprintf(a->err, sizeof(a->err), "socket connection factory failed");
        goto out;
    }
    /* Dispatch display-listener messages on a private context in a dedicated
     * thread, never in the UI main loop.  A blocked UI can therefore no longer
     * stop QEMU Update/Scanout messages from being consumed. */
    ctx = g_main_context_new();
    g_main_context_push_thread_default(ctx);
    pushed = 1;
    conn = g_dbus_connection_new_sync(
        G_IO_STREAM(sc), NULL,
        G_DBUS_CONNECTION_FLAGS_AUTHENTICATION_CLIENT |
            G_DBUS_CONNECTION_FLAGS_DELAY_MESSAGE_PROCESSING,
        NULL, NULL, &err);
    if (!conn) {
        snprintf(a->err, sizeof(a->err), "listener connection: %s", err->message);
        g_error_free(err);
        goto out;
    }
    pthread_mutex_lock(&a->mu);
    abandon = a->abandoned;
    pthread_mutex_unlock(&a->mu);
    if (abandon) {
        goto out;
    }

    node = g_dbus_node_info_new_for_xml(listener_xml, &err);
    if (!node) {
        snprintf(a->err, sizeof(a->err), "listener xml: %s", err->message);
        g_error_free(err);
        goto out;
    }
    if (!g_dbus_connection_register_object(conn, "/org/qemu/Display1/Listener",
                                           node->interfaces[0], &listener_vtable,
                                           a->d, NULL, &err)) {
        snprintf(a->err, sizeof(a->err), "register listener: %s", err->message);
        g_error_free(err);
        goto out;
    }
    g_dbus_connection_start_message_processing(conn);
    g_main_context_pop_thread_default(ctx);
    pushed = 0;
    a->d->disp_ctx = ctx; /* transfer ownership */
    ctx = NULL;
    if (pthread_create(&a->d->disp_thread, NULL, display_dispatch_thread, a->d) != 0) {
        snprintf(a->err, sizeof(a->err), "display dispatch thread failed");
        goto out;
    }
    a->d->disp_started = 1;
    a->d->lst = conn;
    conn = NULL; /* ownership moved to the display */
    a->ok = 1;

out:
    if (pushed && ctx) {
        g_main_context_pop_thread_default(ctx);
    }
    if (ctx) {
        g_main_context_unref(ctx);
    }
    if (node) {
        g_dbus_node_info_unref(node);
    }
    if (conn) {
        g_object_unref(conn);
    }
    if (sc) {
        g_object_unref(sc);
    }
    pthread_mutex_lock(&a->mu);
    a->done = 1;
    abandon = a->abandoned;
    pthread_cond_signal(&a->cv);
    pthread_mutex_unlock(&a->mu);
    if (abandon) {
        pthread_detach(pthread_self());
        listener_arg_free(a);
    }
    return NULL;
}

ZDisplay *zdisplay_connect(const char *bus_address, const char *bus_name,
                           const char *console_path,
                           const ZDisplayCallbacks *callbacks,
                           char **error_out)
{
    ZDisplay *d = NULL;
    GError *err = NULL;
    GUnixFDList *fdl = NULL;
    GVariant *reply = NULL;
    ListenerThreadArg *targ = NULL;
    pthread_t th;
    int sv[2] = { -1, -1 };
    int rc;

    if (error_out) {
        *error_out = NULL;
    }
    d = g_new0(ZDisplay, 1);
    d->dma_fd = -1;
    d->mb_dma_fd = -1;
    d->mb_accept = 1;
    d->mb_cursor_accept = 0;
    pthread_mutex_init(&d->mb_mu, NULL);
    d->cb = *callbacks;
    d->bus_name = g_strdup(bus_name);
    d->console_path = g_strdup(console_path);

    d->ctl = g_dbus_connection_new_for_address_sync(
        bus_address,
        G_DBUS_CONNECTION_FLAGS_AUTHENTICATION_CLIENT |
            G_DBUS_CONNECTION_FLAGS_MESSAGE_BUS_CONNECTION,
        NULL, NULL, &err);
    if (!d->ctl) {
        if (error_out) {
            *error_out = g_strdup_printf("control connection: %s",
                                         err ? err->message : "unknown");
        }
        zdisplay_destroy(d);
        return NULL;
    }

    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) < 0) {
        if (error_out) {
            *error_out = g_strdup("socketpair failed");
        }
        zdisplay_destroy(d);
        return NULL;
    }

    targ = g_new0(ListenerThreadArg, 1);
    targ->d = d;
    targ->fd = sv[0];
    pthread_mutex_init(&targ->mu, NULL);
    pthread_cond_init(&targ->cv, NULL);
    pthread_create(&th, NULL, listener_thread, targ);

    fdl = g_unix_fd_list_new();
    g_unix_fd_list_append(fdl, sv[1], NULL);
    reply = g_dbus_connection_call_with_unix_fd_list_sync(
        d->ctl, bus_name, console_path, "org.qemu.Display1.Console",
        "RegisterListener", g_variant_new("(h)", 0), NULL,
        G_DBUS_CALL_FLAGS_NONE, 5000, fdl, NULL, NULL, &err);
    close(sv[1]);
    sv[1] = -1;
    g_object_unref(fdl);
    if (!reply) {
        if (error_out) {
            *error_out = g_strdup_printf("RegisterListener: %s",
                                         err ? err->message : "unknown");
        }
        if (listener_wait(targ, 1000)) {
            pthread_join(th, NULL);
            listener_arg_free(targ);
            zdisplay_destroy(d);
        } else {
            /* the server kept the socket but never completed the handshake */
            listener_abandon(targ);
        }
        return NULL;
    }
    g_variant_unref(reply);

    /* bounded wait: a hung display server must not hang the UI */
    if (!listener_wait(targ, 5000)) {
        if (error_out) {
            *error_out = g_strdup("listener setup timed out");
        }
        listener_abandon(targ);
        return NULL;
    }
    pthread_join(th, NULL);
    rc = targ->ok;
    if (!rc && error_out) {
        *error_out = g_strdup(targ->err[0] ? targ->err : "listener setup failed");
    }
    listener_arg_free(targ);
    if (!rc) {
        zdisplay_destroy(d);
        return NULL;
    }
    return d;
}

void zdisplay_set_cursor_accept(ZDisplay *d, int accept)
{
    if (!d) return;
    pthread_mutex_lock(&d->mb_mu);
    if (!accept) {
        d->mb_mouse_pending = 0;
        d->mb_cursor_pending = 0;
        free(d->mb_cursor);
        d->mb_cursor = NULL;
        d->mb_cursor_len = 0;
    }
    d->mb_cursor_accept = accept ? 1 : 0;
    pthread_mutex_unlock(&d->mb_mu);
}

void zdisplay_set_accept(ZDisplay *d, int accept)
{
    if (!d) return;
    pthread_mutex_lock(&d->mb_mu);
    if (!accept) {
        zdisplay_dma_cleanup(d);
        d->dma_gpu = 0;
        if (d->mb_dma_fd >= 0) { close(d->mb_dma_fd); d->mb_dma_fd = -1; }
        d->mb_dma_new = 0;
        d->mb_dma_upd = 0;
        d->mb_disable = 0;
        d->mb_have_frame = 0;
        d->mb_scanout_new = 0;
        d->mb_dirty = 0;
        d->mb_mouse_pending = 0;
        d->mb_cursor_pending = 0;
        free(d->mb_cursor);
        d->mb_cursor = NULL;
        d->mb_cursor_len = 0;
        free(d->mb_frame);
        d->mb_frame = NULL;
        d->mb_frame_cap = 0;
    }
    d->mb_accept = accept ? 1 : 0;
    pthread_mutex_unlock(&d->mb_mu);
}

void zdisplay_poll(ZDisplay *d)
{
    if (!d) return;
    pthread_mutex_lock(&d->mb_mu);
    if (!d->mb_accept) {
        pthread_mutex_unlock(&d->mb_mu);
        return;
    }

    if (d->mb_disable) {
        d->mb_disable = 0;
        zdisplay_dma_cleanup(d);
        d->dma_gpu = 0;
        if (d->cb.disable) d->cb.disable(d->cb.userdata);
    }

    if (d->mb_dma_new) {
        int fd = d->mb_dma_fd;
        uint32_t dw = d->mb_dma_w, dh = d->mb_dma_h, stride = d->mb_dma_stride, fourcc = d->mb_dma_fourcc;
        uint64_t modifier = d->mb_dma_modifier;
        int y0_top = d->mb_dma_y0_top;
        d->mb_dma_fd = -1;
        d->mb_dma_new = 0;
        zdisplay_dma_cleanup(d);
        d->dma_gpu = 0;
        if (fd >= 0) {
            int adopted = 0;
            if (d->cb.dmabuf) {
                adopted = d->cb.dmabuf(d->cb.userdata, fd, dw, dh, stride, fourcc, modifier, y0_top);
            }
            if (adopted) {
                d->dma_gpu = 1;
            } else {
                size_t maplen = (size_t)stride * dh;
                void *map = mmap(NULL, maplen, PROT_READ, MAP_SHARED, fd, 0);
                if (map != MAP_FAILED) {
                    d->dma_fd = fd;
                    d->dma_map = map;
                    d->dma_map_len = maplen;
                    d->dma_w = dw; d->dma_h = dh; d->dma_stride = stride;
                    d->dma_fourcc = fourcc; d->dma_modifier = modifier; d->dma_y0_top = y0_top;
                    size_t need = (size_t)dw * dh * 4;
                    if (need > d->dma_copy_cap) {
                        free(d->dma_copy);
                        d->dma_copy = malloc(need);
                        d->dma_copy_cap = d->dma_copy ? need : 0;
                    }
                    if (d->dma_copy) {
                        zdisplay_dma_copy_rect(d, d->dma_copy, dw * 4, 0, 0, dw, dh);
                        d->dma_valid = 1;
                        if (d->cb.scanout) {
                            d->cb.scanout(d->cb.userdata, dw, dh, dw * 4, 0x20020888u, d->dma_copy, need);
                        }
                    }
                } else {
                    close(fd);
                }
            }
        }
    }

    if (d->mb_dma_upd) {
        int ux = d->mb_du_x, uy = d->mb_du_y, uw = d->mb_du_w, uh = d->mb_du_h;
        d->mb_dma_upd = 0;
        if (ux >= 0 && uy >= 0 && uw > 0 && uh > 0) {
            if (d->dma_gpu) {
                if (d->cb.dmabuf_update) d->cb.dmabuf_update(d->cb.userdata, ux, uy, uw, uh);
            } else if (d->dma_valid && d->dma_map && d->dma_copy &&
                       (uint32_t)(ux + uw) <= d->dma_w && (uint32_t)(uy + uh) <= d->dma_h) {
                size_t need = (size_t)uw * (size_t)uh * 4;
                if (need > d->dma_update_cap) {
                    free(d->dma_update);
                    d->dma_update = malloc(need);
                    d->dma_update_cap = d->dma_update ? need : 0;
                }
                if (d->dma_update) {
                    zdisplay_dma_copy_rect(d, d->dma_update, (uint32_t)uw * 4, ux, uy, (uint32_t)uw, (uint32_t)uh);
                    if (d->cb.update) {
                        d->cb.update(d->cb.userdata, ux, uy, uw, uh, (uint32_t)uw * 4, 0x20020888u, d->dma_update, need);
                    }
                }
            }
        }
    }

    if (d->mb_scanout_new && d->mb_have_frame && d->mb_frame) {
        d->mb_scanout_new = 0;
        d->mb_dirty = 0;
        if (d->cb.scanout) {
            size_t len = (size_t)d->mb_stride * d->mb_h;
            d->cb.scanout(d->cb.userdata, d->mb_w, d->mb_h, d->mb_stride, d->mb_fmt, d->mb_frame, len);
        }
    } else if (d->mb_dirty && d->mb_have_frame && d->mb_frame) {
        int x0 = d->mb_dx0, y0 = d->mb_dy0, x1 = d->mb_dx1, y1 = d->mb_dy1;
        d->mb_dirty = 0;
        if (x0 < 0) x0 = 0;
        if (y0 < 0) y0 = 0;
        if (x1 > (int)d->mb_w) x1 = (int)d->mb_w;
        if (y1 > (int)d->mb_h) y1 = (int)d->mb_h;
        if (x0 < x1 && y0 < y1) {
            unsigned int bpp = zdisplay_fmt_bpp(d->mb_fmt);
            size_t cw = (size_t)(x1 - x0), ch = (size_t)(y1 - y0);
            size_t off = (size_t)y0 * d->mb_stride + (size_t)x0 * bpp;
            size_t len = (ch - 1) * (size_t)d->mb_stride + cw * bpp;
            if (off + len <= d->mb_frame_cap) {
                if (d->cb.update) {
                    d->cb.update(d->cb.userdata, x0, y0, (int)cw, (int)ch,
                                 d->mb_stride, d->mb_fmt, d->mb_frame + off, len);
                }
            }
        }
    }

    if (d->mb_cursor_accept && d->mb_mouse_pending) {
        d->mb_mouse_pending = 0;
        if (d->cb.mouse_set) d->cb.mouse_set(d->cb.userdata, d->mb_mouse_x, d->mb_mouse_y, d->mb_mouse_on);
    }

    if (d->mb_cursor_accept && d->mb_cursor_pending) {
        d->mb_cursor_pending = 0;
        if (d->cb.cursor_define && d->mb_cursor) {
            d->cb.cursor_define(d->cb.userdata, d->mb_cw, d->mb_ch, d->mb_cx, d->mb_cy,
                                d->mb_cursor, d->mb_cursor_len);
        }
        free(d->mb_cursor);
        d->mb_cursor = NULL;
        d->mb_cursor_len = 0;
    }

    pthread_mutex_unlock(&d->mb_mu);
}

void zdisplay_destroy(ZDisplay *d)
{
    if (!d) {
        return;
    }
    if (d->lst) {
        /* Shut the socket down first: close_sync() waits for pending message
         * dispatch in the listener's private context, and QEMU may be flooding
         * Scanout/Update calls while we are tearing the display down. */
        GIOStream *stream = g_dbus_connection_get_stream(d->lst);
        if (stream && G_IS_SOCKET_CONNECTION(stream)) {
            GSocket *sock = g_socket_connection_get_socket(G_SOCKET_CONNECTION(stream));
            if (sock) {
                shutdown(g_socket_get_fd(sock), SHUT_RDWR);
            }
        }
        g_dbus_connection_close_sync(d->lst, NULL, NULL);
    }
    pthread_mutex_lock(&d->mb_mu);
    d->mb_stop = 1;
    pthread_mutex_unlock(&d->mb_mu);
    if (d->disp_ctx) {
        g_main_context_invoke(d->disp_ctx, display_dispatch_wake, NULL);
    }
    if (d->disp_started) {
        pthread_join(d->disp_thread, NULL);
        d->disp_started = 0;
    }
    if (d->lst) {
        g_object_unref(d->lst);
        d->lst = NULL;
    }
    if (d->disp_ctx) {
        g_main_context_unref(d->disp_ctx);
        d->disp_ctx = NULL;
    }
    zdisplay_dma_cleanup(d);
    free(d->dma_copy);
    d->dma_copy = NULL;
    free(d->dma_update);
    d->dma_update = NULL;
    if (d->mb_dma_fd >= 0) {
        close(d->mb_dma_fd);
        d->mb_dma_fd = -1;
    }
    free(d->mb_frame);
    d->mb_frame = NULL;
    free(d->mb_cursor);
    d->mb_cursor = NULL;
    pthread_mutex_destroy(&d->mb_mu);
    if (d->ctl) {
        g_object_unref(d->ctl);
    }
    g_free(d->bus_name);
    g_free(d->console_path);
    g_free(d);
}

static void on_input_reply(GObject *source, GAsyncResult *res, gpointer user_data)
{
    GError *err = NULL;
    GVariant *r = g_dbus_connection_call_finish(G_DBUS_CONNECTION(source), res, &err);
    if (!r && err) {
        fprintf(stderr, "zvmm: input call failed: %s\n", err->message);
        g_error_free(err);
    } else if (r) {
        g_variant_unref(r);
    }
    (void)user_data;
}

static int call_input(ZDisplay *d, const char *iface, const char *method,
                      const char *sig, ...)
{
    va_list ap;
    GVariant *params;
    if (!d || !d->ctl) {
        return -1;
    }
    va_start(ap, sig);
    params = g_variant_new_va(sig, NULL, &ap);
    va_end(ap);
    g_dbus_connection_call(d->ctl, d->bus_name, d->console_path, iface, method,
                           params, NULL, G_DBUS_CALL_FLAGS_NONE, -1, NULL,
                           on_input_reply, d);
    return 0;
}

int zdisplay_key_press(ZDisplay *d, uint32_t keycode)
{
    return call_input(d, "org.qemu.Display1.Keyboard", "Press", "(u)", keycode);
}

int zdisplay_key_release(ZDisplay *d, uint32_t keycode)
{
    return call_input(d, "org.qemu.Display1.Keyboard", "Release", "(u)", keycode);
}

int zdisplay_mouse_abs(ZDisplay *d, uint32_t x, uint32_t y)
{
    return call_input(d, "org.qemu.Display1.Mouse", "SetAbsPosition", "(uu)", x, y);
}

int zdisplay_mouse_button(ZDisplay *d, uint32_t button, int down)
{
    return call_input(d, "org.qemu.Display1.Mouse", down ? "Press" : "Release",
                      "(u)", button);
}

int zdisplay_mouse_rel(ZDisplay *d, int32_t dx, int32_t dy)
{
    return call_input(d, "org.qemu.Display1.Mouse", "RelMotion", "(ii)", dx, dy);
}

int zdisplay_set_ui_info(ZDisplay *d, uint32_t width, uint32_t height)
{
    if (!d || !d->ctl) return -1;
    guint64 wmm = (guint64)width * 254 / 960;
    guint64 hmm = (guint64)height * 254 / 960;
    GVariant *params = g_variant_new("(qqiiuu)", wmm, hmm, (gint32)0, (gint32)0,
                                     (guint32)width, (guint32)height);
    g_dbus_connection_call(d->ctl, d->bus_name, d->console_path,
                           "org.qemu.Display1.Console", "SetUIInfo", params,
                           NULL, G_DBUS_CALL_FLAGS_NONE, -1, NULL,
                           on_input_reply, d);
    return 0;
}


/* ---------- process / socket / filesystem helpers ---------- */

int zvmm_set_nonblock(int fd)
{
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl < 0) {
        return -1;
    }
    return fcntl(fd, F_SETFL, fl | O_NONBLOCK);
}

int zvmm_mkdir_p(const char *path)
{
    char tmp[512];
    size_t len = strlen(path);
    if (len == 0 || len >= sizeof(tmp)) {
        return -1;
    }
    memcpy(tmp, path, len + 1);
    for (char *p = tmp + 1; *p; p++) {
        if (*p == '/') {
            *p = 0;
            if (mkdir(tmp, 0755) < 0 && errno != EEXIST) {
                return -1;
            }
            *p = '/';
        }
    }
    if (mkdir(tmp, 0755) < 0 && errno != EEXIST) {
        return -1;
    }
    return 0;
}

int zvmm_path_exists(const char *path)
{
    struct stat st;
    return stat(path, &st) == 0;
}

int zvmm_connect_unix(const char *path, int timeout_ms)
{
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    if (strlen(path) >= sizeof(addr.sun_path)) {
        return -1;
    }
    strcpy(addr.sun_path, path);
    int waited = 0;
    for (;;) {
        int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
        if (fd < 0) {
            return -1;
        }
        if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) == 0) {
            return fd;
        }
        int e = errno;
        close(fd);
        if (e != ENOENT && e != ECONNREFUSED && e != EAGAIN) {
            return -1;
        }
        if (waited >= timeout_ms) {
            return -1;
        }
        usleep(20000);
        waited += 20;
    }
}

int zvmm_listen_unix(const char *path, int backlog)
{
    unlink(path);
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0);
    if (fd < 0) {
        return -1;
    }
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    if (strlen(path) >= sizeof(addr.sun_path)) {
        close(fd);
        return -1;
    }
    strcpy(addr.sun_path, path);
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        close(fd);
        return -1;
    }
    if (listen(fd, backlog) < 0) {
        close(fd);
        return -1;
    }
    return fd;
}

pid_t zvmm_spawn(char *const argv[], const char *log_path)
{
    pid_t pid = fork();
    if (pid < 0) {
        return -1;
    }
    if (pid == 0) {
        setsid();
        int devnull = open("/dev/null", O_RDONLY | O_CLOEXEC);
        if (devnull >= 0) {
            dup2(devnull, STDIN_FILENO);
            if (devnull > 2) {
                close(devnull);
            }
        }
        if (log_path) {
            int lf = open(log_path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
            if (lf >= 0) {
                dup2(lf, STDOUT_FILENO);
                dup2(lf, STDERR_FILENO);
                if (lf > 2) {
                    close(lf);
                }
            }
        }
        execvp(argv[0], argv);
        _exit(127);
    }
    return pid;
}

int zvmm_waitpid_nohang(pid_t pid, int *status)
{
    return (int)waitpid(pid, status, WNOHANG);
}

int zvmm_kill(pid_t pid, int sig)
{
    return kill(pid, sig);
}

int zvmm_read(int fd, void *buf, int len)
{
    ssize_t n = read(fd, buf, (size_t)len);
    if (n >= 0) {
        return (int)n;
    }
    if (errno == EAGAIN || errno == EWOULDBLOCK) {
        return -2;
    }
    return -1;
}

int zvmm_evdev_grab(int fd)
{
    return ioctl(fd, EVIOCGRAB, (void *)1);
}

int zvmm_evdev_ungrab(int fd)
{
    return ioctl(fd, EVIOCGRAB, (void *)0);
}

int zvmm_evdev_evbits(int fd, unsigned char *bits, int nbytes)
{
    memset(bits, 0, (size_t)nbytes);
    return ioctl(fd, EVIOCGBIT(0, (unsigned int)nbytes), bits);
}

int zvmm_evdev_keybits(int fd, unsigned char *bits, int nbytes)
{
    memset(bits, 0, (size_t)nbytes);
    return ioctl(fd, EVIOCGBIT(EV_KEY, (unsigned int)nbytes), bits);
}

int zvmm_evdev_relbits(int fd, unsigned char *bits, int nbytes)
{
    memset(bits, 0, (size_t)nbytes);
    return ioctl(fd, EVIOCGBIT(EV_REL, (unsigned int)nbytes), bits);
}

static GMainLoop *g_loop = NULL;
static gboolean g_tick_removed = FALSE;

typedef struct {
    ZTickFunc tick;
    void *ud;
} TickCtx;

static gboolean on_tick(gpointer p)
{
    TickCtx *ctx = p;
    if (ctx->tick(ctx->ud)) {
        g_tick_removed = TRUE;
        if (g_loop) {
            g_main_loop_quit(g_loop);
        }
        return G_SOURCE_REMOVE;
    }
    return G_SOURCE_CONTINUE;
}

static gboolean on_signal(gpointer p)
{
    (void)p;
    if (g_loop) {
        g_main_loop_quit(g_loop);
    }
    return G_SOURCE_CONTINUE;
}

typedef struct {
    ZInputNotify cb;
    void *ud;
} FdWatch;

static gboolean on_fd_ready(gint fd, GIOCondition cond, gpointer data)
{
    (void)fd;
    FdWatch *w = data;
    if (w && w->cb) {
        w->cb(w->ud);
    }
    if (cond & (G_IO_HUP | G_IO_ERR | G_IO_NVAL)) {
        return G_SOURCE_REMOVE;
    }
    return G_SOURCE_CONTINUE;
}

void zmain_add_fd(int fd, ZInputNotify cb, void *userdata)
{
    if (fd < 0 || !cb) return;
    FdWatch *w = g_new0(FdWatch, 1);
    w->cb = cb;
    w->ud = userdata;
    g_unix_fd_add_full(G_PRIORITY_HIGH, fd,
                       G_IO_IN | G_IO_HUP | G_IO_ERR | G_IO_NVAL,
                       on_fd_ready, w, g_free);
}

/* Independent memory watchdog thread: if the UI ever accumulates a huge
 * display/update backlog (e.g. a stalled main loop while QEMU is delivering
 * large D-Bus updates), exit this process cleanly instead of letting the
 * kernel OOM-killer kill UI/QEMU and destabilize the whole appliance.  The
 * init respawn loop reconnects the UI to the still-running VMs. */
static void *zvmm_watchdog_thread(void *arg)
{
    long limit_mb = (long)(intptr_t)arg;
    if (limit_mb <= 0) return NULL;
    for (;;) {
        sleep(1);
        FILE *f = fopen("/proc/self/statm", "r");
        if (!f) continue;
        unsigned long size_pages = 0, rss_pages = 0;
        int ok = fscanf(f, "%lu %lu", &size_pages, &rss_pages);
        fclose(f);
        if (ok != 2) continue;
        long page_kb = sysconf(_SC_PAGESIZE) / 1024;
        if (page_kb <= 0) page_kb = 4;
        unsigned long rss_mb = rss_pages * (unsigned long)page_kb / 1024;
        if (rss_mb > (unsigned long)limit_mb) {
            dprintf(2, "zvmm: memory watchdog: RSS %lu MB > %ld MB, restarting UI\n", rss_mb, limit_mb);
            fflush(NULL);
            _exit(1);
        }
    }
    return NULL;
}

void zvmm_start_watchdog(int max_rss_mb)
{
    pthread_t th;
    if (max_rss_mb <= 0) return;
    if (pthread_create(&th, NULL, zvmm_watchdog_thread, (void *)(intptr_t)max_rss_mb) == 0) {
        pthread_detach(th);
    }
}

void zmain_run(ZTickFunc tick, void *userdata, int tick_ms)
{
    TickCtx ctx = { .tick = tick, .ud = userdata };
    guint src;
    guint s1, s2;

    g_loop = g_main_loop_new(NULL, FALSE);
    g_tick_removed = FALSE;
    src = g_timeout_add(tick_ms > 0 ? (guint)tick_ms : 16, on_tick, &ctx);
    s1 = g_unix_signal_add(SIGINT, on_signal, NULL);
    s2 = g_unix_signal_add(SIGTERM, on_signal, NULL);
    g_main_loop_run(g_loop);
    if (!g_tick_removed) {
        g_source_remove(src);
    }
    g_source_remove(s1);
    g_source_remove(s2);
    g_main_loop_unref(g_loop);
    g_loop = NULL;
}

void zmain_quit(void)
{
    if (g_loop) {
        g_main_loop_quit(g_loop);
    }
}

int zvmm_system_reboot(void)
{
    sync();
    return reboot(RB_AUTOBOOT);
}

int zvmm_system_poweroff(void)
{
    sync();
    return reboot(RB_POWER_OFF);
}

char *zvmm_read_file(const char *path, size_t *out_len)
{
    if (out_len) *out_len = 0;
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    if (fseek(f, 0, SEEK_END) != 0) { fclose(f); return NULL; }
    long sz = ftell(f);
    if (sz < 0) { fclose(f); return NULL; }
    if (fseek(f, 0, SEEK_SET) != 0) { fclose(f); return NULL; }
    char *buf = (char *)malloc((size_t)sz + 1);
    if (!buf) { fclose(f); return NULL; }
    size_t n = fread(buf, 1, (size_t)sz, f);
    fclose(f);
    buf[n] = 0;
    if (out_len) *out_len = n;
    return buf;
}

int zvmm_write_file(const char *path, const char *data, size_t len)
{
    char tmp[4096];
    snprintf(tmp, sizeof(tmp), "%s.tmp", path);
    FILE *f = fopen(tmp, "wb");
    if (!f) return -1;
    size_t n = fwrite(data, 1, len, f);
    if (fclose(f) != 0 || n != len) { unlink(tmp); return -1; }
    if (rename(tmp, path) != 0) { unlink(tmp); return -1; }
    return 0;
}

typedef struct {
    char *path;
    char *data;
    size_t len;
    int is_write;
    char *out;
    size_t out_len;
    int rc;
    int done;
    pthread_mutex_t mu;
    pthread_cond_t cv;
} TimeoutIoReq;

static void *timeout_io_thread(void *p)
{
    TimeoutIoReq *r = (TimeoutIoReq *)p;
    if (r->is_write) {
        r->rc = zvmm_write_file(r->path, r->data, r->len);
    } else {
        r->out = zvmm_read_file(r->path, &r->out_len);
        r->rc = r->out ? 0 : -1;
    }
    pthread_mutex_lock(&r->mu);
    r->done = 1;
    pthread_cond_signal(&r->cv);
    pthread_mutex_unlock(&r->mu);
    return NULL;
}

static int timeout_io_wait(TimeoutIoReq *r, pthread_t th, int timeout_ms)
{
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    ts.tv_sec += timeout_ms / 1000;
    ts.tv_nsec += (long)(timeout_ms % 1000) * 1000000L;
    if (ts.tv_nsec >= 1000000000L) {
        ts.tv_sec++;
        ts.tv_nsec -= 1000000000L;
    }
    pthread_mutex_lock(&r->mu);
    while (!r->done) {
        if (pthread_cond_timedwait(&r->cv, &r->mu, &ts) != 0) break;
    }
    int done = r->done;
    pthread_mutex_unlock(&r->mu);
    if (done) {
        pthread_join(th, NULL);
        return 0;
    }
    pthread_detach(th);
    return -1; /* worker still blocked; request intentionally leaked */
}

char *zvmm_read_file_timeout(const char *path, size_t *out_len, int timeout_ms)
{
    if (out_len) *out_len = 0;
    TimeoutIoReq *r = calloc(1, sizeof(*r));
    if (!r) return NULL;
    r->path = strdup(path ? path : "");
    if (!r->path) { free(r); return NULL; }
    r->is_write = 0;
    pthread_mutex_init(&r->mu, NULL);
    pthread_cond_init(&r->cv, NULL);
    pthread_t th;
    if (pthread_create(&th, NULL, timeout_io_thread, r) != 0) {
        free(r->path); pthread_mutex_destroy(&r->mu); pthread_cond_destroy(&r->cv); free(r); return NULL;
    }
    int timed_out = timeout_io_wait(r, th, timeout_ms);
    if (timed_out) return NULL;
    char *out = r->out;
    size_t len = r->out_len;
    pthread_mutex_destroy(&r->mu);
    pthread_cond_destroy(&r->cv);
    free(r->path);
    free(r);
    if (out_len) *out_len = len;
    return out;
}

int zvmm_write_file_timeout(const char *path, const char *data, size_t len, int timeout_ms)
{
    TimeoutIoReq *r = calloc(1, sizeof(*r));
    if (!r) return -1;
    r->path = strdup(path ? path : "");
    r->data = malloc(len ? len : 1);
    if (!r->path || !r->data) {
        free(r->path); free(r->data); free(r); return -1;
    }
    if (len) memcpy(r->data, data, len);
    r->len = len;
    r->is_write = 1;
    pthread_mutex_init(&r->mu, NULL);
    pthread_cond_init(&r->cv, NULL);
    pthread_t th;
    if (pthread_create(&th, NULL, timeout_io_thread, r) != 0) {
        free(r->path); free(r->data); pthread_mutex_destroy(&r->mu); pthread_cond_destroy(&r->cv); free(r); return -1;
    }
    int timed_out = timeout_io_wait(r, th, timeout_ms);
    if (timed_out) return -2;
    int rc = r->rc;
    pthread_mutex_destroy(&r->mu);
    pthread_cond_destroy(&r->cv);
    free(r->path);
    free(r->data);
    free(r);
    return rc;
}

int zvmm_plugin_spawn(const char *dir, const char *entry, const char *id,
                       const char *log_path, int *in_fd_out, int *out_fd_out, int *pid_out)
{
    if (!dir || !entry || !id || !in_fd_out || !out_fd_out || !pid_out) return -1;
    int in_pipe[2] = { -1, -1 };
    int out_pipe[2] = { -1, -1 };
    if (pipe(in_pipe) != 0) return -1;
    if (pipe(out_pipe) != 0) { close(in_pipe[0]); close(in_pipe[1]); return -1; }
    pid_t pid = fork();
    if (pid < 0) {
        close(in_pipe[0]); close(in_pipe[1]);
        close(out_pipe[0]); close(out_pipe[1]);
        return -1;
    }
    if (pid == 0) {
        dup2(in_pipe[0], STDIN_FILENO);
        dup2(out_pipe[1], STDOUT_FILENO);
        int logfd = open(log_path ? log_path : "/dev/null", O_WRONLY | O_CREAT | O_APPEND, 0644);
        if (logfd >= 0) { dup2(logfd, STDERR_FILENO); if (logfd > 2) close(logfd); }
        else { dup2(out_pipe[1], STDERR_FILENO); }
        close(in_pipe[0]); close(in_pipe[1]);
        close(out_pipe[0]); close(out_pipe[1]);
        for (int cfd = 3; cfd < 1024; cfd++) close(cfd);
        if (chdir(dir) != 0) _exit(126);
        setenv("PATH", "/bin:/sbin:/usr/bin:/usr/sbin", 1);
        setenv("HOME", "/tmp", 1);
        setenv("TERM", "linux", 1);
        setenv("ZVMM_PLUGIN_ID", id, 1);
        setenv("ZVMM_PLUGIN_DIR", dir, 1);
        setenv("ZVMM_HOST_VERSION", "v60", 1);
        setenv("ZVMM_PLUGIN_UI", "1", 1);
        execl(entry, entry, (char *)NULL);
        _exit(127);
    }
    close(in_pipe[0]);
    close(out_pipe[1]);
    int fl = fcntl(out_pipe[0], F_GETFL, 0);
    if (fl >= 0) fcntl(out_pipe[0], F_SETFL, fl | O_NONBLOCK);
    fl = fcntl(in_pipe[1], F_GETFL, 0);
    if (fl >= 0) fcntl(in_pipe[1], F_SETFL, fl | O_NONBLOCK);
    *in_fd_out = in_pipe[1];
    *out_fd_out = out_pipe[0];
    *pid_out = (int)pid;
    return 0;
}

int zvmm_plugin_stop_wait(int pid)
{
    if (pid <= 0) return 1;
    kill(pid, SIGTERM);
    int st = 0;
    for (int i = 0; i < 40; i++) {
        pid_t r = waitpid(pid, &st, WNOHANG);
        if (r == pid) return 1;
        if (r < 0) return 1;
        usleep(10000);
    }
    kill(pid, SIGKILL);
    for (int i = 0; i < 20; i++) {
        pid_t r = waitpid(pid, &st, WNOHANG);
        if (r == pid || r < 0) return 1;
        usleep(10000);
    }
    return 0;
}

int zvmm_plugin_stop(int pid)
{
    if (pid <= 0) return 0;
    kill(pid, SIGTERM);
    return 0;
}

int zvmm_plugin_reap(int pid)
{
    if (pid <= 0) return 1;
    int st = 0;
    pid_t r = waitpid(pid, &st, WNOHANG);
    if (r == pid) return 1;
    if (r == 0) return 0;
    return 1;
}

int zvmm_plugin_kill(int pid)
{
    if (pid <= 0) return 0;
    kill(pid, SIGKILL);
    int st = 0;
    waitpid(pid, &st, WNOHANG);
    return 0;
}

int zvmm_remove_file(const char *path)
{
    return unlink(path);
}

int zvmm_create_disk(const char *path, int size_mb)
{
    char size[64];
    snprintf(size, sizeof(size), "%dM", size_mb);
    pid_t pid = fork();
    if (pid < 0) return -1;
    if (pid == 0) {
        execl("/usr/bin/qemu-img", "qemu-img", "create", "-f", "qcow2", path, size, (char *)NULL);
        _exit(127);
    }
    int st = 0;
    if (waitpid(pid, &st, 0) != pid) return -1;
    if (WIFEXITED(st)) return WEXITSTATUS(st);
    return -1;
}

int zvmm_list_dir(const char *path, char *out, size_t cap)
{
    if (!path || !out || cap < 2) return -1;
    out[0] = 0;
    DIR *d = opendir(path);
    if (!d) return -1;
    struct Ent { char name[256]; int is_dir; unsigned long long size; };
    struct Ent *ents = (struct Ent *)calloc(200, sizeof(struct Ent));
    if (!ents) { closedir(d); return -1; }
    int n = 0;
    struct dirent *de;
    while ((de = readdir(d)) != NULL) {
        if (strcmp(de->d_name, ".") == 0 || strcmp(de->d_name, "..") == 0) continue;
        if (n >= 200) break;
        char full[2048];
        snprintf(full, sizeof(full), "%s/%s", path, de->d_name);
        struct stat st;
        if (stat(full, &st) != 0) continue;
        snprintf(ents[n].name, sizeof(ents[n].name), "%s", de->d_name);
        ents[n].is_dir = S_ISDIR(st.st_mode) ? 1 : 0;
        ents[n].size = (unsigned long long)st.st_size;
        n++;
    }
    closedir(d);
    /* sort: dirs first then case-insensitive name */
    for (int i = 0; i < n; i++) {
        for (int j = i + 1; j < n; j++) {
            int swap = 0;
            if (ents[i].is_dir != ents[j].is_dir) swap = ents[j].is_dir > ents[i].is_dir;
            else if (strcasecmp(ents[i].name, ents[j].name) > 0) swap = 1;
            if (swap) { struct Ent t = ents[i]; ents[i] = ents[j]; ents[j] = t; }
        }
    }
    size_t used = 0;
    for (int i = 0; i < n; i++) {
        int w = snprintf(out + used, cap - used, "%c\t%s\t%llu\n",
                         ents[i].is_dir ? 'D' : 'F', ents[i].name, ents[i].size);
        if (w < 0 || (size_t)w >= cap - used) break;
        used += (size_t)w;
    }
    free(ents);
    return n;
}

int zvmm_file_preview(const char *path, char *out, size_t cap)
{
    if (!path || !out || cap < 2) return -1;
    FILE *f = fopen(path, "rb");
    if (!f) return -1;
    size_t n = fread(out, 1, cap - 1, f);
    fclose(f);
    out[n] = 0;
    for (size_t i = 0; i < n; i++) {
        unsigned char c = (unsigned char)out[i];
        if (c == 0) { n = i; out[n] = 0; break; }
        if (c != '\n' && c != '\r' && c != '\t' && (c < 32 || c == 127)) out[i] = '.';
    }
    return (int)n;
}

static void net_append(char *out, size_t cap, size_t *used, const char *fmt, ...)
{
    if (*used >= cap) return;
    va_list ap;
    va_start(ap, fmt);
    int w = vsnprintf(out + *used, cap - *used, fmt, ap);
    va_end(ap);
    if (w > 0 && (size_t)w < cap - *used) *used += (size_t)w;
}

static void net_read_file(const char *path, char *buf, size_t cap)
{
    if (!buf || cap == 0) return;
    buf[0] = 0;
    FILE *f = fopen(path, "r");
    if (!f) return;
    if (fgets(buf, (int)cap, f)) {
        size_t n = strlen(buf);
        while (n > 0 && (buf[n - 1] == '\n' || buf[n - 1] == '\r')) buf[--n] = 0;
    }
    fclose(f);
}

static void net_conf_get(const char *path, const char *key, char *out, size_t cap)
{
    if (!out || cap == 0) return;
    out[0] = 0;
    FILE *f = fopen(path, "r");
    if (!f) return;
    char line[512];
    size_t kl = strlen(key);
    while (fgets(line, sizeof(line), f)) {
        size_t n = strlen(line);
        while (n > 0 && (line[n - 1] == '\n' || line[n - 1] == '\r')) line[--n] = 0;
        if (strncmp(line, key, kl) == 0 && line[kl] == '=') {
            const char *v = line + kl + 1;
            while (*v == ' ' || *v == '\t') v++;
            snprintf(out, cap, "%s", v);
            break;
        }
    }
    fclose(f);
}

struct NetV4 { char name[IFNAMSIZ]; char ip[INET_ADDRSTRLEN]; int prefix; };
struct NetIfEnt { char name[32]; int score; };

static const struct NetV4 *net_find_v4(const struct NetV4 *v4, int n, const char *name)
{
    for (int i = 0; i < n; i++) if (strcmp(v4[i].name, name) == 0) return &v4[i];
    return NULL;
}

static int net_read_carrier(const char *name)
{
    char p[128], b[32];
    snprintf(p, sizeof(p), "/sys/class/net/%s/carrier", name);
    net_read_file(p, b, sizeof(b));
    return b[0] == '1';
}

static int net_is_wifi(const char *name)
{
    char p[128];
    snprintf(p, sizeof(p), "/sys/class/net/%s/wireless", name);
    if (access(p, F_OK) == 0) return 1;
    snprintf(p, sizeof(p), "/sys/class/net/%s/phy80211", name);
    return access(p, F_OK) == 0;
}

static int net_is_bridge(const char *name)
{
    char p[128];
    snprintf(p, sizeof(p), "/sys/class/net/%s/bridge", name);
    return access(p, F_OK) == 0;
}

int zvmm_net_info(char *out, size_t cap)
{
    if (!out || cap < 2) return -1;
    size_t used = 0;
    out[0] = 0;

    struct NetV4 v4[32];
    int nv4 = 0;
    struct ifaddrs *ifas = NULL;
    if (getifaddrs(&ifas) == 0) {
        for (struct ifaddrs *ifa = ifas; ifa; ifa = ifa->ifa_next) {
            if (!ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_INET) continue;
            if (ifa->ifa_flags & IFF_LOOPBACK) continue;
            if (nv4 >= 32) break;
            struct sockaddr_in *sin = (struct sockaddr_in *)ifa->ifa_addr;
            int prefix = 0;
            if (ifa->ifa_netmask) {
                struct sockaddr_in *ms = (struct sockaddr_in *)ifa->ifa_netmask;
                uint32_t m = ntohl(ms->sin_addr.s_addr);
                while (m & 0x80000000u) { prefix++; m <<= 1; }
            }
            snprintf(v4[nv4].name, sizeof(v4[nv4].name), "%s", ifa->ifa_name);
            inet_ntop(AF_INET, &sin->sin_addr, v4[nv4].ip, sizeof(v4[nv4].ip));
            v4[nv4].prefix = prefix;
            nv4++;
        }
        freeifaddrs(ifas);
    }

    /* default gateway + output interface from /proc/net/route */
    char gw_ip[64] = "", gw_if[32] = "";
    FILE *rf = fopen("/proc/net/route", "r");
    if (rf) {
        char line[512];
        if (fgets(line, sizeof(line), rf) != NULL) {
            while (fgets(line, sizeof(line), rf)) {
                char iface[64]; unsigned int dest, gw, flags;
                if (sscanf(line, "%63s %x %x %x", iface, &dest, &gw, &flags) == 4 && dest == 0 && (flags & 2)) {
                    struct in_addr a; a.s_addr = gw;
                    inet_ntop(AF_INET, &a, gw_ip, sizeof(gw_ip));
                    snprintf(gw_if, sizeof(gw_if), "%s", iface);
                    break;
                }
            }
        }
        fclose(rf);
    }

    /* configured host interface from ZVMM_DATA/config/network.conf */
    char cfg_if[64] = "", cfg_mode[32] = "";
    net_conf_get("/mnt/appdata/config/network.conf", "iface", cfg_if, sizeof(cfg_if));
    net_conf_get("/mnt/appdata/config/network.conf", "mode", cfg_mode, sizeof(cfg_mode));

    /* collect interesting network interfaces */
    struct NetIfEnt ents[32];
    int ne = 0;
    DIR *nd = opendir("/sys/class/net");
    if (nd) {
        struct dirent *de;
        while ((de = readdir(nd)) && ne < 32) {
            const char *nm = de->d_name;
            if (nm[0] == '.' || strcmp(nm, "lo") == 0) continue;
            if (strncmp(nm, "zvmm-", 5) == 0 || strncmp(nm, "tap", 3) == 0 ||
                strncmp(nm, "tun", 3) == 0 || strncmp(nm, "veth", 4) == 0 ||
                strncmp(nm, "docker", 6) == 0 || strncmp(nm, "virbr", 5) == 0) continue;
            int score = 4;
            if (gw_if[0] && strcmp(nm, gw_if) == 0) score = 0;
            else if (strncmp(nm, "eth", 3) == 0 || strncmp(nm, "en", 2) == 0) score = 1;
            else if (strncmp(nm, "wl", 2) == 0) score = 2;
            else if (strncmp(nm, "br", 2) == 0) score = 3;
            snprintf(ents[ne].name, sizeof(ents[ne].name), "%s", nm);
            ents[ne].score = score;
            ne++;
        }
        closedir(nd);
    }
    for (int i = 0; i < ne; i++) {
        for (int j = i + 1; j < ne; j++) {
            if (ents[j].score < ents[i].score || (ents[j].score == ents[i].score && strcmp(ents[j].name, ents[i].name) < 0)) {
                struct NetIfEnt t = ents[i]; ents[i] = ents[j]; ents[j] = t;
            }
        }
    }
    char host_if[32] = "";
    if (gw_if[0]) snprintf(host_if, sizeof(host_if), "%s", gw_if);
    else if (cfg_if[0]) snprintf(host_if, sizeof(host_if), "%s", cfg_if);
    else if (ne > 0) snprintf(host_if, sizeof(host_if), "%s", ents[0].name);
    if (host_if[0]) net_append(out, cap, &used, "HOST %s\n", host_if);
    if (gw_ip[0]) net_append(out, cap, &used, "GW %s\n", gw_ip);
    else net_append(out, cap, &used, "GW -\n");

    for (int i = 0; i < ne; i++) {
        const char *nm = ents[i].name;
        char p[160], mac[64] = "-", oper[32] = "unknown", speed[32] = "-", master[32] = "-";
        snprintf(p, sizeof(p), "/sys/class/net/%s/address", nm);
        net_read_file(p, mac, sizeof(mac));
        if (!mac[0]) snprintf(mac, sizeof(mac), "-");
        snprintf(p, sizeof(p), "/sys/class/net/%s/operstate", nm);
        net_read_file(p, oper, sizeof(oper));
        if (!oper[0]) snprintf(oper, sizeof(oper), "unknown");
        snprintf(p, sizeof(p), "/sys/class/net/%s/speed", nm);
        net_read_file(p, speed, sizeof(speed));
        if (!speed[0]) snprintf(speed, sizeof(speed), "-");
        snprintf(p, sizeof(p), "/sys/class/net/%s/master", nm);
        char lb[PATH_MAX];
        ssize_t ln = readlink(p, lb, sizeof(lb) - 1);
        if (ln > 0) {
            lb[ln] = 0;
            char *sl = strrchr(lb, '/');
            snprintf(master, sizeof(master), "%s", sl ? sl + 1 : lb);
        }
        const struct NetV4 *va = net_find_v4(v4, nv4, nm);
        char ipbuf[64];
        if (va) snprintf(ipbuf, sizeof(ipbuf), "%s/%d", va->ip, va->prefix);
        else snprintf(ipbuf, sizeof(ipbuf), "-");
        const char *type = net_is_wifi(nm) ? "wifi" : (net_is_bridge(nm) ? "bridge" : "wired");
        const char *cfg = "unknown";
        if (strcmp(nm, cfg_if) == 0) {
            if (strcmp(cfg_mode, "dhcp") == 0) cfg = "dhcp";
            else if (strcmp(cfg_mode, "static") == 0) cfg = "static";
        }
        net_append(out, cap, &used,
                   "IF %s %s mac=%s state=%s carrier=%d master=%s speed=%s type=%s cfg=%s\n",
                   nm, ipbuf, mac, oper, net_read_carrier(nm), master, speed, type, cfg);
    }

    /* DNS servers */
    FILE *df = fopen("/etc/resolv.conf", "r");
    if (df) {
        char line[256];
        while (fgets(line, sizeof(line), df)) {
            if (strncmp(line, "nameserver", 10) == 0) {
                char *p = line + 10;
                while (*p == ' ' || *p == '\t') p++;
                char *e = p + strlen(p);
                while (e > p && (e[-1] == '\n' || e[-1] == '\r' || e[-1] == ' ' || e[-1] == '\t')) *--e = 0;
                if (*p) net_append(out, cap, &used, "DNS %s\n", p);
            }
        }
        fclose(df);
    }

    /* virtual bridge configuration / DHCP / NAT summary */
    char br[32] = "br0";
    char brcfg[32] = "";
    net_conf_get("/mnt/appdata/config/bridge.conf", "name", brcfg, sizeof(brcfg));
    if (brcfg[0]) snprintf(br, sizeof(br), "%s", brcfg);
    char br_ip[64] = "-";
    const struct NetV4 *bv = net_find_v4(v4, nv4, br);
    if (bv) snprintf(br_ip, sizeof(br_ip), "%s/%d", bv->ip, bv->prefix);
    char pool_start[64] = "", pool_end[64] = "", lease_s[32] = "", br_dns[128] = "";
    char ucpath[128];
    snprintf(ucpath, sizeof(ucpath), "/run/udhcpd-%s.conf", br);
    FILE *uf = fopen(ucpath, "r");
    if (uf) {
        char line[256];
        while (fgets(line, sizeof(line), uf)) {
            char *p = line;
            if (strncmp(p, "start ", 6) == 0) sscanf(p + 6, "%63s", pool_start);
            else if (strncmp(p, "end ", 4) == 0) sscanf(p + 4, "%63s", pool_end);
            else if (strncmp(p, "opt lease ", 10) == 0) sscanf(p + 10, "%31s", lease_s);
            else if (strncmp(p, "opt dns ", 8) == 0) {
                size_t n = strlen(p + 8);
                while (n > 0 && (p[8 + n - 1] == '\n' || p[8 + n - 1] == '\r')) n--;
                snprintf(br_dns, sizeof(br_dns), "%.*s", (int)n, p + 8);
            }
        }
        fclose(uf);
    }
    if (!pool_start[0]) snprintf(pool_start, sizeof(pool_start), "192.168.100.100");
    if (!pool_end[0]) snprintf(pool_end, sizeof(pool_end), "192.168.100.199");
    if (!lease_s[0]) snprintf(lease_s, sizeof(lease_s), "86400");
    if (!br_dns[0]) snprintf(br_dns, sizeof(br_dns), "-");
    char ports[256] = "";
    size_t pu = 0;
    char bdir[128];
    snprintf(bdir, sizeof(bdir), "/sys/class/net/%s/brif", br);
    DIR *bd = opendir(bdir);
    if (bd) {
        struct dirent *de;
        while ((de = readdir(bd))) {
            if (de->d_name[0] == '.') continue;
            if (pu && pu + 1 < sizeof(ports)) ports[pu++] = ',';
            int w = snprintf(ports + pu, sizeof(ports) - pu, "%s", de->d_name);
            if (w > 0) pu += (size_t)w;
        }
        closedir(bd);
    }
    if (!ports[0]) snprintf(ports, sizeof(ports), "-");
    char nat_file[4096]; net_read_file("/run/zvmm-nat.nft", nat_file, sizeof(nat_file));
    int nat_on = strstr(nat_file, "masquerade") != NULL;
    char nat_up[32] = "-";
    if (nat_on) {
        char *p = strstr(nat_file, "oifname");
        if (p) {
            p = strchr(p, '"');
            if (p) { p++; char *e = strchr(p, '"'); if (e) snprintf(nat_up, sizeof(nat_up), "%.*s", (int)(e - p), p); }
        }
    }
    char fw[16] = "0";
    net_read_file("/proc/sys/net/ipv4/ip_forward", fw, sizeof(fw));
    net_append(out, cap, &used,
               "BRIDGE name=%s ip=%s pool=%s-%s lease=%s dns=%s ports=%s nat=%s uplink=%s\n",
               br, br_ip, pool_start, pool_end, lease_s, br_dns, ports, nat_on ? "on" : "off", nat_up);
    net_append(out, cap, &used, "FORWARD %s\n", fw[0] ? fw : "0");

    char lpath[128];
    snprintf(lpath, sizeof(lpath), "/run/udhcpd-%s.leases", br);
    FILE *lf = fopen(lpath, "r");
    if (lf) {
        char line[512];
        int lc = 0;
        while (fgets(line, sizeof(line), lf) && lc < 32) {
            unsigned long long exp = 0; char mac[64] = "", ip[64] = "", host[128] = "";
            if (sscanf(line, "%llu %63s %63s %127s", &exp, mac, ip, host) >= 3) {
                net_append(out, cap, &used, "LEASE %s %s %s %llu\n", ip, mac, host[0] ? host : "-", exp);
                lc++;
            }
        }
        fclose(lf);
    }

    /* ARP neighbors */
    FILE *af = fopen("/proc/net/arp", "r");
    if (af) {
        char line[512];
        if (fgets(line, sizeof(line), af) != NULL) {
            int nc = 0;
            while (fgets(line, sizeof(line), af) && nc < 32) {
                char ip[64], hwtype[16], flags[16], mac[64], mask[32], dev[32];
                if (sscanf(line, "%63s %15s %15s %63s %31s %31s", ip, hwtype, flags, mac, mask, dev) == 6 &&
                    strcmp(mac, "00:00:00:00:00:00") != 0 && (strtoul(flags, NULL, 16) & 2)) {
                    net_append(out, cap, &used, "NEIGH %s %s %s\n", ip, mac, dev);
                    nc++;
                }
            }
        }
        fclose(af);
    }

    /* Bluetooth adapters */
    DIR *bd2 = opendir("/sys/class/bluetooth");
    if (bd2) {
        struct dirent *de;
        while ((de = readdir(bd2))) {
            if (de->d_name[0] == '.') continue;
            char ap[160], addr[64] = "";
            snprintf(ap, sizeof(ap), "/sys/class/bluetooth/%s/address", de->d_name);
            net_read_file(ap, addr, sizeof(addr));
            net_append(out, cap, &used, "BT %s %s\n", de->d_name, addr[0] ? addr : "-");
        }
        closedir(bd2);
    }
    return (int)used;
}

int zvmm_usb_host_scan(const char *buses_csv, char *out, size_t cap)
{
    if (!buses_csv || !out || cap < 2) return -1;
    out[0] = 0;
    unsigned buses[16];
    int nb = 0;
    const char *p = buses_csv;
    while (*p && nb < 16) {
        while (*p == ' ' || *p == '\t' || *p == ',') p++;
        if (!*p) break;
        if (*p < '0' || *p > '9') return -1;
        unsigned v = 0;
        while (*p >= '0' && *p <= '9') { v = v * 10 + (unsigned)(*p - '0'); p++; }
        if (*p && *p != ',' && *p != ' ' && *p != '\t') return -1;
        buses[nb++] = v;
    }
    if (nb == 0) return 0;
    DIR *d = opendir("/sys/bus/usb/devices");
    if (!d) return -1;
    size_t used = 0;
    int count = 0;
    struct dirent *de;
    while ((de = readdir(d))) {
        const char *nm = de->d_name;
        if (nm[0] == '.' || strncmp(nm, "usb", 3) == 0) continue;
        if (strchr(nm, ':')) continue; /* skip interface entries */
        const char *dash = strchr(nm, '-');
        if (!dash || dash == nm) continue;
        unsigned bus = 0;
        int ok = 1;
        for (const char *q = nm; q < dash; q++) {
            if (*q < '0' || *q > '9') { ok = 0; break; }
            bus = bus * 10 + (unsigned)(*q - '0');
        }
        if (!ok) continue;
        int wanted = 0;
        for (int i = 0; i < nb; i++) if (buses[i] == bus) { wanted = 1; break; }
        if (!wanted) continue;
        char path[256], num[32], cls[16];
        snprintf(path, sizeof(path), "/sys/bus/usb/devices/%s/devnum", nm);
        net_read_file(path, num, sizeof(num));
        if (!num[0]) continue;
        snprintf(path, sizeof(path), "/sys/bus/usb/devices/%s/bDeviceClass", nm);
        net_read_file(path, cls, sizeof(cls));
        if (strcmp(cls, "09") == 0) continue; /* external hub: pass its children instead */
        net_append(out, cap, &used, "USBHOST bus=%u addr=%s port=%s\n", bus, num, dash + 1);
        count++;
    }
    closedir(d);
    return count;
}

int zvmm_shell_exec(const char *cmd, char *out, size_t cap, int timeout_ms)
{
    if (!cmd || !out || cap < 2) return -1;
    out[0] = 0;
    if (timeout_ms <= 0) timeout_ms = 5000;
    int fds[2];
    if (pipe(fds) != 0) return -1;
    pid_t pid = fork();
    if (pid < 0) { close(fds[0]); close(fds[1]); return -1; }
    if (pid == 0) {
        close(fds[0]);
        dup2(fds[1], 1);
        dup2(fds[1], 2);
        int dn = open("/dev/null", O_RDONLY);
        if (dn >= 0) dup2(dn, 0);
        close(fds[1]);
        if (dn >= 0) close(dn);
        if (chdir("/") != 0) _exit(127);
        execl("/bin/busybox", "busybox", "sh", "-c", cmd, (char *)NULL);
        _exit(127);
    }
    close(fds[1]);
    size_t used = 0;
    int timed_out = 0;
    struct timespec start, now;
    clock_gettime(CLOCK_MONOTONIC, &start);
    while (1) {
        clock_gettime(CLOCK_MONOTONIC, &now);
        long elapsed = (now.tv_sec - start.tv_sec) * 1000 + (now.tv_nsec - start.tv_nsec) / 1000000;
        if (elapsed >= timeout_ms) { timed_out = 1; kill(pid, SIGKILL); break; }
        struct pollfd pfd = { .fd = fds[0], .events = POLLIN, .revents = 0 };
        int pr = poll(&pfd, 1, 50);
        if (pr > 0) {
            char tmp[4096];
            ssize_t n = read(fds[0], tmp, sizeof(tmp));
            if (n <= 0) break;
            if (used + (size_t)n < cap) {
                memcpy(out + used, tmp, (size_t)n);
                used += (size_t)n;
            }
        }
    }
    close(fds[0]);
    int st = 0;
    waitpid(pid, &st, 0);
    out[used] = 0;
    if (timed_out) return 124;
    if (WIFEXITED(st)) return WEXITSTATUS(st);
    return -1;
}


/* ===================== File manager helpers ===================== */

static int fs_run_shell(const char *cmd)
{
    pid_t pid = fork();
    if (pid < 0) return -1;
    if (pid == 0) {
        int dn = open("/dev/null", O_RDWR);
        if (dn >= 0) { dup2(dn, 0); dup2(dn, 1); dup2(dn, 2); }
        execl("/bin/busybox", "busybox", "sh", "-c", cmd, (char *)NULL);
        _exit(127);
    }
    int st = 0;
    while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
    if (WIFEXITED(st)) return WEXITSTATUS(st);
    return -1;
}

int zvmm_fs_usage(const char *path, unsigned long long *total_kb, unsigned long long *avail_kb)
{
    if (!path || !*path) return -1;
    struct statvfs st;
    if (statvfs(path, &st) != 0) return -1;
    unsigned long long bsize = (unsigned long long)st.f_frsize ? (unsigned long long)st.f_frsize : (unsigned long long)st.f_bsize;
    if (total_kb) *total_kb = ((unsigned long long)st.f_blocks * bsize) / 1024ULL;
    if (avail_kb) *avail_kb = ((unsigned long long)st.f_bavail * bsize) / 1024ULL;
    return 0;
}

int zvmm_vm_proc_metrics(const char *name, char *out, size_t cap)
{
    if (!name || !*name || !out || cap < 2) return -1;
    out[0] = 0;
    DIR *pd = opendir("/proc");
    if (!pd) return -1;
    int found_pid = 0;
    struct dirent *de;
    while ((de = readdir(pd))) {
        if (de->d_name[0] < '0' || de->d_name[0] > '9') continue;
        char cpath[128];
        snprintf(cpath, sizeof(cpath), "/proc/%s/cmdline", de->d_name);
        FILE *cf = fopen(cpath, "rb");
        if (!cf) continue;
        char cmdbuf[4096];
        size_t cn = fread(cmdbuf, 1, sizeof(cmdbuf) - 1, cf);
        fclose(cf);
        if (cn == 0) continue;
        cmdbuf[cn] = 0;
        if (strstr(cmdbuf, "qemu-system") == NULL) continue;
        int match = 0;
        size_t pos = 0;
        int want_next = 0;
        while (pos < cn) {
            const char *tok = cmdbuf + pos;
            size_t tl = strlen(tok);
            if (tl == 0) { pos++; continue; }
            if (want_next) {
                if (strcmp(tok, name) == 0) { match = 1; break; }
                want_next = 0;
            } else if (strcmp(tok, "-name") == 0) {
                want_next = 1;
            }
            pos += tl + 1;
        }
        if (!match) continue;
        found_pid = atoi(de->d_name);
        break;
    }
    closedir(pd);
    if (found_pid <= 0) {
        snprintf(out, cap, "pid=0 cpu_ticks=0 rss_kb=0 read_bytes=0 write_bytes=0\n");
        return 0;
    }
    unsigned long long cpu_ticks = 0, rss_kb = 0, rd = 0, wr = 0;
    char p[128], buf[8192];
    snprintf(p, sizeof(p), "/proc/%d/stat", found_pid);
    FILE *sf = fopen(p, "r");
    if (sf) {
        size_t n = fread(buf, 1, sizeof(buf) - 1, sf);
        fclose(sf);
        buf[n] = 0;
        char *rp = strrchr(buf, ')');
        if (rp) {
            char *q = rp + 1;
            int idx = 0;
            char *save = NULL;
            for (char *tok = strtok_r(q, " \t\n", &save); tok; tok = strtok_r(NULL, " \t\n", &save), idx++) {
                if (idx == 11) cpu_ticks += strtoull(tok, NULL, 10);
                else if (idx == 12) cpu_ticks += strtoull(tok, NULL, 10);
            }
        }
    }
    snprintf(p, sizeof(p), "/proc/%d/status", found_pid);
    FILE *stf = fopen(p, "r");
    if (stf) {
        char line[256];
        while (fgets(line, sizeof(line), stf)) {
            if (strncmp(line, "VmRSS:", 6) == 0) { sscanf(line + 6, "%llu", &rss_kb); break; }
        }
        fclose(stf);
    }
    snprintf(p, sizeof(p), "/proc/%d/io", found_pid);
    FILE *iof = fopen(p, "r");
    if (iof) {
        char line[256];
        while (fgets(line, sizeof(line), iof)) {
            if (strncmp(line, "read_bytes:", 11) == 0) sscanf(line + 11, "%llu", &rd);
            else if (strncmp(line, "write_bytes:", 12) == 0) sscanf(line + 12, "%llu", &wr);
        }
        fclose(iof);
    }
    snprintf(out, cap, "pid=%d cpu_ticks=%llu rss_kb=%llu read_bytes=%llu write_bytes=%llu\n",
             found_pid, cpu_ticks, rss_kb, rd, wr);
    return 0;
}

int zvmm_tap_cleanup(const char *name)
{
    if (!name || !*name || strlen(name) > 15) return -1;
    const char *allowed = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-";
    if (strspn(name, allowed) != strlen(name)) return -1;
    char cmd[256];
    snprintf(cmd, sizeof(cmd), "/bin/busybox ip link delete '%s' 2>/dev/null || true", name);
    return fs_run_shell(cmd);
}

int zvmm_fs_mkdir(const char *path)
{
    if (!path || !*path) return -1;
    if (mkdir(path, 0755) == 0) return 0;
    return errno == EEXIST ? -2 : -1;
}

int zvmm_fs_create_file(const char *path)
{
    if (!path || !*path) return -1;
    int fd = open(path, O_WRONLY | O_CREAT | O_EXCL, 0644);
    if (fd < 0) return errno == EEXIST ? -2 : -1;
    close(fd);
    return 0;
}

static int fs_copy_rec(const char *src, const char *dst)
{
    struct stat st;
    if (lstat(src, &st) != 0) return -1;
    if (S_ISDIR(st.st_mode)) {
        if (mkdir(dst, st.st_mode & 07777) != 0 && errno != EEXIST) return -1;
        DIR *d = opendir(src);
        if (!d) return -1;
        struct dirent *de;
        int rc = 0;
        while ((de = readdir(d)) != NULL) {
            if (strcmp(de->d_name, ".") == 0 || strcmp(de->d_name, "..") == 0) continue;
            char sp[PATH_MAX], dp[PATH_MAX];
            snprintf(sp, sizeof(sp), "%s/%s", src, de->d_name);
            snprintf(dp, sizeof(dp), "%s/%s", dst, de->d_name);
            if (fs_copy_rec(sp, dp) != 0) { rc = -1; break; }
        }
        closedir(d);
        return rc;
    }
    if (S_ISLNK(st.st_mode)) {
        char lbuf[PATH_MAX];
        ssize_t n = readlink(src, lbuf, sizeof(lbuf) - 1);
        if (n < 0) return -1;
        lbuf[n] = 0;
        unlink(dst);
        return symlink(lbuf, dst);
    }
    if (S_ISREG(st.st_mode)) {
        int in = open(src, O_RDONLY);
        if (in < 0) return -1;
        int out = open(dst, O_WRONLY | O_CREAT | O_TRUNC, st.st_mode & 07777);
        if (out < 0) { close(in); return -1; }
        char buf[65536];
        ssize_t n;
        int rc = 0;
        while ((n = read(in, buf, sizeof(buf))) > 0) {
            ssize_t off = 0;
            while (off < n) {
                ssize_t w = write(out, buf + off, (size_t)(n - off));
                if (w <= 0) { rc = -1; break; }
                off += w;
            }
            if (rc != 0) break;
        }
        if (n < 0) rc = -1;
        close(in);
        close(out);
        return rc;
    }
    return -1;
}

static int fs_rm_rec(const char *path)
{
    struct stat st;
    if (lstat(path, &st) != 0) return -1;
    if (S_ISDIR(st.st_mode)) {
        DIR *d = opendir(path);
        if (!d) return -1;
        struct dirent *de;
        int rc = 0;
        while ((de = readdir(d)) != NULL) {
            if (strcmp(de->d_name, ".") == 0 || strcmp(de->d_name, "..") == 0) continue;
            char cp[PATH_MAX];
            snprintf(cp, sizeof(cp), "%s/%s", path, de->d_name);
            if (fs_rm_rec(cp) != 0) { rc = -1; break; }
        }
        closedir(d);
        if (rc == 0 && rmdir(path) != 0) rc = -1;
        return rc;
    }
    return unlink(path);
}

int zvmm_fs_delete(const char *path)
{
    if (!path || !*path || strcmp(path, "/") == 0) return -1;
    return fs_rm_rec(path);
}

int zvmm_fs_copy(const char *src, const char *dst)
{
    if (!src || !dst || !*src || !*dst) return -1;
    if (strcmp(src, dst) == 0) return -2;
    struct stat st;
    if (lstat(dst, &st) == 0) fs_rm_rec(dst);
    return fs_copy_rec(src, dst);
}

int zvmm_fs_rename(const char *oldp, const char *newp)
{
    if (!oldp || !newp || !*oldp || !*newp) return -1;
    if (strcmp(oldp, newp) == 0) return 0;
    if (rename(oldp, newp) == 0) return 0;
    if (errno != EXDEV) return -1;
    if (fs_copy_rec(oldp, newp) != 0) return -1;
    if (fs_rm_rec(oldp) != 0) return -1;
    return 0;
}

int zvmm_fs_move(const char *src, const char *dst)
{
    return zvmm_fs_rename(src, dst);
}

static int usb_dev_mounted_exact(const char *base)
{
    FILE *f = fopen("/proc/mounts", "r");
    if (!f) return 0;
    char line[1024];
    int found = 0;
    while (fgets(line, sizeof(line), f)) {
        char dev[256], mp[512], type[64];
        if (sscanf(line, "%255s %511s %63s", dev, mp, type) == 3) {
            if (strncmp(dev, "/dev/", 5) == 0 && strcmp(dev + 5, base) == 0) { found = 1; break; }
        }
    }
    fclose(f);
    return found;
}

static int usb_disk_has_mounted_partition(const char *disk)
{
    FILE *f = fopen("/proc/mounts", "r");
    if (!f) return 0;
    char line[1024];
    size_t dl = strlen(disk);
    int found = 0;
    while (fgets(line, sizeof(line), f)) {
        char dev[256], mp[512], type[64];
        if (sscanf(line, "%255s %511s %63s", dev, mp, type) == 3) {
            if (strncmp(dev, "/dev/", 5) == 0) {
                const char *base = dev + 5;
                if (strncmp(base, disk, dl) == 0 && (base[dl] == 0 || (base[dl] >= '0' && base[dl] <= '9'))) {
                    found = 1;
                    break;
                }
            }
        }
    }
    fclose(f);
    return found;
}

static void usb_prepare_base(char *base, size_t cap)
{
    snprintf(base, cap, "/mnt/usb");
    mkdir("/mnt/usb", 0755);
    char probe[PATH_MAX];
    snprintf(probe, sizeof(probe), "/mnt/usb/.wtest");
    if (mkdir(probe, 0755) == 0) {
        rmdir(probe);
        return;
    }
    /* rootfs is read-only: mount a tmpfs over /mnt/usb if the dir exists, otherwise use /run/usb */
    fs_run_shell("/bin/busybox mount -t tmpfs tmpfs /mnt/usb 2>/dev/null || true");
    if (mkdir(probe, 0755) == 0) {
        rmdir(probe);
        return;
    }
    snprintf(base, cap, "/run/usb");
    mkdir("/run/usb", 0755);
}

static int usb_try_mount_dev(const char *dev, const char *base_dir, char *mp_out, size_t cap)
{
    const char *name = strrchr(dev, '/');
    name = name ? name + 1 : dev;
    char mp[PATH_MAX];
    snprintf(mp, sizeof(mp), "%s/%.200s", base_dir, name);
    if (mkdir(mp, 0755) != 0 && errno != EEXIST) return -1;
    struct { const char *type; const char *opts; } types[] = {
        { "vfat", "iocharset=utf8" },
        { "exfat", "iocharset=utf8" },
        { "ntfs3", "iocharset=utf8" },
        { "ntfs", NULL },
        { "ext4", NULL },
        { "ext3", NULL },
        { "ext2", NULL },
        { "auto", NULL },
        { NULL, NULL },
    };
    for (int i = 0; types[i].type; i++) {
        char cmd[PATH_MAX * 2 + 160];
        if (types[i].opts)
            snprintf(cmd, sizeof(cmd), "/bin/busybox mount -t %s -o %s '%s' '%s' 2>/dev/null", types[i].type, types[i].opts, dev, mp);
        else
            snprintf(cmd, sizeof(cmd), "/bin/busybox mount -t %s '%s' '%s' 2>/dev/null", types[i].type, dev, mp);
        if (fs_run_shell(cmd) == 0) {
            if (mp_out && cap) snprintf(mp_out, cap, "%s", mp);
            return 1;
        }
    }
    rmdir(mp);
    return -1;
}

int zvmm_usb_toggle(char *mnt_out, size_t cap)
{
    if (mnt_out && cap) mnt_out[0] = 0;
    /* If something is already mounted under /mnt/usb, unmount it. */
    FILE *f = fopen("/proc/mounts", "r");
    char mounted[PATH_MAX] = "";
    if (f) {
        char line[1024];
        while (fgets(line, sizeof(line), f)) {
            char dev[256], mp[512], type[64];
            if (sscanf(line, "%255s %511s %63s", dev, mp, type) == 3) {
                if (strncmp(mp, "/mnt/usb/", 9) == 0 || strncmp(mp, "/run/usb/", 9) == 0) {
                    snprintf(mounted, sizeof(mounted), "%s", mp);
                    break;
                }
            }
        }
        fclose(f);
    }
    if (mounted[0]) {
        char cmd[PATH_MAX + 64];
        snprintf(cmd, sizeof(cmd), "/bin/busybox umount '%s'", mounted);
        int rc = fs_run_shell(cmd);
        if (rc == 0) {
            rmdir(mounted);
            return 0;
        }
        return -1;
    }
    char base_dir[32];
    usb_prepare_base(base_dir, sizeof(base_dir));
    /* Scan /sys/block for a real USB/removable disk that is not a system disk. */
    DIR *bd = opendir("/sys/block");
    if (!bd) return -1;
    struct dirent *de;
    int result = -1;
    while ((de = readdir(bd)) != NULL && result < 0) {
        const char *disk = de->d_name;
        if (strncmp(disk, "sd", 2) != 0 && strncmp(disk, "mmcblk", 6) != 0) continue;
        /* never touch the disk that backs the appliance rootfs/data/esp */
        if (usb_disk_has_mounted_partition(disk)) continue;
        if (usb_dev_mounted_exact(disk)) continue;
        char p[PATH_MAX], realp[PATH_MAX];
        int is_usb = 0;
        snprintf(p, sizeof(p), "/sys/block/%s", disk);
        if (realpath(p, realp) && strstr(realp, "/usb")) is_usb = 1;
        if (!is_usb) {
            snprintf(p, sizeof(p), "/sys/block/%s/device", disk);
            if (realpath(p, realp) && strstr(realp, "/usb")) is_usb = 1;
        }
        if (!is_usb) {
            snprintf(p, sizeof(p), "/sys/block/%s/removable", disk);
            FILE *rf = fopen(p, "r");
            if (rf) { int r = 0; if (fscanf(rf, "%d", &r) == 1 && r) is_usb = 1; fclose(rf); }
        }
        if (!is_usb) continue;
        /* Collect unmounted partitions; fall back to the whole disk. */
        char cands[16][64];
        int nc = 0;
        char dirp[PATH_MAX];
        snprintf(dirp, sizeof(dirp), "/sys/block/%s", disk);
        DIR *dd = opendir(dirp);
        if (dd) {
            struct dirent *pe;
            size_t dl = strlen(disk);
            while ((pe = readdir(dd)) != NULL && nc < 16) {
                if (strncmp(pe->d_name, disk, dl) != 0) continue;
                if (pe->d_name[dl] < '0' || pe->d_name[dl] > '9') continue;
                char pp[PATH_MAX];
                snprintf(pp, sizeof(pp), "/sys/block/%s/%s/partition", disk, pe->d_name);
                if (access(pp, F_OK) != 0) continue;
                if (usb_dev_mounted_exact(pe->d_name)) continue;
                snprintf(cands[nc], sizeof(cands[nc]), "%s", pe->d_name);
                nc++;
            }
            closedir(dd);
        }
        if (nc == 0) {
            snprintf(cands[0], sizeof(cands[0]), "%s", disk);
            nc = 1;
        }
        for (int i = 0; i < nc && result < 0; i++) {
            char dev[128];
            snprintf(dev, sizeof(dev), "/dev/%s", cands[i]);
            if (access(dev, F_OK) != 0) continue;
            result = usb_try_mount_dev(dev, base_dir, mnt_out, cap);
        }
    }
    closedir(bd);
    return result;
}

/* ===================== Service toggles (debugd / up2k) ===================== */

static int proc_count_cmd(const char *needle)
{
    DIR *pd = opendir("/proc");
    if (!pd) return 0;
    struct dirent *de;
    int count = 0;
    while ((de = readdir(pd))) {
        if (de->d_name[0] < '0' || de->d_name[0] > '9') continue;
        char cp[128];
        snprintf(cp, sizeof(cp), "/proc/%s/cmdline", de->d_name);
        FILE *f = fopen(cp, "rb");
        if (!f) continue;
        char buf[2048];
        size_t n = fread(buf, 1, sizeof(buf) - 1, f);
        fclose(f);
        if (n == 0) continue;
        buf[n] = 0;
        if (strstr(buf, needle) != NULL) count++;
    }
    closedir(pd);
    return count;
}

static int proc_kill_cmd(const char *needle)
{
    for (int pass = 0; pass < 2; pass++) {
        DIR *pd = opendir("/proc");
        if (!pd) return -1;
        struct dirent *de;
        while ((de = readdir(pd))) {
            if (de->d_name[0] < '0' || de->d_name[0] > '9') continue;
            pid_t pid = (pid_t)atoi(de->d_name);
            if (pid <= 1 || pid == getpid()) continue;
            char cp[128];
            snprintf(cp, sizeof(cp), "/proc/%s/cmdline", de->d_name);
            FILE *f = fopen(cp, "rb");
            if (!f) continue;
            char buf[2048];
            size_t n = fread(buf, 1, sizeof(buf) - 1, f);
            fclose(f);
            if (n == 0) continue;
            buf[n] = 0;
            if (strstr(buf, needle) != NULL) {
                if (de->d_name[0] == '\0') continue;
                kill(pid, pass == 0 ? SIGTERM : SIGKILL);
            }
        }
        closedir(pd);
        for (int i = 0; i < 20; i++) {
            if (proc_count_cmd(needle) == 0) return 0;
            usleep(25000);
        }
    }
    return proc_count_cmd(needle) == 0 ? 0 : -1;
}

static int spawn_daemon(char *const argv[], const char *logpath)
{
    pid_t pid = fork();
    if (pid < 0) return -1;
    if (pid == 0) {
        setsid();
        pid_t p2 = fork();
        if (p2 < 0) _exit(1);
        if (p2 > 0) _exit(0);
        int dn = open("/dev/null", O_RDONLY);
        if (dn >= 0) { dup2(dn, 0); if (dn > 2) close(dn); }
        int lf = open(logpath, O_WRONLY | O_CREAT | O_APPEND, 0644);
        if (lf >= 0) { dup2(lf, 1); dup2(lf, 2); if (lf > 2) close(lf); }
        execv(argv[0], argv);
        _exit(127);
    }
    int st = 0;
    while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
    return 0;
}

int zvmm_debugd_running(void)
{
    return proc_count_cmd("/usr/bin/zvmm-debugd") > 0 ? 1 : 0;
}

int zvmm_debugd_start(void)
{
    if (zvmm_debugd_running()) return 0;
    char *argv[] = { "/usr/bin/zvmm-debugd", "zvmm-debugd", "--port", "1234", NULL };
    if (spawn_daemon(argv, "/run/zvmm-debugd.log") != 0) return -1;
    for (int i = 0; i < 20; i++) {
        if (zvmm_debugd_running()) return 0;
        usleep(25000);
    }
    return zvmm_debugd_running() ? 0 : -1;
}

int zvmm_debugd_stop(void)
{
    if (!zvmm_debugd_running()) return 0;
    return proc_kill_cmd("/usr/bin/zvmm-debugd");
}

int zvmm_up2k_running(void)
{
    return proc_count_cmd("/usr/bin/up2k-server") > 0 ? 1 : 0;
}

int zvmm_up2k_start(void)
{
    if (zvmm_up2k_running()) return 0;
    mkdir("/mnt/appdata/share", 0755);
    char *argv[] = { "/usr/bin/up2k-server", "up2k-server", "-p", "3931", "-v", "/mnt/appdata/share", NULL };
    if (spawn_daemon(argv, "/out/uki-fileserver.log") != 0) return -1;
    for (int i = 0; i < 24; i++) {
        if (zvmm_up2k_running()) return 0;
        usleep(25000);
    }
    return zvmm_up2k_running() ? 0 : -1;
}

int zvmm_up2k_stop(void)
{
    if (!zvmm_up2k_running()) return 0;
    return proc_kill_cmd("/usr/bin/up2k-server");
}

int zvmm_host_net_apply(const char *ifname, const char *cidr, const char *gw, const char *dns)
{
    if (!ifname || !*ifname) return -1;
    const char *allowed = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._:-/";
    if (strspn(ifname, allowed) != strlen(ifname)) return -1;
    if (cidr && strspn(cidr, allowed) != strlen(cidr)) return -1;
    if (gw && strspn(gw, allowed) != strlen(gw)) return -1;
    if (dns && strspn(dns, "0123456789., ") != strlen(dns)) return -1;
    char cmd[2048];
    if (!cidr || !*cidr) {
        snprintf(cmd, sizeof(cmd),
                 "( /bin/busybox ip link set '%s' up; /bin/busybox udhcpc -i '%s' -n -q -t 6 -T 1 -s /etc/udhcpc/default.script ) > /run/zvmm-host-net-last.log 2>&1",
                 ifname, ifname);
        return fs_run_shell(cmd);
    }
    if (gw && *gw) {
        snprintf(cmd, sizeof(cmd),
                 "( /bin/busybox ip link set dev '%s' up; /bin/busybox ip addr flush dev '%s'; /bin/busybox ip addr add '%s' dev '%s'; /bin/busybox ip link set dev '%s' up; /bin/busybox ip route replace default via '%s' dev '%s' ) > /run/zvmm-host-net-last.log 2>&1",
                 ifname, ifname, cidr, ifname, ifname, gw, ifname);
    } else {
        snprintf(cmd, sizeof(cmd),
                 "( /bin/busybox ip link set dev '%s' up; /bin/busybox ip addr flush dev '%s'; /bin/busybox ip addr add '%s' dev '%s'; /bin/busybox ip link set dev '%s' up ) > /run/zvmm-host-net-last.log 2>&1",
                 ifname, ifname, cidr, ifname, ifname);
    }
    int rc = fs_run_shell(cmd);
    if (rc == 0 && dns && *dns) {
        FILE *rf = fopen("/run/resolv.conf", "w");
        if (rf) {
            char tmp[256];
            snprintf(tmp, sizeof(tmp), "%s", dns);
            char *save = NULL;
            for (char *tok = strtok_r(tmp, ", ", &save); tok; tok = strtok_r(NULL, ", ", &save)) {
                if (*tok) fprintf(rf, "nameserver %s\n", tok);
            }
            fclose(rf);
        }
    }
    if (rc == 0) {
        FILE *dn = fopen("/run/dhcp-ready", "w"); if (dn) fclose(dn);
    }
    return rc;
}

int zvmm_bridge_ensure(const char *name)
{
    if (!name || !*name) return -1;
    if (strlen(name) > 15) return -1;
    const char *allowed = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-";
    if (strspn(name, allowed) != strlen(name)) return -1;
    char cmd[1024];
    if (access("/usr/sbin/zvmm-bridge-up", X_OK) == 0) {
        snprintf(cmd, sizeof(cmd), "/usr/sbin/zvmm-bridge-up '%s' > /run/zvmm-bridge-last.log 2>&1", name);
    } else {
        snprintf(cmd, sizeof(cmd),
                 "/bin/busybox ip link show '%s' >/dev/null 2>&1 || "
                 "/bin/busybox ip link add name '%s' type bridge 2>/dev/null || "
                 "/bin/busybox brctl addbr '%s' 2>/dev/null; "
                 "/bin/busybox ip link set dev '%s' up 2>/dev/null; "
                 "/bin/busybox ip link show '%s' >/dev/null 2>&1",
                 name, name, name, name, name);
    }
    return fs_run_shell(cmd);
}


/* ===================== Wi-Fi helpers ===================== */

static int wifi_valid_iface(const char *iface)
{
    if (!iface || !*iface || strlen(iface) > 15) return 0;
    const char *allowed = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-";
    return strspn(iface, allowed) == strlen(iface);
}

int zvmm_wifi_scan(const char *iface, char *out, size_t cap)
{
    if (!out || cap < 2) return -1;
    out[0] = 0;
    if (!wifi_valid_iface(iface)) { snprintf(out, cap, "无效无线接口\n"); return -1; }
    char cmd[512];
    snprintf(cmd, sizeof(cmd),
             "/bin/busybox ip link set dev '%s' up 2>/dev/null; /usr/sbin/rfkill unblock wifi 2>/dev/null; /usr/sbin/iw dev '%s' scan 2>&1",
             iface, iface);
    char *raw = (char *)malloc(65536);
    if (!raw) return -1;
    int rc = zvmm_shell_exec(cmd, raw, 65536, 8000);
    if (rc != 0 && raw[0] == 0) {
        snprintf(out, cap, "扫描失败: iw scan 返回 %d\n", rc);
        free(raw);
        return -1;
    }
    struct { char ssid[128]; int sig; char sec[64]; } aps[48];
    int nap = 0;
    int cur = -1;
    int has_privacy = 0;
    char line[1024];
    char *p = raw;
    while (*p) {
        char *nl = strchr(p, '\n');
        size_t len = nl ? (size_t)(nl - p) : strlen(p);
        if (len >= sizeof(line)) len = sizeof(line) - 1;
        memcpy(line, p, len); line[len] = 0;
        if (strncmp(line, "BSS ", 4) == 0) {
            if (cur >= 0 && aps[cur].ssid[0] && nap < 48) {
                if (has_privacy && aps[cur].sec[0] == 0) snprintf(aps[cur].sec, sizeof(aps[cur].sec), "加密");
                if (aps[cur].sec[0] == 0) snprintf(aps[cur].sec, sizeof(aps[cur].sec), "开放");
            }
            cur = -1; has_privacy = 0;
            if (nap < 48) {
                cur = nap++;
                memset(&aps[cur], 0, sizeof(aps[cur]));
                aps[cur].sig = -999;
            }
        } else if (cur >= 0) {
            if (strstr(line, "signal:")) {
                char *q = strstr(line, "signal:");
                q += 7;
                while (*q == ' ' || *q == '\t') q++;
                if (*q == '-') aps[cur].sig = atoi(q);
            } else if (strstr(line, "SSID:")) {
                char *q = strstr(line, "SSID:");
                q += 5;
                while (*q == ' ' || *q == '\t') q++;
                char *e = q + strlen(q);
                while (e > q && (e[-1] == '\r' || e[-1] == '\n')) *--e = 0;
                if (aps[cur].ssid[0] == 0) {
                    size_t n = strlen(q);
                    if (n > 120) n = 120;
                    int bi = 0;
                    for (size_t i = 0; i < n && bi < 126; i++) {
                        unsigned char ch = (unsigned char)q[i];
                        if (ch == '\t' || ch < 32) ch = ' ';
                        aps[cur].ssid[bi++] = (char)ch;
                    }
                    aps[cur].ssid[bi] = 0;
                }
            } else if (strstr(line, "RSN:")) {
                snprintf(aps[cur].sec, sizeof(aps[cur].sec), "WPA2/3");
            } else if (strstr(line, "WPA:")) {
                if (aps[cur].sec[0] == 0) snprintf(aps[cur].sec, sizeof(aps[cur].sec), "WPA");
            } else if (strstr(line, "Privacy") || strstr(line, "WEP")) {
                has_privacy = 1;
                if (aps[cur].sec[0] == 0) snprintf(aps[cur].sec, sizeof(aps[cur].sec), "加密");
            }
        }
        if (!nl) break;
        p = nl + 1;
    }
    if (cur >= 0 && aps[cur].ssid[0] && aps[cur].sec[0] == 0) snprintf(aps[cur].sec, sizeof(aps[cur].sec), has_privacy ? "加密" : "开放");
    /* sort by signal descending */
    int cnt = 0;
    for (int i = 0; i < nap; i++) if (aps[i].ssid[0]) cnt++;
    if (cnt == 0) {
        /* surface first non-empty line of iw output for troubleshooting */
        const char *msg = "未发现无线网络";
        if (raw[0]) {
            char first[200] = "";
            size_t fl = 0;
            while (raw[fl] && raw[fl] != '\n' && raw[fl] != '\r' && fl < sizeof(first) - 1) { first[fl] = raw[fl]; fl++; }
            first[fl] = 0;
            if (first[0]) snprintf(out, cap, "未发现无线网络: %s\n", first);
            else snprintf(out, cap, "%s\n", msg);
        } else snprintf(out, cap, "%s\n", msg);
        free(raw);
        return 0;
    }
    for (int i = 0; i < nap; i++) {
        for (int j = i + 1; j < nap; j++) {
            if (aps[j].sig > aps[i].sig) { typeof(aps[0]) t = aps[i]; aps[i] = aps[j]; aps[j] = t; }
        }
    }
    size_t used = 0;
    for (int i = 0; i < nap; i++) {
        if (!aps[i].ssid[0]) continue;
        net_append(out, cap, &used, "%s\t%d dBm\t%s\n", aps[i].ssid, aps[i].sig, aps[i].sec[0] ? aps[i].sec : "开放");
    }
    free(raw);
    return (int)used;
}

int zvmm_wifi_connect(const char *iface, const char *ssid, const char *pass)
{
    if (!wifi_valid_iface(iface)) return -1;
    if (!ssid || !*ssid || strlen(ssid) > 32) return -2;
    size_t pl = pass ? strlen(pass) : 0;
    if (pl > 0 && (pl < 8 || pl > 63)) return -3;
    if (strpbrk(ssid, "\r\n") || (pass && strpbrk(pass, "\r\n"))) return -2;
    if (mkdir("/mnt/appdata/config", 0755) != 0 && errno != EEXIST) return -4;
    char cfgpath[256];
    snprintf(cfgpath, sizeof(cfgpath), "/mnt/appdata/config/wpa_supplicant-%s.conf", iface);
    FILE *f = fopen(cfgpath, "w");
    if (!f) return -4;
    fprintf(f, "ctrl_interface=/run/wpa_supplicant\nupdate_config=1\ncountry=CN\nnetwork={\n");
    fprintf(f, "    ssid=\"");
    for (const char *p = ssid; *p; p++) {
        if (*p == '"' || *p == '\\') fputc('\\', f);
        fputc(*p, f);
    }
    fprintf(f, "\"\n");
    if (pl > 0) {
        fprintf(f, "    psk=\"");
        for (const char *p = pass; *p; p++) {
            if (*p == '"' || *p == '\\') fputc('\\', f);
            fputc(*p, f);
        }
        fprintf(f, "\"\n");
    } else {
        fprintf(f, "    key_mgmt=NONE\n");
    }
    fprintf(f, "}\n");
    fclose(f);
    chmod(cfgpath, 0600);
    char cmd[2048];
    snprintf(cmd, sizeof(cmd),
             "P=/run/wpa_supplicant-%s.pid; "
             "[ -f \"$P\" ] && /bin/busybox kill $(/bin/busybox cat \"$P\") 2>/dev/null; "
             "/bin/busybox sleep 0.2; "
             "/bin/busybox rm -f \"$P\"; "
             "( /usr/sbin/wpa_supplicant -B -i '%s' -c '%s' -P \"$P\"; /bin/busybox sleep 1; "
             "/bin/busybox ip link set dev '%s' up; "
             "/bin/busybox udhcpc -i '%s' -n -q -t 8 -T 1 -s /etc/udhcpc/default.script ) > /run/zvmm-wifi-last.log 2>&1",
             iface, iface, cfgpath, iface, iface);
    return fs_run_shell(cmd);
}

int zvmm_wifi_disconnect(const char *iface)
{
    if (!wifi_valid_iface(iface)) return -1;
    char cmd[512];
    snprintf(cmd, sizeof(cmd),
             "P=/run/wpa_supplicant-%s.pid; [ -f \"$P\" ] && /bin/busybox kill $(/bin/busybox cat \"$P\") 2>/dev/null; "
             "/bin/busybox rm -f \"$P\"; /bin/busybox ip addr flush dev '%s' 2>/dev/null; true",
             iface, iface);
    return fs_run_shell(cmd);
}

int zvmm_wifi_status(const char *iface, char *out, size_t cap)
{
    if (!out || cap < 2) return -1;
    out[0] = 0;
    if (!wifi_valid_iface(iface)) { snprintf(out, cap, "无效无线接口\n"); return -1; }
    char cmd[512];
    snprintf(cmd, sizeof(cmd),
             "/usr/sbin/iw dev '%s' link 2>&1; echo '---'; /bin/busybox ip -4 addr show dev '%s' 2>&1; echo '---'; /bin/busybox cat /run/zvmm-wifi-last.log 2>/dev/null | /bin/busybox tail -3",
             iface, iface);
    return zvmm_shell_exec(cmd, out, cap, 3000);
}

/* ===================== PTY terminal helpers ===================== */

int zvmm_pty_open(int rows, int cols, int *pid_out)
{
    if (pid_out) *pid_out = 0;
    int master = posix_openpt(O_RDWR | O_NOCTTY);
    if (master < 0) return -1;
    if (grantpt(master) != 0 || unlockpt(master) != 0) { close(master); return -1; }
    char *sname = ptsname(master);
    if (!sname) { close(master); return -1; }
    struct winsize ws;
    memset(&ws, 0, sizeof(ws));
    ws.ws_row = (unsigned short)(rows > 0 ? rows : 24);
    ws.ws_col = (unsigned short)(cols > 0 ? cols : 80);
    ioctl(master, TIOCSWINSZ, &ws);
    pid_t pid = fork();
    if (pid < 0) { close(master); return -1; }
    if (pid == 0) {
        close(master);
        setsid();
        int slave = open(sname, O_RDWR);
        if (slave < 0) _exit(127);
        ioctl(slave, TIOCSCTTY, 0);
        ioctl(slave, TIOCSWINSZ, &ws);
        dup2(slave, 0);
        dup2(slave, 1);
        dup2(slave, 2);
        if (slave > 2) close(slave);
        setenv("TERM", "xterm-256color", 1);
        setenv("HOME", "/root", 1);
        setenv("PATH", "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin", 1);
        if (chdir("/") != 0) _exit(127);
        execl("/bin/busybox", "busybox", "sh", "-i", (char *)NULL);
        _exit(127);
    }
    int fl = fcntl(master, F_GETFL, 0);
    if (fl >= 0) fcntl(master, F_SETFL, fl | O_NONBLOCK);
    if (pid_out) *pid_out = (int)pid;
    return master;
}

int zvmm_pty_read(int fd, char *out, int cap)
{
    if (fd < 0 || !out || cap <= 0) return -1;
    ssize_t n = read(fd, out, (size_t)cap);
    if (n > 0) return (int)n;
    if (n == 0) return -1;
    if (errno == EAGAIN || errno == EWOULDBLOCK) return 0;
    return -1;
}

int zvmm_pty_write(int fd, const char *data, int len)
{
    if (fd < 0 || !data || len <= 0) return -1;
    ssize_t n = write(fd, data, (size_t)len);
    return n < 0 ? -1 : (int)n;
}

int zvmm_pty_close(int fd)
{
    if (fd >= 0) close(fd);
    return 0;
}
