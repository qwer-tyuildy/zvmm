/* zvmm_ui.h - tiny declarative UI SDK for zvmm plugins (NDJSON over stdio).
 *
 * A plugin builds a widget tree, calls zui_render(), then loops on
 * zui_wait_event().  Every host event carries target/event/value; the plugin
 * updates its own state and renders again.  No drawing primitives or host
 * pointers are exposed.
 */
#ifndef ZVMM_UI_H
#define ZVMM_UI_H

#ifdef __cplusplus
extern "C" {
#endif

typedef struct zui zui_t;

typedef struct {
    char target[64];
    char event[32];
    char value[256];
    int is_bool;
    int bool_value;
    int is_null;
} zui_event_t;

zui_t *zui_new(const char *title);

/* containers */
void zui_begin_column(zui_t *ui, int gap, int padding);
void zui_begin_column_w(zui_t *ui, int gap, int padding, int w);
void zui_begin_row(zui_t *ui, int gap);
void zui_begin_row_w(zui_t *ui, int gap, int w);
void zui_begin_card(zui_t *ui, int gap, int padding);
void zui_begin_scroll(zui_t *ui, int h, int gap);
void zui_end(zui_t *ui);

/* leaves */
void zui_text(zui_t *ui, const char *text, const char *style);
void zui_button(zui_t *ui, const char *id, const char *label, const char *style);
void zui_button_w(zui_t *ui, const char *id, const char *label, const char *style, int w);
void zui_input(zui_t *ui, const char *id, const char *label, const char *value, const char *placeholder);
void zui_checkbox(zui_t *ui, const char *id, const char *label, int checked);
void zui_progress(zui_t *ui, const char *label, double value);
void zui_kv(zui_t *ui, const char *key, const char *value);
void zui_kv_begin(zui_t *ui);
void zui_kv_item(zui_t *ui, const char *key, const char *value);
void zui_kv_end(zui_t *ui);
void zui_badge(zui_t *ui, const char *label, const char *style);
void zui_separator(zui_t *ui);
void zui_spacer(zui_t *ui, int h);
void zui_alert(zui_t *ui, const char *text, const char *level);
void zui_textarea(zui_t *ui, const char *value, int h);
void zui_list_begin(zui_t *ui, const char *id);
void zui_list_begin_sel(zui_t *ui, const char *id, const char *selected);
void zui_list_item(zui_t *ui, const char *id, const char *title, const char *subtitle);
void zui_list_end(zui_t *ui);

/* output / input */
void zui_render(zui_t *ui);
void zui_close(zui_t *ui);
void zui_toast(zui_t *ui, const char *text, int is_error);
int zui_wait_event(zui_t *ui, zui_event_t *ev, int timeout_ms);
int zui_is_event(const zui_event_t *ev, const char *target, const char *event);
void zui_free(zui_t *ui);

#ifdef __cplusplus
}
#endif
#endif
