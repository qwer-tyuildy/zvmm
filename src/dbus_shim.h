#ifndef ZVMM_DBUS_SHIM_H
#define ZVMM_DBUS_SHIM_H

#include <stdint.h>
#include <stddef.h>
#include <sys/types.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct ZDisplay ZDisplay;

typedef struct {
    void *userdata;
    void (*scanout)(void *ud, uint32_t width, uint32_t height, uint32_t stride,
                    uint32_t pixman_format, const uint8_t *data, size_t len);
    void (*update)(void *ud, int32_t x, int32_t y, int32_t width, int32_t height,
                   uint32_t stride, uint32_t pixman_format, const uint8_t *data,
                   size_t len);
    void (*disable)(void *ud);
    void (*mouse_set)(void *ud, int32_t x, int32_t y, int32_t on);
    void (*cursor_define)(void *ud, int32_t width, int32_t height, int32_t hot_x,
                          int32_t hot_y, const uint8_t *data, size_t len);
    /* GL scanout (ScanoutDMABUF): if provided and it returns non-zero the callee
     * has taken ownership of `fd` and renders the buffer itself (GPU import);
     * the shim then skips the CPU mmap/copy path and only reports dirty rects
     * through dmabuf_update. On failure return 0 without closing `fd`. */
    int (*dmabuf)(void *ud, int fd, uint32_t width, uint32_t height, uint32_t stride,
                  uint32_t fourcc, uint64_t modifier, int y0_top);
    void (*dmabuf_update)(void *ud, int32_t x, int32_t y, int32_t width, int32_t height);
} ZDisplayCallbacks;

/* Connect to QEMU's D-Bus display (bus mode) and register a listener.
 * Blocks until the listener peer connection is established. */
ZDisplay *zdisplay_connect(const char *bus_address, const char *bus_name,
                           const char *console_path,
                           const ZDisplayCallbacks *callbacks,
                           char **error_out);
void zdisplay_set_accept(ZDisplay *disp, int accept);
void zdisplay_set_cursor_accept(ZDisplay *disp, int accept);
void zdisplay_poll(ZDisplay *disp);
void zdisplay_destroy(ZDisplay *disp);

/* Input injection (fire-and-forget async calls on the control connection). */
int zdisplay_key_press(ZDisplay *disp, uint32_t keycode);
int zdisplay_key_release(ZDisplay *disp, uint32_t keycode);
int zdisplay_mouse_abs(ZDisplay *disp, uint32_t x, uint32_t y);
int zdisplay_mouse_button(ZDisplay *disp, uint32_t button, int down);
int zdisplay_mouse_rel(ZDisplay *disp, int32_t dx, int32_t dy);
int zdisplay_set_ui_info(ZDisplay *disp, uint32_t width, uint32_t height);

/* Process / Unix socket / filesystem helpers. */
int zvmm_set_nonblock(int fd);
int zvmm_mkdir_p(const char *path);
int zvmm_path_exists(const char *path);
int zvmm_connect_unix(const char *path, int timeout_ms);
int zvmm_listen_unix(const char *path, int backlog);
pid_t zvmm_spawn(char *const argv[], const char *log_path);
int zvmm_waitpid_nohang(pid_t pid, int *status);
int zvmm_kill(pid_t pid, int sig);
int zvmm_read(int fd, void *buf, int len);
int zvmm_system_reboot(void);
int zvmm_system_poweroff(void);
char *zvmm_read_file(const char *path, size_t *out_len);
int zvmm_write_file(const char *path, const char *data, size_t len);
char *zvmm_read_file_timeout(const char *path, size_t *out_len, int timeout_ms);
int zvmm_write_file_timeout(const char *path, const char *data, size_t len, int timeout_ms);
int zvmm_remove_file(const char *path);
int zvmm_plugin_spawn(const char *dir, const char *entry, const char *id, const char *log_path, int *in_fd_out, int *out_fd_out, int *pid_out);
int zvmm_plugin_stop(int pid);
int zvmm_plugin_stop_wait(int pid);
int zvmm_plugin_reap(int pid);
int zvmm_plugin_kill(int pid);
int zvmm_create_disk(const char *path, int size_mb);
int zvmm_list_dir(const char *path, char *out, size_t cap);
int zvmm_shell_exec(const char *cmd, char *out, size_t cap, int timeout_ms);
int zvmm_net_info(char *out, size_t cap);
int zvmm_file_preview(const char *path, char *out, size_t cap);

/* File manager operations */
int zvmm_fs_mkdir(const char *path);
int zvmm_fs_create_file(const char *path);
int zvmm_fs_rename(const char *oldp, const char *newp);
int zvmm_fs_delete(const char *path);
int zvmm_fs_copy(const char *src, const char *dst);
int zvmm_fs_move(const char *src, const char *dst);
int zvmm_usb_toggle(char *mnt_out, size_t cap);
int zvmm_host_net_apply(const char *ifname, const char *cidr, const char *gw, const char *dns);
int zvmm_bridge_ensure(const char *name);
int zvmm_wifi_scan(const char *iface, char *out, size_t cap);
int zvmm_wifi_connect(const char *iface, const char *ssid, const char *pass);
int zvmm_wifi_disconnect(const char *iface);
int zvmm_wifi_status(const char *iface, char *out, size_t cap);
/* List USB devices currently attached to selected host buses (CSV, e.g. "7,8").
   Output lines: "USBHOST bus=N addr=M port=P". Returns count or -1. */
int zvmm_usb_host_scan(const char *buses_csv, char *out, size_t cap);
int zvmm_tap_cleanup(const char *name);
int zvmm_fs_usage(const char *path, unsigned long long *total_kb, unsigned long long *avail_kb);
int zvmm_debugd_running(void);
int zvmm_debugd_start(void);
int zvmm_debugd_stop(void);
int zvmm_up2k_running(void);
int zvmm_up2k_start(void);
int zvmm_up2k_stop(void);
int zvmm_vm_proc_metrics(const char *name, char *out, size_t cap);

/* Interactive PTY shell (xterm-like terminal) */
int zvmm_pty_open(int rows, int cols, int *pid_out);
int zvmm_pty_read(int fd, char *out, int cap);
int zvmm_pty_write(int fd, const char *data, int len);
int zvmm_pty_close(int fd);

/* Low-level evdev helpers (ioctl macros do not translate to Zig cleanly). */
int zvmm_evdev_grab(int fd);
int zvmm_evdev_ungrab(int fd);
int zvmm_evdev_evbits(int fd, unsigned char *bits, int nbytes);
int zvmm_evdev_keybits(int fd, unsigned char *bits, int nbytes);
int zvmm_evdev_relbits(int fd, unsigned char *bits, int nbytes);

/* Global GLib main loop helpers. tick returns non-zero to stop the loop. */
typedef int (*ZTickFunc)(void *userdata);
typedef void (*ZInputNotify)(void *userdata);
void zvmm_start_watchdog(int max_rss_mb);
void zmain_run(ZTickFunc tick, void *userdata, int tick_ms);
void zmain_add_fd(int fd, ZInputNotify cb, void *userdata);
void zmain_quit(void);

#ifdef __cplusplus
}
#endif

#endif
