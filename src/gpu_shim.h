#ifndef ZVMM_GPU_SHIM_H
#define ZVMM_GPU_SHIM_H
#include <stdint.h>
#include <stddef.h>

/* EGL/GBM/GLES2 renderer for zvmm. All coordinates are top-left pixels. */
int zgpu_init(int drm_fd, uint32_t crtc_id, uint32_t conn_id, const void *mode_ptr,
              int width, int height, char *err, size_t errlen);
void zgpu_shutdown(void);
const char *zgpu_renderer_string(void);
int zgpu_width(void);
int zgpu_height(void);
int zgpu_begin_frame(uint32_t clear_color);
void zgpu_draw_rect(float x, float y, float w, float h, uint32_t color);
int zgpu_texture_create(int width, int height);
void zgpu_texture_destroy(int tex);
void zgpu_texture_upload_bgra(int tex, const void *data, int stride, int width, int height);
/* Upload only the sub-rectangle (x,y,width,height) of a BGRA texture; `data`
 * points at the first pixel of that rectangle, `stride` is the full row pitch. */
void zgpu_texture_upload_rect_bgra(int tex, const void *data, int stride, int x, int y, int width, int height);
/* Zero-copy scanout: import a DRM PRIME/dma-buf as a GL texture. Takes
 * ownership of fd (closed when the texture is destroyed). Returns 0 on failure. */
int zgpu_can_import_dmabuf(void);
int zgpu_import_dmabuf(int fd, int width, int height, int stride, uint32_t fourcc, uint64_t modifier, int linear);
/* Textured quad with independent horizontal / vertical flip. */
void zgpu_draw_texture_transform(int tex, float x, float y, float w, float h, int flip_x, int flip_y);
/* Textured quad with vertical flip (bottom-first buffers). */
void zgpu_draw_texture_flip(int tex, float x, float y, float w, float h, int flip_y);
/* Diagnostics for the last presented frame. */
int zgpu_last_draw_calls(void);
int zgpu_last_frame_quads(void);
void zgpu_draw_texture_bgra(int tex, float x, float y, float w, float h);
/* Same, but keeps the texture's alpha channel (guest cursor bitmaps). */
void zgpu_draw_texture_bgra_alpha(int tex, float x, float y, float w, float h);
void zgpu_draw_texture_bgra_alpha_transform(int tex, float x, float y, float w, float h, int flip_x, int flip_y);
int zgpu_font_texture_create(const uint8_t *glyphs, int glyph_count);
void zgpu_draw_glyph(int font_tex, int glyph_index, float x, float y, float w, float h, uint32_t color);
int zgpu_present(void);
void zgpu_poll(void);
void zgpu_readback_bgra(uint8_t *dst);
/* FreeType text rendering (UTF-8, OTF/TTF/TTC) */
int ztext_init(const char *font_path, char *err, size_t errlen);
int ztext_loaded(void);
int ztext_measure(const char *text, int len, int px);
void ztext_draw_cpu(uint8_t *canvas, int cw, int ch, int x, int y, const char *text, int len, uint32_t color, int px);
void ztext_draw_gpu(int x, int y, const char *text, int len, uint32_t color, int px);
#endif
