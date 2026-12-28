/* Test helper: creates a virtual keyboard + relative mouse via /dev/uinput,
 * prints their evdev paths as "KBD=/dev/input/eventN" / "MOUSE=/dev/input/eventM",
 * then executes simple text commands from stdin to inject input events.
 *
 * Commands:
 *   key <linux_keycode> <0|1>
 *   btn <linux_btn_code> <0|1>
 *   type <text>          (lowercase letters, digits, space, . / - , = ; ')
 *   move <dx> <dy>
 *   wheel <n>
 *   sleep <ms>
 *   quit
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <dirent.h>
#include <errno.h>
#include <time.h>
#include <linux/uinput.h>
#include <linux/input.h>

static void emit(int fd, int type, int code, int val)
{
    struct input_event ev;
    memset(&ev, 0, sizeof(ev));
    ev.type = type;
    ev.code = code;
    ev.value = val;
    if (write(fd, &ev, sizeof(ev)) < 0) {
        perror("write uinput");
    }
}

static void sync_ev(int fd)
{
    emit(fd, EV_SYN, SYN_REPORT, 0);
}

static int make_kbd(void)
{
    int fd = open("/dev/uinput", O_WRONLY | O_NONBLOCK);
    if (fd < 0) { perror("open /dev/uinput"); return -1; }
    ioctl(fd, UI_SET_EVBIT, EV_KEY);
    for (int k = 1; k < 256; k++) {
        ioctl(fd, UI_SET_KEYBIT, k);
    }
    struct uinput_setup uset;
    memset(&uset, 0, sizeof(uset));
    uset.id.bustype = BUS_USB;
    uset.id.vendor = 0x1234;
    uset.id.product = 0x5678;
    uset.id.version = 1;
    snprintf(uset.name, sizeof(uset.name), "zvmm-test-kbd");
    if (ioctl(fd, UI_DEV_SETUP, &uset) < 0) { perror("UI_DEV_SETUP kbd"); return -1; }
    if (ioctl(fd, UI_DEV_CREATE) < 0) { perror("UI_DEV_CREATE kbd"); return -1; }
    return fd;
}

static int make_mouse(void)
{
    int fd = open("/dev/uinput", O_WRONLY | O_NONBLOCK);
    if (fd < 0) { perror("open /dev/uinput"); return -1; }
    ioctl(fd, UI_SET_EVBIT, EV_KEY);
    ioctl(fd, UI_SET_EVBIT, EV_REL);
    ioctl(fd, UI_SET_KEYBIT, BTN_LEFT);
    ioctl(fd, UI_SET_KEYBIT, BTN_RIGHT);
    ioctl(fd, UI_SET_KEYBIT, BTN_MIDDLE);
    ioctl(fd, UI_SET_KEYBIT, BTN_SIDE);
    ioctl(fd, UI_SET_KEYBIT, BTN_EXTRA);
    ioctl(fd, UI_SET_RELBIT, REL_X);
    ioctl(fd, UI_SET_RELBIT, REL_Y);
    ioctl(fd, UI_SET_RELBIT, REL_WHEEL);
    struct uinput_setup uset;
    memset(&uset, 0, sizeof(uset));
    uset.id.bustype = BUS_USB;
    uset.id.vendor = 0x1234;
    uset.id.product = 0x9abc;
    uset.id.version = 1;
    snprintf(uset.name, sizeof(uset.name), "zvmm-test-mouse");
    if (ioctl(fd, UI_DEV_SETUP, &uset) < 0) { perror("UI_DEV_SETUP mouse"); return -1; }
    if (ioctl(fd, UI_DEV_CREATE) < 0) { perror("UI_DEV_CREATE mouse"); return -1; }
    return fd;
}

static int find_event(const char *want_name, char *out, size_t outlen)
{
    for (int attempt = 0; attempt < 50; attempt++) {
        DIR *d = opendir("/sys/class/input");
        if (!d) return -1;
        struct dirent *ent;
        while ((ent = readdir(d))) {
            if (strncmp(ent->d_name, "event", 5) != 0) continue;
            char path[512];
            snprintf(path, sizeof(path), "/sys/class/input/%s/device/name", ent->d_name);
            FILE *f = fopen(path, "r");
            if (!f) continue;
            char name[256] = {0};
            if (fgets(name, sizeof(name), f)) {
                name[strcspn(name, "\n")] = 0;
            }
            fclose(f);
            if (strcmp(name, want_name) == 0) {
                snprintf(out, outlen, "/dev/input/%s", ent->d_name);
                closedir(d);
                return 0;
            }
        }
        closedir(d);
        usleep(100000);
    }
    return -1;
}

static int char_to_keycode(char c, int *shift)
{
    *shift = 0;
    if (c >= 'a' && c <= 'z') {
        static const int lower[26] = {
            KEY_A, KEY_B, KEY_C, KEY_D, KEY_E, KEY_F, KEY_G, KEY_H, KEY_I,
            KEY_J, KEY_K, KEY_L, KEY_M, KEY_N, KEY_O, KEY_P, KEY_Q, KEY_R,
            KEY_S, KEY_T, KEY_U, KEY_V, KEY_W, KEY_X, KEY_Y, KEY_Z
        };
        return lower[c - 'a'];
    }
    if (c >= 'A' && c <= 'Z') {
        *shift = 1;
        static const int upper[26] = {
            KEY_A, KEY_B, KEY_C, KEY_D, KEY_E, KEY_F, KEY_G, KEY_H, KEY_I,
            KEY_J, KEY_K, KEY_L, KEY_M, KEY_N, KEY_O, KEY_P, KEY_Q, KEY_R,
            KEY_S, KEY_T, KEY_U, KEY_V, KEY_W, KEY_X, KEY_Y, KEY_Z
        };
        return upper[c - 'A'];
    }
    if (c >= '0' && c <= '9') {
        static const int digits[10] = {
            KEY_0, KEY_1, KEY_2, KEY_3, KEY_4, KEY_5, KEY_6, KEY_7, KEY_8, KEY_9
        };
        return digits[c - '0'];
    }
    switch (c) {
    case ' ': return KEY_SPACE;
    case '.': return KEY_DOT;
    case '/': return KEY_SLASH;
    case '-': return KEY_MINUS;
    case '=': return KEY_EQUAL;
    case ',': return KEY_COMMA;
    case ';': return KEY_SEMICOLON;
    case '\'': return KEY_APOSTROPHE;
    case '[': return KEY_LEFTBRACE;
    case ']': return KEY_RIGHTBRACE;
    case '\\': return KEY_BACKSLASH;
    case '`': return KEY_GRAVE;
    case '_': *shift = 1; return KEY_MINUS;
    case '+': *shift = 1; return KEY_EQUAL;
    case ':': *shift = 1; return KEY_SEMICOLON;
    case '"': *shift = 1; return KEY_APOSTROPHE;
    case '<': *shift = 1; return KEY_COMMA;
    case '>': *shift = 1; return KEY_DOT;
    case '?': *shift = 1; return KEY_SLASH;
    case '|': *shift = 1; return KEY_BACKSLASH;
    case '~': *shift = 1; return KEY_GRAVE;
    case '!': *shift = 1; return KEY_1;
    case '@': *shift = 1; return KEY_2;
    case '#': *shift = 1; return KEY_3;
    case '$': *shift = 1; return KEY_4;
    case '%': *shift = 1; return KEY_5;
    case '^': *shift = 1; return KEY_6;
    case '&': *shift = 1; return KEY_7;
    case '*': *shift = 1; return KEY_8;
    case '(': *shift = 1; return KEY_9;
    case ')': *shift = 1; return KEY_0;
    case '{': *shift = 1; return KEY_LEFTBRACE;
    case '}': *shift = 1; return KEY_RIGHTBRACE;
    default: return -1;
    }
}

int main(void)
{
    int kfd = make_kbd();
    int mfd = make_mouse();
    if (kfd < 0 || mfd < 0) return 1;
    char kpath[256] = {0}, mpath[256] = {0};
    if (find_event("zvmm-test-kbd", kpath, sizeof(kpath)) < 0 ||
        find_event("zvmm-test-mouse", mpath, sizeof(mpath)) < 0) {
        fprintf(stderr, "could not find uinput event devices\n");
        return 1;
    }
    printf("KBD=%s\nMOUSE=%s\n", kpath, mpath);
    fflush(stdout);

    char line[256];
    while (fgets(line, sizeof(line), stdin)) {
        char cmd[32] = {0};
        int a = 0, b = 0;
        if (strncmp(line, "type ", 5) == 0) {
            char *text = line + 5;
            size_t len = strlen(text);
            while (len > 0 && (text[len-1] == '\n' || text[len-1] == '\r')) text[--len] = 0;
            for (size_t i = 0; i < len; i++) {
                int shift = 0;
                int kc = char_to_keycode(text[i], &shift);
                if (kc < 0) continue;
                if (shift) {
                    emit(kfd, EV_KEY, KEY_LEFTSHIFT, 1);
                    sync_ev(kfd);
                    usleep(5000);
                }
                emit(kfd, EV_KEY, kc, 1);
                sync_ev(kfd);
                usleep(12000);
                emit(kfd, EV_KEY, kc, 0);
                sync_ev(kfd);
                if (shift) {
                    emit(kfd, EV_KEY, KEY_LEFTSHIFT, 0);
                    sync_ev(kfd);
                }
                usleep(12000);
            }
            continue;
        }
        if (sscanf(line, "%31s", cmd) != 1) continue;
        if (strcmp(cmd, "quit") == 0) break;
        if (strcmp(cmd, "key") == 0 && sscanf(line, "%*s %d %d", &a, &b) == 2) {
            emit(kfd, EV_KEY, a, b);
            sync_ev(kfd);
        } else if (strcmp(cmd, "btn") == 0 && sscanf(line, "%*s %d %d", &a, &b) == 2) {
            emit(mfd, EV_KEY, a, b);
            sync_ev(mfd);
        } else if (strcmp(cmd, "move") == 0 && sscanf(line, "%*s %d %d", &a, &b) == 2) {
            emit(mfd, EV_REL, REL_X, a);
            emit(mfd, EV_REL, REL_Y, b);
            sync_ev(mfd);
        } else if (strcmp(cmd, "wheel") == 0 && sscanf(line, "%*s %d", &a) == 1) {
            emit(mfd, EV_REL, REL_WHEEL, a);
            sync_ev(mfd);
        } else if (strcmp(cmd, "sleep") == 0 && sscanf(line, "%*s %d", &a) == 1) {
            usleep((useconds_t)a * 1000);
        } else {
            fprintf(stderr, "bad command: %s", line);
        }
    }
    /* leave devices around briefly so ungrab/close happens cleanly */
    usleep(100000);
    ioctl(kfd, UI_DEV_DESTROY);
    ioctl(mfd, UI_DEV_DESTROY);
    close(kfd);
    close(mfd);
    return 0;
}
