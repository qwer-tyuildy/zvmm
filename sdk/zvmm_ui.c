#define _GNU_SOURCE
#include "zvmm_ui.h"

#include <errno.h>
#include <poll.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define ZUI_MAX_DEPTH 32
#define ZUI_BUF_CAP (128 * 1024)

struct zui {
    char title[96];
    char *buf;
    size_t len;
    size_t cap;
    int revision;
    int depth;
    int first[ZUI_MAX_DEPTH];
    int is_list[ZUI_MAX_DEPTH];
};

static void zui_reserve(zui_t *ui, size_t extra)
{
    if (ui->len + extra + 1 <= ui->cap) return;
    size_t nc = ui->cap ? ui->cap : 8192;
    while (nc < ui->len + extra + 1) nc *= 2;
    if (nc > ZUI_BUF_CAP) nc = ZUI_BUF_CAP;
    char *nb = (char *)realloc(ui->buf, nc);
    if (!nb) return;
    ui->buf = nb;
    ui->cap = nc;
}

static void zui_puts(zui_t *ui, const char *s)
{
    if (!s) return;
    size_t n = strlen(s);
    zui_reserve(ui, n);
    if (ui->len + n + 1 > ui->cap) return;
    memcpy(ui->buf + ui->len, s, n);
    ui->len += n;
    ui->buf[ui->len] = 0;
}

static void zui_putc(zui_t *ui, char c)
{
    zui_reserve(ui, 1);
    if (ui->len + 2 > ui->cap) return;
    ui->buf[ui->len++] = c;
    ui->buf[ui->len] = 0;
}

static void zui_json_esc(zui_t *ui, const char *s)
{
    if (!s) return;
    for (const unsigned char *p = (const unsigned char *)s; *p; p++) {
        char tmp[8];
        switch (*p) {
        case '"': zui_puts(ui, "\\\""); break;
        case '\\': zui_puts(ui, "\\\\"); break;
        case '\n': zui_puts(ui, "\\n"); break;
        case '\r': zui_puts(ui, "\\r"); break;
        case '\t': zui_puts(ui, "\\t"); break;
        default:
            if (*p < 0x20) {
                snprintf(tmp, sizeof(tmp), "\\u%04x", *p);
                zui_puts(ui, tmp);
            } else {
                zui_putc(ui, (char)*p);
            }
        }
    }
}

static void zui_key(zui_t *ui, const char *key, const char *val)
{
    zui_putc(ui, '"');
    zui_puts(ui, key);
    zui_puts(ui, "\":\"");
    zui_json_esc(ui, val ? val : "");
    zui_putc(ui, '"');
}

static void zui_key_int(zui_t *ui, const char *key, long v)
{
    char tmp[64];
    snprintf(tmp, sizeof(tmp), ",\"%s\":%ld", key, v);
    zui_puts(ui, tmp);
}

static void zui_begin_obj(zui_t *ui, const char *type)
{
    if (ui->depth > 0 && !ui->is_list[ui->depth - 1]) {
        if (!ui->first[ui->depth - 1]) zui_putc(ui, ',');
        ui->first[ui->depth - 1] = 0;
    } else if (ui->depth > 0 && ui->is_list[ui->depth - 1]) {
        if (!ui->first[ui->depth - 1]) zui_putc(ui, ',');
        ui->first[ui->depth - 1] = 0;
    }
    zui_puts(ui, "{\"type\":\"");
    zui_puts(ui, type);
    zui_putc(ui, '"');
}

static void zui_push_arr(zui_t *ui)
{
    zui_puts(ui, ",\"children\":[");
    if (ui->depth < ZUI_MAX_DEPTH) {
        ui->first[ui->depth] = 1;
        ui->is_list[ui->depth] = 0;
        ui->depth++;
    }
}

static void zui_pop_container(zui_t *ui)
{
    if (ui->depth <= 0) return;
    ui->depth--;
    zui_puts(ui, "]}");
}

zui_t *zui_new(const char *title)
{
    zui_t *ui = (zui_t *)calloc(1, sizeof(*ui));
    if (!ui) return NULL;
    ui->revision = 0;
    ui->is_list[0] = 0;
    snprintf(ui->title, sizeof(ui->title), "%s", title ? title : "插件");
    zui_puts(ui, "{\"type\":\"render\",\"revision\":0,\"title\":\"");
    zui_json_esc(ui, ui->title);
    zui_puts(ui, "\",\"root\":");
    ui->depth = 0;
    ui->first[0] = 1;
    return ui;
}

void zui_begin_column_w(zui_t *ui, int gap, int padding, int w)
{
    zui_begin_obj(ui, "column");
    zui_key_int(ui, "gap", gap);
    zui_key_int(ui, "padding", padding);
    if (w > 0) zui_key_int(ui, "w", w);
    zui_push_arr(ui);
}

void zui_begin_column(zui_t *ui, int gap, int padding)
{
    zui_begin_column_w(ui, gap, padding, 0);
}

void zui_begin_row(zui_t *ui, int gap)
{
    zui_begin_obj(ui, "row");
    zui_key_int(ui, "gap", gap);
    zui_push_arr(ui);
}

void zui_begin_row_w(zui_t *ui, int gap, int w)
{
    zui_begin_obj(ui, "row");
    zui_key_int(ui, "gap", gap);
    zui_key_int(ui, "w", w);
    zui_push_arr(ui);
}

void zui_begin_card(zui_t *ui, int gap, int padding)
{
    zui_begin_obj(ui, "card");
    zui_key_int(ui, "gap", gap);
    zui_key_int(ui, "padding", padding);
    zui_push_arr(ui);
}

void zui_begin_scroll(zui_t *ui, int h, int gap)
{
    zui_begin_obj(ui, "scroll");
    zui_key_int(ui, "h", h);
    zui_key_int(ui, "gap", gap);
    zui_push_arr(ui);
}

void zui_end(zui_t *ui)
{
    zui_pop_container(ui);
}

void zui_text(zui_t *ui, const char *text, const char *style)
{
    zui_begin_obj(ui, "text");
    zui_puts(ui, ",");
    zui_key(ui, "text", text);
    zui_puts(ui, ",");
    zui_key(ui, "style", style ? style : "body");
    zui_putc(ui, '}');
}

void zui_button(zui_t *ui, const char *id, const char *label, const char *style)
{
    zui_button_w(ui, id, label, style, 0);
}

void zui_button_w(zui_t *ui, const char *id, const char *label, const char *style, int w)
{
    zui_begin_obj(ui, "button");
    zui_puts(ui, ",");
    zui_key(ui, "id", id);
    zui_puts(ui, ",");
    zui_key(ui, "label", label);
    zui_puts(ui, ",");
    zui_key(ui, "style", style ? style : "normal");
    if (w > 0) zui_key_int(ui, "w", w);
    zui_putc(ui, '}');
}

void zui_input(zui_t *ui, const char *id, const char *label, const char *value, const char *placeholder)
{
    zui_begin_obj(ui, "input");
    zui_puts(ui, ",");
    zui_key(ui, "id", id);
    zui_puts(ui, ",");
    zui_key(ui, "label", label ? label : "");
    zui_puts(ui, ",");
    zui_key(ui, "value", value ? value : "");
    zui_puts(ui, ",");
    zui_key(ui, "placeholder", placeholder ? placeholder : "");
    zui_putc(ui, '}');
}

void zui_checkbox(zui_t *ui, const char *id, const char *label, int checked)
{
    zui_begin_obj(ui, "checkbox");
    zui_puts(ui, ",");
    zui_key(ui, "id", id);
    zui_puts(ui, ",");
    zui_key(ui, "label", label ? label : "");
    zui_puts(ui, ",");
    zui_puts(ui, checked ? "\"checked\":true" : "\"checked\":false");
    zui_putc(ui, '}');
}

void zui_progress(zui_t *ui, const char *label, double value)
{
    char tmp[64];
    if (value < 0) value = 0;
    if (value > 1) value = 1;
    zui_begin_obj(ui, "progress");
    zui_puts(ui, ",");
    zui_key(ui, "label", label ? label : "");
    snprintf(tmp, sizeof(tmp), ",\"value\":%.4f", value);
    zui_puts(ui, tmp);
    zui_putc(ui, '}');
}

void zui_kv(zui_t *ui, const char *key, const char *value)
{
    zui_begin_obj(ui, "kv");
    zui_puts(ui, ",\"items\":[{\"key\":\"");
    zui_json_esc(ui, key ? key : "");
    zui_puts(ui, "\",\"value\":\"");
    zui_json_esc(ui, value ? value : "");
    zui_puts(ui, "\"}]}");
}

void zui_kv_begin(zui_t *ui)
{
    zui_begin_obj(ui, "kv");
    zui_puts(ui, ",\"items\":[");
    if (ui->depth < ZUI_MAX_DEPTH) {
        ui->first[ui->depth] = 1;
        ui->is_list[ui->depth] = 1;
        ui->depth++;
    }
}

void zui_kv_item(zui_t *ui, const char *key, const char *value)
{
    if (ui->depth > 0) {
        if (!ui->first[ui->depth - 1]) zui_putc(ui, ',');
        ui->first[ui->depth - 1] = 0;
    }
    zui_puts(ui, "{\"key\":\"");
    zui_json_esc(ui, key ? key : "");
    zui_puts(ui, "\",\"value\":\"");
    zui_json_esc(ui, value ? value : "");
    zui_puts(ui, "\"}");
}

void zui_kv_end(zui_t *ui)
{
    if (ui->depth <= 0) return;
    ui->depth--;
    zui_puts(ui, "]}");
}

void zui_badge(zui_t *ui, const char *label, const char *style)
{
    zui_begin_obj(ui, "badge");
    zui_puts(ui, ",");
    zui_key(ui, "label", label ? label : "");
    zui_puts(ui, ",");
    zui_key(ui, "style", style ? style : "info");
    zui_putc(ui, '}');
}

void zui_separator(zui_t *ui)
{
    zui_begin_obj(ui, "separator");
    zui_putc(ui, '}');
}

void zui_spacer(zui_t *ui, int h)
{
    zui_begin_obj(ui, "spacer");
    zui_key_int(ui, "h", h);
    zui_putc(ui, '}');
}

void zui_alert(zui_t *ui, const char *text, const char *level)
{
    zui_begin_obj(ui, "alert");
    zui_puts(ui, ",");
    zui_key(ui, "text", text);
    zui_puts(ui, ",");
    zui_key(ui, "level", level ? level : "info");
    zui_putc(ui, '}');
}

void zui_textarea(zui_t *ui, const char *value, int h)
{
    zui_begin_obj(ui, "textarea");
    zui_puts(ui, ",");
    zui_key(ui, "value", value ? value : "");
    zui_key_int(ui, "h", h);
    zui_putc(ui, '}');
}

void zui_list_begin_sel(zui_t *ui, const char *id, const char *selected)
{
    zui_begin_obj(ui, "list");
    zui_puts(ui, ",");
    zui_key(ui, "id", id);
    if (selected && selected[0]) {
        zui_puts(ui, ",");
        zui_key(ui, "selected", selected);
    }
    zui_puts(ui, ",\"items\":[");
    if (ui->depth < ZUI_MAX_DEPTH) {
        ui->first[ui->depth] = 1;
        ui->is_list[ui->depth] = 1;
        ui->depth++;
    }
}

void zui_list_begin(zui_t *ui, const char *id)
{
    zui_list_begin_sel(ui, id, NULL);
}

void zui_list_item(zui_t *ui, const char *id, const char *title, const char *subtitle)
{
    if (ui->depth > 0) {
        if (!ui->first[ui->depth - 1]) zui_putc(ui, ',');
        ui->first[ui->depth - 1] = 0;
    }
    zui_puts(ui, "{\"id\":\"");
    zui_json_esc(ui, id ? id : "");
    zui_puts(ui, "\",\"title\":\"");
    zui_json_esc(ui, title ? title : "");
    zui_puts(ui, "\",\"subtitle\":\"");
    zui_json_esc(ui, subtitle ? subtitle : "");
    zui_puts(ui, "\"}");
}

void zui_list_end(zui_t *ui)
{
    if (ui->depth <= 0) return;
    ui->depth--;
    zui_puts(ui, "]}");
}

void zui_render(zui_t *ui)
{
    zui_puts(ui, "}\n");
    if (ui->buf && ui->len > 0) {
        (void)fwrite(ui->buf, 1, ui->len, stdout);
        fflush(stdout);
    }
    /* reset for next render */
    ui->len = 0;
    ui->depth = 0;
    ui->is_list[0] = 0;
    ui->first[0] = 1;
    ui->revision++;
    zui_puts(ui, "{\"type\":\"render\",\"revision\":");
    char rb[32];
    snprintf(rb, sizeof(rb), "%d", ui->revision);
    zui_puts(ui, rb);
    zui_puts(ui, ",\"title\":\"");
    zui_json_esc(ui, ui->title);
    zui_puts(ui, "\",\"root\":");
}

void zui_close(zui_t *ui)
{
    (void)ui;
    fputs("{\"type\":\"close\"}\n", stdout);
    fflush(stdout);
}

void zui_toast(zui_t *ui, const char *text, int is_error)
{
    (void)ui;
    printf("{\"type\":\"%s\",\"text\":\"", is_error ? "error" : "toast");
    /* escape */
    for (const unsigned char *p = (const unsigned char *)(text ? text : ""); *p; p++) {
        switch (*p) {
        case '"': fputs("\\\"", stdout); break;
        case '\\': fputs("\\\\", stdout); break;
        case '\n': fputs("\\n", stdout); break;
        case '\r': fputs("\\r", stdout); break;
        default: fputc(*p, stdout);
        }
    }
    fputs("\"}\n", stdout);
    fflush(stdout);
}

static void extract_json_string(const char *line, const char *key, char *out, size_t cap)
{
    out[0] = 0;
    char pat[64];
    snprintf(pat, sizeof(pat), "\"%s\":\"", key);
    const char *p = strstr(line, pat);
    if (!p) return;
    p += strlen(pat);
    size_t n = 0;
    while (*p && *p != '"' && n + 1 < cap) {
        if (*p == '\\' && p[1]) {
            p++;
            switch (*p) {
            case 'n': out[n++] = '\n'; break;
            case 'r': out[n++] = '\r'; break;
            case 't': out[n++] = '\t'; break;
            default: out[n++] = *p; break;
            }
        } else {
            out[n++] = *p;
        }
        p++;
    }
    out[n] = 0;
}

int zui_wait_event(zui_t *ui, zui_event_t *ev, int timeout_ms)
{
    (void)ui;
    if (!ev) return 0;
    memset(ev, 0, sizeof(*ev));
    struct pollfd pfd = { .fd = STDIN_FILENO, .events = POLLIN };
    int pr = poll(&pfd, 1, timeout_ms);
    if (pr <= 0) return 0;
    char line[8192];
    if (!fgets(line, sizeof(line), stdin)) return -1;
    if (!strstr(line, "\"event\"")) return 0; /* init/ignore */
    extract_json_string(line, "target", ev->target, sizeof(ev->target));
    extract_json_string(line, "event", ev->event, sizeof(ev->event));
    if (strstr(line, "\"value\":true")) {
        ev->is_bool = 1; ev->bool_value = 1;
    } else if (strstr(line, "\"value\":false")) {
        ev->is_bool = 1; ev->bool_value = 0;
    } else if (strstr(line, "\"value\":null")) {
        ev->is_null = 1;
    } else {
        extract_json_string(line, "value", ev->value, sizeof(ev->value));
    }
    return 1;
}

int zui_is_event(const zui_event_t *ev, const char *target, const char *event)
{
    if (!ev || !target) return 0;
    if (strcmp(ev->target, target) != 0) return 0;
    if (event && strcmp(ev->event, event) != 0) return 0;
    return 1;
}

void zui_free(zui_t *ui)
{
    if (!ui) return;
    free(ui->buf);
    free(ui);
}
