#include "zvt_shim.h"
#include "vterm.h"
#include <stdlib.h>
#include <string.h>

struct ZVTerm {
    VTerm *vt;
    VTermScreen *screen;
    int rows, cols;
    int dirty;
    int cursor_visible;
};

static const uint32_t DEFAULT_FG = 0xD1D5DB;

static int cb_damage(VTermRect rect, void *user) {
    (void)rect;
    ZVTerm *z = user;
    z->dirty = 1;
    return 0;
}
static int cb_moverect(VTermRect dest, VTermRect src, void *user) {
    (void)dest; (void)src;
    ZVTerm *z = user;
    z->dirty = 1;
    return 0;
}
static int cb_movecursor(VTermPos pos, VTermPos oldpos, int visible, void *user) {
    (void)pos; (void)oldpos;
    ZVTerm *z = user;
    z->cursor_visible = visible != 0;
    z->dirty = 1;
    return 0;
}
static int cb_settermprop(VTermProp prop, VTermValue *val, void *user) {
    ZVTerm *z = user;
    if (prop == VTERM_PROP_CURSORVISIBLE && val) z->cursor_visible = val->boolean != 0;
    return 0;
}
static int cb_bell(void *user) {
    (void)user;
    return 0;
}

ZVTerm *zvt_new(int rows, int cols) {
    ZVTerm *z = calloc(1, sizeof(*z));
    if (!z) return NULL;
    z->rows = rows;
    z->cols = cols;
    z->cursor_visible = 1;
    z->vt = vterm_new(rows, cols);
    if (!z->vt) { free(z); return NULL; }
    vterm_set_utf8(z->vt, 1);
    z->screen = vterm_obtain_screen(z->vt);
    if (!z->screen) { vterm_free(z->vt); free(z); return NULL; }
    static VTermScreenCallbacks cbs;
    memset(&cbs, 0, sizeof(cbs));
    cbs.damage = cb_damage;
    cbs.moverect = cb_moverect;
    cbs.movecursor = cb_movecursor;
    cbs.settermprop = cb_settermprop;
    cbs.bell = cb_bell;
    vterm_screen_set_callbacks(z->screen, &cbs, z);
    vterm_screen_reset(z->screen, 1);
    return z;
}

void zvt_free(ZVTerm *z) {
    if (!z) return;
    if (z->vt) vterm_free(z->vt);
    free(z);
}

void zvt_write(ZVTerm *z, const char *data, size_t len) {
    if (!z || !data || len == 0) return;
    vterm_input_write(z->vt, data, len);
    vterm_screen_flush_damage(z->screen);
}

int zvt_consume_dirty(ZVTerm *z) {
    if (!z) return 0;
    int d = z->dirty;
    z->dirty = 0;
    return d;
}

void zvt_get_cursor(ZVTerm *z, int *row, int *col, int *visible) {
    VTermPos pos = {0, 0};
    if (z) vterm_state_get_cursorpos(vterm_obtain_state(z->vt), &pos);
    if (row) *row = pos.row;
    if (col) *col = pos.col;
    if (visible) *visible = z ? z->cursor_visible : 1;
}

static uint32_t color_rgb(VTermScreen *screen, VTermColor col, uint32_t def) {
    if (col.type & VTERM_COLOR_DEFAULT_MASK) return def;
    vterm_screen_convert_color_to_rgb(screen, &col);
    if (VTERM_COLOR_IS_RGB(&col)) {
        return ((uint32_t)col.rgb.red << 16) | ((uint32_t)col.rgb.green << 8) | (uint32_t)col.rgb.blue;
    }
    return def;
}

int zvt_get_cell(ZVTerm *z, int row, int col, uint32_t *cp, int *width,
                 int *flags, uint32_t *fg, uint32_t *bg) {
    if (!z || row < 0 || col < 0 || row >= z->rows || col >= z->cols) return 0;
    VTermScreenCell cell;
    memset(&cell, 0, sizeof(cell));
    if (!vterm_screen_get_cell(z->screen, (VTermPos){.row = row, .col = col}, &cell)) return 0;
    if (cp) *cp = cell.chars[0] ? cell.chars[0] : ' ';
    if (width) *width = cell.width;
    int fl = 0;
    if (cell.attrs.bold) fl |= 1;
    if (cell.attrs.underline) fl |= 2;
    if (cell.attrs.reverse) fl |= 4;
    if (flags) *flags = fl;
    if (fg) *fg = color_rgb(z->screen, cell.fg, DEFAULT_FG);
    if (bg) *bg = color_rgb(z->screen, cell.bg, 0);
    return 1;
}
