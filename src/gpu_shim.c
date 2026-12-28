#define _GNU_SOURCE
#include "gpu_shim.h"

#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES2/gl2.h>
#include <GLES2/gl2ext.h>
#include <gbm.h>
#include <xf86drm.h>
#include <xf86drmMode.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <stddef.h>
#include <unistd.h>
#include <poll.h>
#include <errno.h>

#ifndef EGL_PLATFORM_GBM_KHR
#define EGL_PLATFORM_GBM_KHR 0x31DD
#endif
#ifndef GL_UNPACK_ROW_LENGTH
#define GL_UNPACK_ROW_LENGTH 0x0CF2
#endif

static int g_inited = 0;
static int g_drm_fd = -1;
static int g_w = 0, g_h = 0;
static uint32_t g_crtc = 0, g_conn = 0;
static drmModeModeInfo g_mode;
static struct gbm_device *g_gbm = NULL;
static struct gbm_surface *g_gbm_surf = NULL;
static EGLDisplay g_egl_disp = EGL_NO_DISPLAY;
static EGLContext g_egl_ctx = EGL_NO_CONTEXT;
static EGLSurface g_egl_surf = EGL_NO_SURFACE;
static EGLConfig g_egl_cfg = NULL;
static GLuint g_prog = 0;
static GLuint g_vbo = 0;
static GLint g_u_res = -1, g_u_mode = -1, g_u_tex = -1;
static int g_present_started = 0;
static struct gbm_bo *g_active_bo = NULL;   /* currently scanned out */
static struct gbm_bo *g_inflight_bo = NULL; /* page flip in flight */
static struct gbm_bo *g_pending_bo = NULL;  /* newest frame waiting for flip slot */
static int g_flip_done = 0;
static int g_flip_pending = 0;
static char g_renderer[256] = "unknown";
static int g_font_count = 0;
static int g_has_row_length = 0;
/* ---------- dma-buf -> EGLImage import (zero-copy GL scanout) ---------- */
static PFNEGLCREATEIMAGEKHRPROC g_egl_create_image = NULL;
static PFNEGLDESTROYIMAGEKHRPROC g_egl_destroy_image = NULL;
static PFNGLEGLIMAGETARGETTEXTURE2DOESPROC g_gl_image_target = NULL;
static int g_dmabuf_ok = 0;
static int g_dmabuf_modifiers = 0;

#define DMABUF_TEX_MAX 64
typedef struct { GLuint tex; EGLImageKHR img; int fd; } DmabufTex;
static DmabufTex g_dmabuf_tex[DMABUF_TEX_MAX];
static void dmabuf_init(void);

/* ---------- batched quad renderer ----------
 *
 * Every zgpu_draw_* / ztext_draw_gpu call only appends vertices to a CPU-side
 * batch.  A single glDrawArrays is issued whenever the texture/mode changes or
 * the batch fills up, so a whole UI frame costs a handful of draw calls instead
 * of hundreds. */
typedef struct {
    float x, y; /* top-left pixel space */
    float u, v; /* texture coordinates */
    float r, g, b, a;
} BatchVertex;

#define BATCH_MAX_QUADS 6144
static BatchVertex g_batch[BATCH_MAX_QUADS * 6];
static int g_batch_quads = 0;
static int g_batch_mode = -1;
static GLuint g_batch_tex = 0;
static int g_batch_linear = 0;

/* texture bookkeeping: size + currently installed filter, so draws can pick
 * bilinear when a frame is upscaled (fullscreen) and nearest when it is
 * downscaled into a grid tile (keeps console text bright and crisp). */
#define TEX_REGISTRY 4096
typedef struct { int w, h, linear; } TexInfo;
static TexInfo g_texinfo[TEX_REGISTRY];
static int g_draw_calls = 0;
static int g_last_draw_calls = 0;
static int g_frame_quads = 0;
static int g_last_frame_quads = 0;

static void batch_flush(void)
{
    if (g_batch_quads == 0) return;
    const GLsizei nverts = (GLsizei)g_batch_quads * 6;
    glBindBuffer(GL_ARRAY_BUFFER, g_vbo);
    /* orphan + upload: avoids syncing with the previous frame's draw */
    glBufferData(GL_ARRAY_BUFFER, (GLsizeiptr)(nverts * (GLsizei)sizeof(BatchVertex)), NULL, GL_STREAM_DRAW);
    glBufferSubData(GL_ARRAY_BUFFER, 0, (GLsizeiptr)(nverts * (GLsizei)sizeof(BatchVertex)), g_batch);
    if (g_batch_mode == 0) {
        glUniform1i(g_u_mode, 0);
    } else {
        glActiveTexture(GL_TEXTURE0);
        glBindTexture(GL_TEXTURE_2D, g_batch_tex);
        if (g_batch_tex < TEX_REGISTRY && g_texinfo[g_batch_tex].linear != g_batch_linear) {
            const GLint filt = g_batch_linear ? GL_LINEAR : GL_NEAREST;
            glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, filt);
            glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, filt);
            g_texinfo[g_batch_tex].linear = g_batch_linear;
        }
        glUniform1i(g_u_mode, g_batch_mode);
    }
    glDrawArrays(GL_TRIANGLES, 0, nverts);
    g_draw_calls++;
    g_batch_quads = 0;
}

static inline void batch_quad_f(int mode, GLuint tex, int linear, float x, float y, float w, float h,
                                float u0, float v0, float uw, float vh, uint32_t color)
{
    if (mode != g_batch_mode || tex != g_batch_tex || linear != g_batch_linear || g_batch_quads >= BATCH_MAX_QUADS) {
        batch_flush();
        g_batch_mode = mode;
        g_batch_tex = tex;
        g_batch_linear = linear;
    }
    const float r = (float)((color >> 16) & 0xFF) / 255.0f;
    const float g = (float)((color >> 8) & 0xFF) / 255.0f;
    const float b = (float)(color & 0xFF) / 255.0f;
    const float a = (float)((color >> 24) & 0xFF) / 255.0f;
    const float u1 = u0 + uw;
    const float v1 = v0 + vh;
    BatchVertex *v = &g_batch[(size_t)g_batch_quads * 6];
    /* two triangles: (x,y) (x+w,y) (x,y+h)  /  (x+w,y) (x+w,y+h) (x,y+h) */
    *v++ = (BatchVertex){ x, y, u0, v0, r, g, b, a };
    *v++ = (BatchVertex){ x + w, y, u1, v0, r, g, b, a };
    *v++ = (BatchVertex){ x, y + h, u0, v1, r, g, b, a };
    *v++ = (BatchVertex){ x + w, y, u1, v0, r, g, b, a };
    *v++ = (BatchVertex){ x + w, y + h, u1, v1, r, g, b, a };
    *v++ = (BatchVertex){ x, y + h, u0, v1, r, g, b, a };
    g_batch_quads++;
    g_frame_quads++;
}

static inline void batch_quad(int mode, GLuint tex, float x, float y, float w, float h,
                              float u0, float v0, float uw, float vh, uint32_t color)
{
    batch_quad_f(mode, tex, 0, x, y, w, h, u0, v0, uw, vh, color);
}


static void set_err(char *err, size_t len, const char *msg)
{
    if (err && len) snprintf(err, len, "%s", msg);
}

static GLuint compile_shader(GLenum type, const char *src, char *err, size_t errlen)
{
    GLuint sh = glCreateShader(type);
    glShaderSource(sh, 1, &src, NULL);
    glCompileShader(sh);
    GLint ok = 0;
    glGetShaderiv(sh, GL_COMPILE_STATUS, &ok);
    if (!ok) {
        char log[512];
        glGetShaderInfoLog(sh, sizeof(log), NULL, log);
        if (err && errlen) snprintf(err, errlen, "shader compile: %s", log);
        glDeleteShader(sh);
        return 0;
    }
    return sh;
}

static const char *vs_src =
    "attribute vec2 a_pos;\n"
    "attribute vec2 a_uv;\n"
    "attribute vec4 a_col;\n"
    "uniform vec2 u_res;\n"
    "varying vec2 v_uv;\n"
    "varying vec4 v_col;\n"
    "void main() {\n"
    "  vec2 ndc = vec2(a_pos.x / u_res.x * 2.0 - 1.0, 1.0 - a_pos.y / u_res.y * 2.0);\n"
    "  gl_Position = vec4(ndc, 0.0, 1.0);\n"
    "  v_uv = a_uv;\n"
    "  v_col = a_col;\n"
    "}\n";

static const char *fs_src =
    "precision mediump float;\n"
    "varying vec2 v_uv;\n"
    "varying vec4 v_col;\n"
    "uniform sampler2D u_tex;\n"
    "uniform int u_mode;\n"
    "void main() {\n"
    "  if (u_mode == 1) {\n"
    "    vec4 t = texture2D(u_tex, v_uv);\n"
    "    gl_FragColor = vec4(t.b, t.g, t.r, 1.0) * v_col;\n"
    "  } else if (u_mode == 2) {\n"
    "    float a = texture2D(u_tex, v_uv).a;\n"
    "    gl_FragColor = vec4(v_col.rgb, v_col.a * a);\n"
    "  } else if (u_mode == 3) {\n"
    "    vec4 t = texture2D(u_tex, v_uv);\n"
    "    gl_FragColor = vec4(t.b, t.g, t.r, t.a) * v_col;\n"
    "  } else {\n"
    "    gl_FragColor = v_col;\n"
    "  }\n"
    "}\n";

#define MAX_FBS 16
struct FbEntry { uint32_t handle; uint32_t fb_id; };
static struct FbEntry g_fbs[MAX_FBS];
static int g_fb_count = 0;

static uint32_t fb_for_bo(struct gbm_bo *bo)
{
    uint32_t handle = gbm_bo_get_handle(bo).u32;
    for (int i = 0; i < g_fb_count; i++) {
        if (g_fbs[i].handle == handle) return g_fbs[i].fb_id;
    }
    uint32_t w = gbm_bo_get_width(bo);
    uint32_t h = gbm_bo_get_height(bo);
    uint32_t stride = gbm_bo_get_stride(bo);
    uint32_t fb_id = 0;
    int rc = drmModeAddFB(g_drm_fd, w, h, 24, 32, stride, handle, &fb_id);
    if (rc != 0) {
        fprintf(stderr, "gpu: drmModeAddFB failed rc=%d w=%u h=%u stride=%u handle=%u\n", rc, w, h, stride, handle);
        return 0;
    }
    if (g_fb_count < MAX_FBS) {
        g_fbs[g_fb_count].handle = handle;
        g_fbs[g_fb_count].fb_id = fb_id;
        g_fb_count++;
    }
    return fb_id;
}

static void flip_handler(int fd, unsigned int seq, unsigned int sec, unsigned int usec, void *data)
{
    (void)fd; (void)seq; (void)sec; (void)usec; (void)data;
    g_flip_done = 1;
}

/* Process completed KMS page flips without blocking the GLib main loop.
 * This keeps QEMU's D-Bus UpdateDMABUF calls (and input handling) responsive
 * while the display is flipping; the previous synchronous poll waited up to
 * 20 ms every frame and throttled guest cursor updates to ~38 Hz. */
static void drm_poll_events(void)
{
    if (g_drm_fd < 0) return;
    for (;;) {
        struct pollfd pfd = { .fd = g_drm_fd, .events = POLLIN, .revents = 0 };
        int pr = poll(&pfd, 1, 0);
        if (pr <= 0 || !(pfd.revents & POLLIN)) break;
        drmEventContext evctx;
        memset(&evctx, 0, sizeof(evctx));
        evctx.version = DRM_EVENT_CONTEXT_VERSION;
        evctx.page_flip_handler = flip_handler;
        drmHandleEvent(g_drm_fd, &evctx);
    }
    if (g_flip_pending && g_flip_done) {
        g_flip_done = 0;
        g_flip_pending = 0;
        if (g_active_bo && g_gbm_surf) {
            gbm_surface_release_buffer(g_gbm_surf, g_active_bo);
        }
        g_active_bo = g_inflight_bo;
        g_inflight_bo = NULL;
        if (g_pending_bo) {
            uint32_t fb = fb_for_bo(g_pending_bo);
            if (fb && drmModePageFlip(g_drm_fd, g_crtc, fb,
                                      DRM_MODE_PAGE_FLIP_EVENT, NULL) == 0) {
                g_inflight_bo = g_pending_bo;
                g_pending_bo = NULL;
                g_flip_pending = 1;
                g_flip_done = 0;
            } else if (errno != EBUSY) {
                if (g_gbm_surf) gbm_surface_release_buffer(g_gbm_surf, g_pending_bo);
                g_pending_bo = NULL;
            }
        }
    }
}

void zgpu_poll(void)
{
    if (g_inited) drm_poll_events();
}

int zgpu_init(int drm_fd, uint32_t crtc_id, uint32_t conn_id, const void *mode_ptr,
              int width, int height, char *err, size_t errlen)
{
    if (g_inited) return 0;
    if (!mode_ptr || width <= 0 || height <= 0) {
        set_err(err, errlen, "invalid mode/size");
        return -1;
    }
    g_drm_fd = drm_fd;
    g_crtc = crtc_id;
    g_conn = conn_id;
    g_w = width;
    g_h = height;
    g_mode = *(const drmModeModeInfo *)mode_ptr;

    g_gbm = gbm_create_device(drm_fd);
    if (!g_gbm) {
        set_err(err, errlen, "gbm_create_device failed");
        return -1;
    }
    g_gbm_surf = gbm_surface_create(g_gbm, (uint32_t)width, (uint32_t)height,
                                    GBM_FORMAT_XRGB8888,
                                    GBM_BO_USE_SCANOUT | GBM_BO_USE_RENDERING);
    if (!g_gbm_surf) {
        set_err(err, errlen, "gbm_surface_create failed");
        return -1;
    }
    g_egl_disp = eglGetPlatformDisplay(EGL_PLATFORM_GBM_KHR, g_gbm, NULL);
    if (g_egl_disp == EGL_NO_DISPLAY) {
        set_err(err, errlen, "eglGetPlatformDisplay(GBM) failed");
        return -1;
    }
    EGLint major = 0, minor = 0;
    if (!eglInitialize(g_egl_disp, &major, &minor)) {
        set_err(err, errlen, "eglInitialize failed");
        return -1;
    }
    EGLint cfg_attrs[] = {
        EGL_SURFACE_TYPE, EGL_WINDOW_BIT,
        EGL_RED_SIZE, 8,
        EGL_GREEN_SIZE, 8,
        EGL_BLUE_SIZE, 8,
        EGL_ALPHA_SIZE, 8,
        EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT,
        EGL_NONE
    };
    EGLint ncfg = 0;
    if (!eglChooseConfig(g_egl_disp, cfg_attrs, &g_egl_cfg, 1, &ncfg) || ncfg < 1) {
        set_err(err, errlen, "eglChooseConfig failed");
        return -1;
    }
    if (!eglBindAPI(EGL_OPENGL_ES_API)) {
        set_err(err, errlen, "eglBindAPI(ES) failed");
        return -1;
    }
    g_egl_surf = eglCreateWindowSurface(g_egl_disp, g_egl_cfg,
                                        (EGLNativeWindowType)g_gbm_surf, NULL);
    if (g_egl_surf == EGL_NO_SURFACE) {
        set_err(err, errlen, "eglCreateWindowSurface failed");
        return -1;
    }
    EGLint ctx_attrs[] = { EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE };
    g_egl_ctx = eglCreateContext(g_egl_disp, g_egl_cfg, EGL_NO_CONTEXT, ctx_attrs);
    if (g_egl_ctx == EGL_NO_CONTEXT) {
        set_err(err, errlen, "eglCreateContext failed");
        return -1;
    }
    if (!eglMakeCurrent(g_egl_disp, g_egl_surf, g_egl_surf, g_egl_ctx)) {
        set_err(err, errlen, "eglMakeCurrent failed");
        return -1;
    }
    const char *ren = (const char *)glGetString(GL_RENDERER);
    const char *ver = (const char *)glGetString(GL_VERSION);
    if (ren) snprintf(g_renderer, sizeof(g_renderer), "%s", ren);
    fprintf(stderr, "gpu: EGL %d.%d renderer=%s version=%s %dx%d\n",
            major, minor, ren ? ren : "?", ver ? ver : "?", width, height);

    const char *ext = (const char *)glGetString(GL_EXTENSIONS);
    g_has_row_length = (ext && strstr(ext, "GL_EXT_unpack_subimage") != NULL) ? 1 : 0;
    dmabuf_init();

    GLuint vs = compile_shader(GL_VERTEX_SHADER, vs_src, err, errlen);
    if (!vs) return -1;
    GLuint fs = compile_shader(GL_FRAGMENT_SHADER, fs_src, err, errlen);
    if (!fs) { glDeleteShader(vs); return -1; }
    g_prog = glCreateProgram();
    glAttachShader(g_prog, vs);
    glAttachShader(g_prog, fs);
    glBindAttribLocation(g_prog, 0, "a_pos");
    glBindAttribLocation(g_prog, 1, "a_uv");
    glBindAttribLocation(g_prog, 2, "a_col");
    glLinkProgram(g_prog);
    glDeleteShader(vs);
    glDeleteShader(fs);
    GLint ok = 0;
    glGetProgramiv(g_prog, GL_LINK_STATUS, &ok);
    if (!ok) {
        char log[512];
        glGetProgramInfoLog(g_prog, sizeof(log), NULL, log);
        if (err && errlen) snprintf(err, errlen, "shader link: %s", log);
        return -1;
    }
    g_u_res = glGetUniformLocation(g_prog, "u_res");
    g_u_mode = glGetUniformLocation(g_prog, "u_mode");
    g_u_tex = glGetUniformLocation(g_prog, "u_tex");

    glGenBuffers(1, &g_vbo);
    glBindBuffer(GL_ARRAY_BUFFER, g_vbo);
    glBufferData(GL_ARRAY_BUFFER, (GLsizeiptr)sizeof(g_batch), NULL, GL_STREAM_DRAW);
    glEnableVertexAttribArray(0);
    glEnableVertexAttribArray(1);
    glEnableVertexAttribArray(2);
    glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, sizeof(BatchVertex), (const void *)offsetof(BatchVertex, x));
    glVertexAttribPointer(1, 2, GL_FLOAT, GL_FALSE, sizeof(BatchVertex), (const void *)offsetof(BatchVertex, u));
    glVertexAttribPointer(2, 4, GL_FLOAT, GL_FALSE, sizeof(BatchVertex), (const void *)offsetof(BatchVertex, r));
    glUseProgram(g_prog);
    glUniform2f(g_u_res, (float)width, (float)height);
    glUniform1i(g_u_tex, 0);
    glUniform1i(g_u_mode, 0);
    glViewport(0, 0, width, height);
    glDisable(GL_DEPTH_TEST);
    glDisable(GL_CULL_FACE);
    glEnable(GL_BLEND);
    glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);
    g_batch_quads = 0;
    g_batch_mode = -1;
    g_batch_tex = 0;
    g_inited = 1;
    return 0;
}

void zgpu_shutdown(void)
{
    if (!g_inited) return;
    g_inited = 0;
    if (g_gbm_surf) {
        if (g_pending_bo) gbm_surface_release_buffer(g_gbm_surf, g_pending_bo);
        if (g_inflight_bo) gbm_surface_release_buffer(g_gbm_surf, g_inflight_bo);
        if (g_active_bo) gbm_surface_release_buffer(g_gbm_surf, g_active_bo);
    }
    g_pending_bo = NULL;
    g_inflight_bo = NULL;
    g_active_bo = NULL;
    g_flip_pending = 0;
    g_flip_done = 0;
    if (g_egl_disp != EGL_NO_DISPLAY) {
        eglMakeCurrent(g_egl_disp, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
        if (g_egl_surf != EGL_NO_SURFACE) eglDestroySurface(g_egl_disp, g_egl_surf);
        if (g_egl_ctx != EGL_NO_CONTEXT) eglDestroyContext(g_egl_disp, g_egl_ctx);
        eglTerminate(g_egl_disp);
    }
    g_egl_surf = EGL_NO_SURFACE;
    g_egl_ctx = EGL_NO_CONTEXT;
    g_egl_disp = EGL_NO_DISPLAY;
    if (g_gbm_surf) { gbm_surface_destroy(g_gbm_surf); g_gbm_surf = NULL; }
    if (g_gbm) { gbm_device_destroy(g_gbm); g_gbm = NULL; }
}

const char *zgpu_renderer_string(void) { return g_renderer; }
int zgpu_width(void) { return g_w; }
int zgpu_height(void) { return g_h; }
int zgpu_last_draw_calls(void) { return g_last_draw_calls; }
int zgpu_last_frame_quads(void) { return g_last_frame_quads; }

int zgpu_begin_frame(uint32_t clear_color)
{
    if (!g_inited) return -1;
    drm_poll_events();
    g_batch_quads = 0;
    g_batch_mode = -1;
    g_batch_tex = 0;
    g_batch_linear = 0;
    g_draw_calls = 0;
    g_frame_quads = 0;
    float a = (float)((clear_color >> 24) & 0xFF) / 255.0f;
    float r = (float)((clear_color >> 16) & 0xFF) / 255.0f;
    float g = (float)((clear_color >> 8) & 0xFF) / 255.0f;
    float b = (float)(clear_color & 0xFF) / 255.0f;
    glViewport(0, 0, g_w, g_h);
    glClearColor(r, g, b, a);
    glClear(GL_COLOR_BUFFER_BIT);
    glUseProgram(g_prog);
    glBindBuffer(GL_ARRAY_BUFFER, g_vbo);
    glUniform2f(g_u_res, (float)g_w, (float)g_h);
    glUniform1i(g_u_tex, 0);
    return 0;
}

void zgpu_draw_rect(float x, float y, float w, float h, uint32_t color)
{
    if (!g_inited || w <= 0.0f || h <= 0.0f) return;
    batch_quad(0, 0, x, y, w, h, 0.0f, 0.0f, 1.0f, 1.0f, color);
}

static void texture_set_params(int linear)
{
    const GLint filt = linear ? GL_LINEAR : GL_NEAREST;
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, filt);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, filt);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    glPixelStorei(GL_UNPACK_ALIGNMENT, 1);
}

int zgpu_texture_create(int width, int height)
{
    if (!g_inited || width <= 0 || height <= 0) return 0;
    GLuint tex = 0;
    glGenTextures(1, &tex);
    if (!tex) return 0;
    glBindTexture(GL_TEXTURE_2D, tex);
    texture_set_params(0);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, width, height, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
    if (tex < TEX_REGISTRY) {
        g_texinfo[tex].w = width;
        g_texinfo[tex].h = height;
        g_texinfo[tex].linear = 0;
    }
    return (int)tex;
}

void zgpu_texture_destroy(int tex)
{
    if (!g_inited || tex <= 0) return;
    GLuint t = (GLuint)tex;
    for (int i = 0; i < DMABUF_TEX_MAX; i++) {
        if (g_dmabuf_tex[i].tex == t) {
            glDeleteTextures(1, &t);
            g_egl_destroy_image(g_egl_disp, g_dmabuf_tex[i].img);
            if (g_dmabuf_tex[i].fd >= 0) close(g_dmabuf_tex[i].fd);
            g_dmabuf_tex[i].tex = 0;
            g_dmabuf_tex[i].img = EGL_NO_IMAGE_KHR;
            g_dmabuf_tex[i].fd = -1;
            return;
        }
    }
    glDeleteTextures(1, &t);
    if (t < TEX_REGISTRY) {
        g_texinfo[t].w = 0;
        g_texinfo[t].h = 0;
    }
}

/* bilinear only when the quad is at least as large as the texture (upscaling) */
static int tex_upscaled(GLuint tex, float w, float h)
{
    if (tex >= TEX_REGISTRY || g_texinfo[tex].w <= 0) return 0;
    return (w >= (float)g_texinfo[tex].w && h >= (float)g_texinfo[tex].h) ? 1 : 0;
}

static void upload_rows(GLuint tex, int x, int y, int width, int height,
                        const uint8_t *data, int stride)
{
    glBindTexture(GL_TEXTURE_2D, tex);
    glPixelStorei(GL_UNPACK_ALIGNMENT, 1);
    if (stride == width * 4) {
        glTexSubImage2D(GL_TEXTURE_2D, 0, x, y, width, height, GL_RGBA, GL_UNSIGNED_BYTE, data);
        return;
    }
    if (g_has_row_length && (stride & 3) == 0) {
        glPixelStorei(GL_UNPACK_ROW_LENGTH, stride / 4);
        glTexSubImage2D(GL_TEXTURE_2D, 0, x, y, width, height, GL_RGBA, GL_UNSIGNED_BYTE, data);
        glPixelStorei(GL_UNPACK_ROW_LENGTH, 0);
        return;
    }
    uint8_t *tmp = (uint8_t *)malloc((size_t)width * (size_t)height * 4);
    if (!tmp) return;
    for (int row = 0; row < height; row++) {
        memcpy(tmp + (size_t)row * (size_t)width * 4,
               data + (size_t)row * (size_t)stride,
               (size_t)width * 4);
    }
    glTexSubImage2D(GL_TEXTURE_2D, 0, x, y, width, height, GL_RGBA, GL_UNSIGNED_BYTE, tmp);
    free(tmp);
}

void zgpu_texture_upload_bgra(int tex, const void *data, int stride, int width, int height)
{
    if (!g_inited || tex <= 0 || !data || width <= 0 || height <= 0) return;
    upload_rows((GLuint)tex, 0, 0, width, height, (const uint8_t *)data, stride);
}

/* Upload only a sub-rectangle of a BGRA texture.  `data` points at the first
 * pixel of the rectangle (row y, column x); `stride` is the full row pitch. */
void zgpu_texture_upload_rect_bgra(int tex, const void *data, int stride, int x, int y, int width, int height)
{
    if (!g_inited || tex <= 0 || !data || width <= 0 || height <= 0 || x < 0 || y < 0) return;
    upload_rows((GLuint)tex, x, y, width, height, (const uint8_t *)data, stride);
}

void zgpu_draw_texture_bgra(int tex, float x, float y, float w, float h)
{
    if (!g_inited || tex <= 0 || w <= 0.0f || h <= 0.0f) return;
    batch_quad_f(1, (GLuint)tex, tex_upscaled((GLuint)tex, w, h), x, y, w, h, 0.0f, 0.0f, 1.0f, 1.0f, 0xFFFFFFFFu);
}

void zgpu_draw_texture_transform(int tex, float x, float y, float w, float h, int flip_x, int flip_y)
{
    if (!g_inited || tex <= 0 || w <= 0.0f || h <= 0.0f) return;
    batch_quad_f(1, (GLuint)tex, tex_upscaled((GLuint)tex, w, h), x, y, w, h,
                 flip_x ? 1.0f : 0.0f, flip_y ? 1.0f : 0.0f,
                 flip_x ? -1.0f : 1.0f, flip_y ? -1.0f : 1.0f, 0xFFFFFFFFu);
}

void zgpu_draw_texture_flip(int tex, float x, float y, float w, float h, int flip_y)
{
    zgpu_draw_texture_transform(tex, x, y, w, h, 0, flip_y);
}

/* BGRA texture with its own alpha channel blended over the scene (used for
 * guest-defined hardware cursors). */
void zgpu_draw_texture_bgra_alpha(int tex, float x, float y, float w, float h)
{
    if (!g_inited || tex <= 0 || w <= 0.0f || h <= 0.0f) return;
    batch_quad_f(3, (GLuint)tex, tex_upscaled((GLuint)tex, w, h), x, y, w, h, 0.0f, 0.0f, 1.0f, 1.0f, 0xFFFFFFFFu);
}

void zgpu_draw_texture_bgra_alpha_transform(int tex, float x, float y, float w, float h, int flip_x, int flip_y)
{
    if (!g_inited || tex <= 0 || w <= 0.0f || h <= 0.0f) return;
    batch_quad_f(3, (GLuint)tex, tex_upscaled((GLuint)tex, w, h), x, y, w, h,
                 flip_x ? 1.0f : 0.0f, flip_y ? 1.0f : 0.0f,
                 flip_x ? -1.0f : 1.0f, flip_y ? -1.0f : 1.0f, 0xFFFFFFFFu);
}

/* ---------- dma-buf -> EGLImage import (zero-copy GL scanout) ---------- */
static void dmabuf_init(void)
{
    const char *ext = (const char *)eglQueryString(g_egl_disp, EGL_EXTENSIONS);
    if (!ext || !strstr(ext, "EGL_EXT_image_dma_buf_import")) {
        fprintf(stderr, "gpu: EGL_EXT_image_dma_buf_import not available, dmabuf scanout uses CPU copy\n");
        return;
    }
    g_dmabuf_modifiers = strstr(ext, "EGL_EXT_image_dma_buf_import_modifiers") != NULL;
    g_egl_create_image = (PFNEGLCREATEIMAGEKHRPROC)eglGetProcAddress("eglCreateImageKHR");
    g_egl_destroy_image = (PFNEGLDESTROYIMAGEKHRPROC)eglGetProcAddress("eglDestroyImageKHR");
    g_gl_image_target = (PFNGLEGLIMAGETARGETTEXTURE2DOESPROC)eglGetProcAddress("glEGLImageTargetTexture2DOES");
    const char *glext = (const char *)glGetString(GL_EXTENSIONS);
    if (!g_egl_create_image || !g_egl_destroy_image || !g_gl_image_target || !glext || !strstr(glext, "GL_OES_EGL_image")) {
        fprintf(stderr, "gpu: EGLImage textures not available, dmabuf scanout uses CPU copy\n");
        g_egl_create_image = NULL;
        return;
    }
    g_dmabuf_ok = 1;
    fprintf(stderr, "gpu: dmabuf zero-copy import enabled (modifiers=%d)\n", g_dmabuf_modifiers);
}

int zgpu_can_import_dmabuf(void)
{
    return g_inited && g_dmabuf_ok;
}

int zgpu_import_dmabuf(int fd, int width, int height, int stride, uint32_t fourcc, uint64_t modifier, int linear)
{
    if (!g_dmabuf_ok || fd < 0 || width <= 0 || height <= 0 || stride <= 0) {
        if (fd >= 0) close(fd);
        return 0;
    }
    int slot = -1;
    for (int i = 0; i < DMABUF_TEX_MAX; i++) {
        if (g_dmabuf_tex[i].tex == 0) {
            slot = i;
            break;
        }
    }
    if (slot < 0) {
        close(fd);
        return 0;
    }
    EGLint attrs[32];
    int n = 0;
    attrs[n++] = EGL_WIDTH;
    attrs[n++] = width;
    attrs[n++] = EGL_HEIGHT;
    attrs[n++] = height;
    attrs[n++] = EGL_LINUX_DRM_FOURCC_EXT;
    attrs[n++] = (EGLint)fourcc;
    attrs[n++] = EGL_DMA_BUF_PLANE0_FD_EXT;
    attrs[n++] = fd;
    attrs[n++] = EGL_DMA_BUF_PLANE0_OFFSET_EXT;
    attrs[n++] = 0;
    attrs[n++] = EGL_DMA_BUF_PLANE0_PITCH_EXT;
    attrs[n++] = stride;
    if (g_dmabuf_modifiers) {
        attrs[n++] = EGL_DMA_BUF_PLANE0_MODIFIER_LO_EXT;
        attrs[n++] = (EGLint)(modifier & 0xFFFFFFFFu);
        attrs[n++] = EGL_DMA_BUF_PLANE0_MODIFIER_HI_EXT;
        attrs[n++] = (EGLint)(unsigned int)(modifier >> 32);
    }
    attrs[n++] = EGL_NONE;
    EGLImageKHR img = g_egl_create_image(g_egl_disp, EGL_NO_CONTEXT, EGL_LINUX_DMA_BUF_EXT, NULL, attrs);
    if (img == EGL_NO_IMAGE_KHR) {
        fprintf(stderr, "gpu: dmabuf import failed err=0x%x fourcc=0x%08x mod=0x%llx\n",
                eglGetError(), fourcc, (unsigned long long)modifier);
        close(fd);
        return 0;
    }
    GLuint tex = 0;
    glGenTextures(1, &tex);
    glBindTexture(GL_TEXTURE_2D, tex);
    texture_set_params(linear);
    while (glGetError() != GL_NO_ERROR) {
    }
    g_gl_image_target(GL_TEXTURE_2D, (GLeglImageOES)img);
    GLenum err = glGetError();
    if (err != GL_NO_ERROR || tex == 0) {
        fprintf(stderr, "gpu: EGLImage texture bind failed err=0x%x\n", err);
        if (tex) glDeleteTextures(1, &tex);
        g_egl_destroy_image(g_egl_disp, img);
        close(fd);
        return 0;
    }
    g_dmabuf_tex[slot].tex = tex;
    g_dmabuf_tex[slot].img = img;
    g_dmabuf_tex[slot].fd = fd;
    if (tex < TEX_REGISTRY) {
        g_texinfo[tex].w = width;
        g_texinfo[tex].h = height;
        g_texinfo[tex].linear = linear;
    }
    return (int)tex;
}

int zgpu_font_texture_create(const uint8_t *glyphs, int glyph_count)
{
    if (!g_inited || !glyphs || glyph_count <= 0) return 0;
    int gw = glyph_count * 6;
    int gh = 8;
    uint8_t *tex = (uint8_t *)calloc((size_t)gw * (size_t)gh * 4, 1);
    if (!tex) return 0;
    for (int gi = 0; gi < glyph_count; gi++) {
        for (int row = 0; row < 8; row++) {
            uint8_t bits = glyphs[gi * 8 + row];
            for (int col = 0; col < 6; col++) {
                int x = gi * 6 + col;
                int idx = (row * gw + x) * 4;
                tex[idx + 0] = 255;
                tex[idx + 1] = 255;
                tex[idx + 2] = 255;
                tex[idx + 3] = (bits & (1u << col)) ? 255 : 0;
            }
        }
    }
    GLuint t = 0;
    glGenTextures(1, &t);
    if (!t) { free(tex); return 0; }
    glBindTexture(GL_TEXTURE_2D, t);
    texture_set_params(0);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, gw, gh, 0, GL_RGBA, GL_UNSIGNED_BYTE, tex);
    free(tex);
    g_font_count = glyph_count;
    return (int)t;
}

void zgpu_draw_glyph(int font_tex, int glyph_index, float x, float y, float w, float h, uint32_t color)
{
    if (!g_inited || font_tex <= 0 || glyph_index < 0 || glyph_index >= g_font_count) return;
    batch_quad(2, (GLuint)font_tex, x, y, w, h,
               (float)glyph_index / (float)g_font_count, 0.0f, 1.0f / (float)g_font_count, 1.0f, color);
}

int zgpu_present(void)
{
    if (!g_inited) return -1;
    batch_flush();
    g_last_draw_calls = g_draw_calls;
    g_last_frame_quads = g_frame_quads;
    drm_poll_events();
    if (!eglSwapBuffers(g_egl_disp, g_egl_surf)) {
        fprintf(stderr, "gpu: eglSwapBuffers failed err=0x%x\n", eglGetError());
        return -1;
    }
    struct gbm_bo *bo = gbm_surface_lock_front_buffer(g_gbm_surf);
    if (!bo) {
        fprintf(stderr, "gpu: gbm_surface_lock_front_buffer failed\n");
        return -1;
    }
    uint32_t fb_id = fb_for_bo(bo);
    if (!fb_id) {
        gbm_surface_release_buffer(g_gbm_surf, bo);
        return -1;
    }
    if (!g_present_started) {
        int rc = drmModeSetCrtc(g_drm_fd, g_crtc, fb_id, 0, 0, &g_conn, 1, &g_mode);
        if (rc != 0) {
            fprintf(stderr, "gpu: drmModeSetCrtc failed rc=%d\n", rc);
            gbm_surface_release_buffer(g_gbm_surf, bo);
            return -1;
        }
        g_active_bo = bo;
        g_present_started = 1;
        return 0;
    }
    if (!g_flip_pending) {
        /* A previously queued pending BO (if any) is superseded by this
         * newer frame; release it before issuing the flip. */
        if (g_pending_bo) {
            if (g_gbm_surf) gbm_surface_release_buffer(g_gbm_surf, g_pending_bo);
            g_pending_bo = NULL;
        }
        g_flip_done = 0;
        int rc = drmModePageFlip(g_drm_fd, g_crtc, fb_id, DRM_MODE_PAGE_FLIP_EVENT, NULL);
        if (rc == 0) {
            g_inflight_bo = bo;
            g_flip_pending = 1;
            return 0;
        }
        if (rc != 0 && errno != EBUSY) {
            fprintf(stderr, "gpu: drmModePageFlip failed rc=%d errno=%d\n", rc, errno);
            gbm_surface_release_buffer(g_gbm_surf, bo);
            return -1;
        }
    }
    /* A flip is already in flight: keep only the newest pending frame. */
    if (g_pending_bo) gbm_surface_release_buffer(g_gbm_surf, g_pending_bo);
    g_pending_bo = bo;
    return 0;
}

void zgpu_readback_bgra(uint8_t *dst)
{
    if (!g_inited || !dst) return;
    batch_flush();
    size_t n = (size_t)g_w * (size_t)g_h * 4;
    uint8_t *tmp = (uint8_t *)malloc(n);
    if (!tmp) return;
    glPixelStorei(GL_PACK_ALIGNMENT, 1);
    glReadPixels(0, 0, g_w, g_h, GL_RGBA, GL_UNSIGNED_BYTE, tmp);
    for (int y = 0; y < g_h; y++) {
        const uint8_t *src = tmp + (size_t)(g_h - 1 - y) * (size_t)g_w * 4;
        uint8_t *out = dst + (size_t)y * (size_t)g_w * 4;
        for (int x = 0; x < g_w; x++) {
            uint8_t r = src[x * 4 + 0];
            uint8_t g = src[x * 4 + 1];
            uint8_t b = src[x * 4 + 2];
            out[x * 4 + 0] = b;
            out[x * 4 + 1] = g;
            out[x * 4 + 2] = r;
            out[x * 4 + 3] = 255;
        }
    }
    free(tmp);
}

/* ---------- FreeType UTF-8 text renderer (OTF/TTF/TTC) ---------- */
#include <ft2build.h>
#include FT_FREETYPE_H

static FT_Library g_ft_lib = NULL;
static FT_Face g_ft_face = NULL;
static int g_text_loaded = 0;
static int g_ft_cur_px = 0;

/* All glyph bitmaps are packed into a few shared atlas textures so a whole
 * frame of text can be drawn in one batched draw call per atlas page. */
#define ATLAS_W 2048
#define ATLAS_H 2048
#define ATLAS_PAGES 2
typedef struct { GLuint tex; int cx, cy, row_h; } Atlas;
static Atlas g_atlas[ATLAS_PAGES];
static int g_atlas_pages = 0;

#define TEXT_GLYPH_MAX 4096
#define TEXT_GLYPH_HASH 8192
typedef struct TextGlyph {
    uint32_t cp;
    int px;
    int w, h;
    int left, top;
    int adv;
    uint8_t *bm;
    int page, ax, ay; /* atlas placement; page < 0 when not uploaded yet */
} TextGlyph;

static TextGlyph g_text_glyphs[TEXT_GLYPH_MAX];
static int g_text_glyph_count = 0;
static int g_text_glyph_hash[TEXT_GLYPH_HASH];

static int atlas_new_page(void)
{
    if (g_atlas_pages >= ATLAS_PAGES) return -1;
    Atlas *a = &g_atlas[g_atlas_pages];
    GLuint t = 0;
    glGenTextures(1, &t);
    if (!t) return -1;
    glBindTexture(GL_TEXTURE_2D, t);
    texture_set_params(0);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_ALPHA, ATLAS_W, ATLAS_H, 0, GL_ALPHA, GL_UNSIGNED_BYTE, NULL);
    a->tex = t;
    a->cx = 1;
    a->cy = 1;
    a->row_h = 0;
    return g_atlas_pages++;
}

static int atlas_place(int w, int h, int *page, int *ax, int *ay)
{
    if (w <= 0 || h <= 0 || w + 2 > ATLAS_W || h + 2 > ATLAS_H) return -1;
    for (int p = 0; p < g_atlas_pages; p++) {
        Atlas *a = &g_atlas[p];
        if (a->cx + w + 1 > ATLAS_W) {
            a->cx = 1;
            a->cy += a->row_h + 1;
            a->row_h = 0;
        }
        if (a->cy + h + 1 > ATLAS_H) continue;
        *page = p;
        *ax = a->cx;
        *ay = a->cy;
        a->cx += w + 1;
        if (h > a->row_h) a->row_h = h;
        return 0;
    }
    if (g_atlas_pages < ATLAS_PAGES && atlas_new_page() == 0) {
        return atlas_place(w, h, page, ax, ay);
    }
    return -1;
}

int ztext_init(const char *font_path, char *err, size_t errlen)
{
    if (g_text_loaded) return 0;
    FT_Error e = FT_Init_FreeType(&g_ft_lib);
    if (e) { if (err && errlen) snprintf(err, errlen, "FT_Init_FreeType error %d", e); return -1; }
    e = FT_New_Face(g_ft_lib, font_path, 0, &g_ft_face);
    if (e) { if (err && errlen) snprintf(err, errlen, "FT_New_Face(%s) error %d", font_path, e); return -1; }
    for (int i = 0; i < TEXT_GLYPH_HASH; i++) g_text_glyph_hash[i] = -1;
    g_text_loaded = 1;
    g_ft_cur_px = 0;
    fprintf(stderr, "text: loaded font %s family=%s style=%s\n", font_path,
            g_ft_face->family_name ? g_ft_face->family_name : "?",
            g_ft_face->style_name ? g_ft_face->style_name : "?");
    return 0;
}

int ztext_loaded(void) { return g_text_loaded; }

static uint32_t utf8_next(const uint8_t **pp, const uint8_t *end)
{
    const uint8_t *p = *pp;
    if (p >= end) return 0;
    uint8_t c = *p++;
    uint32_t cp = c;
    if (c >= 0xF0 && p + 2 < end) {
        cp = ((uint32_t)(c & 7) << 18) | ((uint32_t)(p[0] & 63) << 12) | ((uint32_t)(p[1] & 63) << 6) | (uint32_t)(p[2] & 63);
        p += 3;
    } else if (c >= 0xE0 && p + 1 < end) {
        cp = ((uint32_t)(c & 15) << 12) | ((uint32_t)(p[0] & 63) << 6) | (uint32_t)(p[1] & 63);
        p += 2;
    } else if (c >= 0xC0 && p < end) {
        cp = ((uint32_t)(c & 31) << 6) | (uint32_t)(p[0] & 63);
        p += 1;
    }
    *pp = p;
    return cp;
}

static inline uint32_t glyph_hash_key(uint32_t cp, int px)
{
    uint32_t k = cp * 2654435761u + (uint32_t)px * 131u;
    return k & (TEXT_GLYPH_HASH - 1);
}

static TextGlyph *text_glyph(uint32_t cp, int px)
{
    uint32_t slot = glyph_hash_key(cp, px);
    for (int probe = 0; probe < TEXT_GLYPH_HASH; probe++) {
        int idx = g_text_glyph_hash[slot];
        if (idx < 0) break;
        TextGlyph *g = &g_text_glyphs[idx];
        if (g->cp == cp && g->px == px) return g;
        slot = (slot + 1) & (TEXT_GLYPH_HASH - 1);
    }
    if (g_text_glyph_count >= TEXT_GLYPH_MAX) {
        return &g_text_glyphs[0];
    }
    TextGlyph *g = &g_text_glyphs[g_text_glyph_count];
    memset(g, 0, sizeof(*g));
    g->cp = cp;
    g->px = px;
    g->page = -1;
    g_text_glyph_hash[slot] = g_text_glyph_count;
    g_text_glyph_count++;
    if (!g_text_loaded) return g;
    if (g_ft_cur_px != px) {
        FT_Set_Pixel_Sizes(g_ft_face, 0, (FT_UInt)px);
        g_ft_cur_px = px;
    }
    if (FT_Load_Char(g_ft_face, cp, FT_LOAD_RENDER | FT_LOAD_TARGET_NORMAL)) {
        g->adv = px / 2;
        return g;
    }
    FT_GlyphSlot slot2 = g_ft_face->glyph;
    int w = (int)slot2->bitmap.width;
    int h = (int)slot2->bitmap.rows;
    g->w = w; g->h = h;
    g->left = slot2->bitmap_left;
    g->top = slot2->bitmap_top;
    g->adv = (int)(slot2->advance.x >> 6);
    if (g->adv <= 0 && w > 0) g->adv = w;
    if (w > 0 && h > 0) {
        g->bm = (uint8_t *)calloc((size_t)w * (size_t)h, 1);
        if (g->bm) {
            for (int y = 0; y < h; y++) {
                memcpy(g->bm + (size_t)y * (size_t)w,
                       slot2->bitmap.buffer + (size_t)y * (size_t)slot2->bitmap.pitch,
                       (size_t)w);
            }
        }
    }
    return g;
}

int ztext_measure(const char *text, int len, int px)
{
    if (!g_text_loaded || !text || len <= 0) return 0;
    const uint8_t *p = (const uint8_t *)text;
    const uint8_t *end = p + len;
    int w = 0;
    while (p < end) {
        uint32_t cp = utf8_next(&p, end);
        if (!cp) break;
        if (cp == '\n') { if (w < px) w = px; continue; }
        TextGlyph *g = text_glyph(cp, px);
        w += g->adv;
    }
    return w;
}

void ztext_draw_cpu(uint8_t *canvas, int cw, int ch, int x, int y, const char *text, int len, uint32_t color, int px)
{
    if (!g_text_loaded || !canvas || !text || len <= 0) return;
    const uint8_t *p = (const uint8_t *)text;
    const uint8_t *end = p + len;
    int cx = x;
    int baseline = y + px;
    uint8_t cr = (uint8_t)((color >> 16) & 0xFF);
    uint8_t cg = (uint8_t)((color >> 8) & 0xFF);
    uint8_t cb = (uint8_t)(color & 0xFF);
    int ca = (int)((color >> 24) & 0xFF);
    while (p < end) {
        uint32_t cp = utf8_next(&p, end);
        if (!cp) break;
        if (cp == '\n') { cx = x; baseline += px + 4; continue; }
        TextGlyph *g = text_glyph(cp, px);
        int dx = cx + g->left;
        int dy = baseline - g->top;
        if (g->bm && g->w > 0 && g->h > 0) {
            for (int row = 0; row < g->h; row++) {
                int py = dy + row;
                if (py < 0 || py >= ch) continue;
                for (int col = 0; col < g->w; col++) {
                    int pxx = dx + col;
                    if (pxx < 0 || pxx >= cw) continue;
                    int cov = g->bm[(size_t)row * (size_t)g->w + (size_t)col];
                    cov = cov * ca / 255;
                    if (cov <= 0) continue;
                    uint8_t *dst = canvas + ((size_t)py * (size_t)cw + (size_t)pxx) * 4;
                    int inv = 255 - cov;
                    dst[0] = (uint8_t)((cb * cov + dst[0] * inv) / 255);
                    dst[1] = (uint8_t)((cg * cov + dst[1] * inv) / 255);
                    dst[2] = (uint8_t)((cr * cov + dst[2] * inv) / 255);
                    dst[3] = 255;
                }
            }
        }
        cx += g->adv;
    }
}

void ztext_draw_gpu(int x, int y, const char *text, int len, uint32_t color, int px)
{
    if (!g_text_loaded || !g_inited || !text || len <= 0) return;
    const uint8_t *p = (const uint8_t *)text;
    const uint8_t *end = p + len;
    int cx = x;
    int baseline = y + px;
    while (p < end) {
        uint32_t cp = utf8_next(&p, end);
        if (!cp) break;
        if (cp == '\n') { cx = x; baseline += px + 4; continue; }
        TextGlyph *g = text_glyph(cp, px);
        if (g->bm && g->w > 0 && g->h > 0) {
            if (g->page < 0) {
                int page = 0, ax = 0, ay = 0;
                if (atlas_place(g->w, g->h, &page, &ax, &ay) == 0) {
                    glBindTexture(GL_TEXTURE_2D, g_atlas[page].tex);
                    glPixelStorei(GL_UNPACK_ALIGNMENT, 1);
                    glTexSubImage2D(GL_TEXTURE_2D, 0, ax, ay, g->w, g->h, GL_ALPHA, GL_UNSIGNED_BYTE, g->bm);
                    g->page = page;
                    g->ax = ax;
                    g->ay = ay;
                }
            }
            if (g->page >= 0) {
                int dx = cx + g->left;
                int dy = baseline - g->top;
                batch_quad(2, g_atlas[g->page].tex, (float)dx, (float)dy, (float)g->w, (float)g->h,
                           (float)g->ax / (float)ATLAS_W, (float)g->ay / (float)ATLAS_H,
                           (float)g->w / (float)ATLAS_W, (float)g->h / (float)ATLAS_H, color);
            }
        }
        cx += g->adv;
    }
}
