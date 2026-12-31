#ifndef ZVT_SHIM_H
#define ZVT_SHIM_H
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
typedef struct ZVTerm ZVTerm;
ZVTerm *zvt_new(int rows, int cols);
void zvt_free(ZVTerm *z);
void zvt_write(ZVTerm *z, const char *data, size_t len);
int zvt_consume_dirty(ZVTerm *z);
void zvt_get_cursor(ZVTerm *z, int *row, int *col, int *visible);
int zvt_get_cell(ZVTerm *z, int row, int col, uint32_t *cp, int *width,
                 int *flags, uint32_t *fg, uint32_t *bg);
#ifdef __cplusplus
}
#endif
#endif
