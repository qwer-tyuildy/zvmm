#include "zvmm_ui.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <dirent.h>
#include <errno.h>
#include <time.h>
#include <limits.h>
#include <sys/stat.h>
#include <sys/types.h>

#define MAX_ENT 128
#define ROOT "/mnt/appdata"
static char cwd[PATH_MAX] = "/mnt/appdata/share";
typedef struct { char name[192]; int isdir; long long size; time_t mtime; } Entry;
static Entry ents[MAX_ENT];
static int ent_count = 0;
static char selected[192] = "";
static char name_in[192] = "";
static char msg[256] = "";
static int msg_kind = 0; /* 0 info, 1 success, 2 error, 3 warning */
static int confirm_delete = 0;
static char confirm_target[192] = "";
static char clip_path[PATH_MAX] = "";
static int clip_mode = 0; /* 1 copy, 2 cut */
static int confirm_paste = 0;
static int preview_mode = 0;
static char preview_name[192] = "";
static char preview_text[70000];

static void set_msg(int kind, const char *m) { msg_kind = kind; snprintf(msg, sizeof(msg), "%s", m ? m : ""); }
static int starts_with(const char *s, const char *p) { return strncmp(s, p, strlen(p)) == 0; }
static int valid_name(const char *s) {
    if (!s || !*s) return 0;
    size_t n = strlen(s);
    if (n > 160 || strcmp(s, ".") == 0 || strcmp(s, "..") == 0) return 0;
    for (size_t i = 0; i < n; i++) {
        unsigned char c = (unsigned char)s[i];
        if (c == '/' || c == '\\' || c < 0x20 || c == 0x7f) return 0;
    }
    return 1;
}
static int path_safe(const char *p) {
    if (!starts_with(p, ROOT)) return 0;
    if (p[strlen(ROOT)] != 0 && p[strlen(ROOT)] != '/') return 0;
    return strstr(p, "/../") == NULL && !strstr(p, "/..") ;
}
static void fmt_size(char *buf, size_t cap, long long sz) {
    if (sz >= 1024LL*1024*1024) snprintf(buf, cap, "%.1f GB", sz / (1024.0*1024*1024));
    else if (sz >= 1024LL*1024) snprintf(buf, cap, "%.1f MB", sz / (1024.0*1024));
    else if (sz >= 1024) snprintf(buf, cap, "%.1f KB", sz / 1024.0);
    else snprintf(buf, cap, "%lld B", sz);
}
static void fmt_time(time_t t, char *buf, size_t cap) {
    struct tm tmv;
    if (!localtime_r(&t, &tmv)) { snprintf(buf, cap, "-"); return; }
    strftime(buf, cap, "%Y-%m-%d %H:%M", &tmv);
}
static int cmp_idx(const void *a, const void *b) {
    int ia = *(const int *)a, ib = *(const int *)b;
    if (ents[ia].isdir != ents[ib].isdir) return ents[ib].isdir - ents[ia].isdir;
    return strcmp(ents[ia].name, ents[ib].name);
}
static void load_dir(void) {
    ent_count = 0;
    confirm_delete = 0; confirm_target[0] = 0; confirm_paste = 0;
    DIR *d = opendir(cwd);
    if (!d) { set_msg(2, "无法打开当前目录"); ent_count = 0; return; }
    struct dirent *de;
    while ((de = readdir(d)) && ent_count < MAX_ENT) {
        if (!strcmp(de->d_name, ".") || !strcmp(de->d_name, "..")) continue;
        char full[PATH_MAX];
        snprintf(full, sizeof(full), "%s/%s", cwd, de->d_name);
        struct stat st;
        if (lstat(full, &st) != 0) continue;
        Entry *e = &ents[ent_count];
        snprintf(e->name, sizeof(e->name), "%s", de->d_name);
        e->isdir = S_ISDIR(st.st_mode) ? 1 : 0;
        e->size = (long long)st.st_size;
        e->mtime = st.st_mtime;
        ent_count++;
    }
    closedir(d);
    int idx[MAX_ENT];
    for (int i = 0; i < ent_count; i++) idx[i] = i;
    qsort(idx, ent_count, sizeof(int), cmp_idx);
    Entry tmp[MAX_ENT];
    for (int i = 0; i < ent_count; i++) tmp[i] = ents[idx[i]];
    memcpy(ents, tmp, sizeof(Entry) * ent_count);
    int found = 0;
    for (int i = 0; i < ent_count; i++) if (selected[0] && strcmp(ents[i].name, selected) == 0) found = 1;
    if (!found) { selected[0] = 0; name_in[0] = 0; }
}
static int go_dir(const char *path) {
    if (!path_safe(path)) return 0;
    struct stat st;
    if (stat(path, &st) != 0 || !S_ISDIR(st.st_mode)) return 0;
    char resolved[PATH_MAX];
    if (!realpath(path, resolved)) return 0;
    if (!path_safe(resolved)) return 0;
    if (strcmp(resolved, ROOT) != 0 && !starts_with(resolved, ROOT "/")) return 0;
    snprintf(cwd, sizeof(cwd), "%s", resolved);
    selected[0] = 0; name_in[0] = 0; preview_mode = 0;
    load_dir();
    return 1;
}
static void go_up(void) {
    if (strcmp(cwd, ROOT) == 0 || !starts_with(cwd, ROOT "/")) return;
    char *slash = strrchr(cwd, '/');
    if (!slash || slash == cwd) return;
    *slash = 0;
    if (!path_safe(cwd)) { snprintf(cwd, sizeof(cwd), "%s", ROOT "/share"); }
    selected[0] = 0; name_in[0] = 0; preview_mode = 0;
    load_dir();
}
static void select_item(const char *name) {
    if (!valid_name(name)) return;
    snprintf(selected, sizeof(selected), "%s", name);
    snprintf(name_in, sizeof(name_in), "%s", name);
    confirm_delete = 0; confirm_target[0] = 0; confirm_paste = 0;
    preview_mode = 0;
    msg[0] = 0;
}
static int copy_tree(const char *src, const char *dst, int depth, int *cnt);
static int remove_tree(const char *path, int depth, int *cnt) {
    if (depth > 8 || *cnt > 600) return -1;
    struct stat st;
    if (lstat(path, &st) != 0) return -1;
    if (S_ISLNK(st.st_mode) || S_ISREG(st.st_mode)) { if (unlink(path) != 0) return -1; (*cnt)++; return 0; }
    if (!S_ISDIR(st.st_mode)) return -1;
    DIR *d = opendir(path);
    if (!d) return -1;
    struct dirent *de;
    while ((de = readdir(d))) {
        if (!strcmp(de->d_name, ".") || !strcmp(de->d_name, "..")) continue;
        char child[PATH_MAX];
        snprintf(child, sizeof(child), "%s/%s", path, de->d_name);
        if (remove_tree(child, depth + 1, cnt) != 0) { closedir(d); return -1; }
    }
    closedir(d);
    if (rmdir(path) != 0) return -1;
    (*cnt)++;
    return 0;
}
static int copy_file(const char *src, const char *dst) {
    int in = open(src, O_RDONLY);
    if (in < 0) return -1;
    struct stat st;
    if (fstat(in, &st) != 0) { close(in); return -1; }
    int out = open(dst, O_WRONLY | O_CREAT | O_TRUNC, st.st_mode & 0777);
    if (out < 0) { close(in); return -1; }
    char buf[16384];
    ssize_t n;
    while ((n = read(in, buf, sizeof(buf))) > 0) {
        ssize_t off = 0;
        while (off < n) {
            ssize_t w = write(out, buf + off, (size_t)(n - off));
            if (w <= 0) { close(in); close(out); unlink(dst); return -1; }
            off += w;
        }
    }
    close(in);
    if (close(out) != 0) return -1;
    return n < 0 ? -1 : 0;
}
static int copy_tree(const char *src, const char *dst, int depth, int *cnt) {
    if (depth > 8 || *cnt > 600) return -1;
    struct stat st;
    if (lstat(src, &st) != 0) return -1;
    if (S_ISLNK(st.st_mode)) return -1;
    if (S_ISREG(st.st_mode)) { if (copy_file(src, dst) != 0) return -1; (*cnt)++; return 0; }
    if (!S_ISDIR(st.st_mode)) return -1;
    if (mkdir(dst, st.st_mode & 0777) != 0 && errno != EEXIST) return -1;
    DIR *d = opendir(src);
    if (!d) return -1;
    struct dirent *de;
    while ((de = readdir(d))) {
        if (!strcmp(de->d_name, ".") || !strcmp(de->d_name, "..")) continue;
        char s2[PATH_MAX], d2[PATH_MAX];
        snprintf(s2, sizeof(s2), "%s/%s", src, de->d_name);
        snprintf(d2, sizeof(d2), "%s/%s", dst, de->d_name);
        if (copy_tree(s2, d2, depth + 1, cnt) != 0) { closedir(d); return -1; }
    }
    closedir(d);
    return 0;
}
static void refresh_selected_meta(void) {
    if (!selected[0]) return;
    char full[PATH_MAX];
    snprintf(full, sizeof(full), "%s/%s", cwd, selected);
    struct stat st;
    if (lstat(full, &st) != 0) { selected[0] = 0; name_in[0] = 0; }
}
static void open_selected(void) {
    if (!selected[0]) { set_msg(3, "请先选择一个文件或目录"); return; }
    char full[PATH_MAX];
    snprintf(full, sizeof(full), "%s/%s", cwd, selected);
    struct stat st;
    if (lstat(full, &st) != 0) { set_msg(2, "项目不存在"); load_dir(); return; }
    if (S_ISDIR(st.st_mode)) { if (!go_dir(full)) set_msg(2, "无法进入目录"); return; }
    if (S_ISLNK(st.st_mode)) { set_msg(2, "符号链接不支持直接操作"); return; }
    if (!S_ISREG(st.st_mode)) { set_msg(2, "不是普通文件"); return; }
    if (st.st_size > 65536) { set_msg(3, "文件过大，仅支持 64KB 以下文本预览"); return; }
    int fd = open(full, O_RDONLY);
    if (fd < 0) { set_msg(2, "无法打开文件"); return; }
    ssize_t n = read(fd, preview_text, 65536);
    close(fd);
    if (n < 0) { set_msg(2, "读取失败"); return; }
    for (ssize_t i = 0; i < n; i++) if (preview_text[i] == 0) { set_msg(3, "二进制文件，不支持文本预览"); return; }
    preview_text[n] = 0;
    snprintf(preview_name, sizeof(preview_name), "%s", selected);
    preview_mode = 1;
    set_msg(0, "文本预览（只读）");
}
static void do_create(int isdir) {
    if (!valid_name(name_in)) { set_msg(2, "名称非法（禁止 /、\\、..、控制字符）"); return; }
    char full[PATH_MAX];
    snprintf(full, sizeof(full), "%s/%s", cwd, name_in);
    if (!path_safe(full)) { set_msg(2, "路径越界"); return; }
    struct stat st;
    if (lstat(full, &st) == 0) { set_msg(2, "同名文件或目录已存在"); return; }
    if (isdir) {
        if (mkdir(full, 0755) != 0) { set_msg(2, "创建目录失败"); return; }
        set_msg(1, "已创建目录");
    } else {
        int fd = open(full, O_WRONLY | O_CREAT | O_EXCL, 0644);
        if (fd < 0) { set_msg(2, "创建文件失败"); return; }
        close(fd);
        set_msg(1, "已创建文件");
    }
    snprintf(selected, sizeof(selected), "%s", name_in);
    load_dir();
}
static void do_rename(void) {
    if (!selected[0]) { set_msg(3, "请先选择要重命名的项目"); return; }
    if (!valid_name(name_in)) { set_msg(2, "新名称非法"); return; }
    if (strcmp(selected, name_in) == 0) { set_msg(3, "名称未变化"); return; }
    char oldp[PATH_MAX], newp[PATH_MAX];
    snprintf(oldp, sizeof(oldp), "%s/%s", cwd, selected);
    snprintf(newp, sizeof(newp), "%s/%s", cwd, name_in);
    struct stat st;
    if (lstat(newp, &st) == 0) { set_msg(2, "目标名称已存在"); return; }
    if (rename(oldp, newp) != 0) { set_msg(2, "重命名失败"); return; }
    snprintf(selected, sizeof(selected), "%s", name_in);
    load_dir();
    set_msg(1, "已重命名");
}
static void do_delete(void) {
    if (!selected[0]) { set_msg(3, "请先选择要删除的项目"); return; }
    if (!confirm_delete || strcmp(confirm_target, selected) != 0) {
        confirm_delete = 1;
        snprintf(confirm_target, sizeof(confirm_target), "%s", selected);
        set_msg(3, "再次点击「确认删除」执行删除");
        return;
    }
    char full[PATH_MAX];
    snprintf(full, sizeof(full), "%s/%s", cwd, selected);
    if (!path_safe(full) || strcmp(full, ROOT) == 0) { set_msg(2, "禁止删除该路径"); return; }
    int cnt = 0;
    if (remove_tree(full, 0, &cnt) != 0) { set_msg(2, "删除失败（可能权限不足或目录非空）"); return; }
    char m[128];
    snprintf(m, sizeof(m), "已删除 %d 个项目", cnt);
    set_msg(1, m);
    selected[0] = 0; name_in[0] = 0;
    load_dir();
}
static void do_copy(int cut) {
    if (!selected[0]) { set_msg(3, "请先选择项目"); return; }
    char full[PATH_MAX];
    snprintf(full, sizeof(full), "%s/%s", cwd, selected);
    if (!path_safe(full)) { set_msg(2, "路径非法"); return; }
    snprintf(clip_path, sizeof(clip_path), "%s", full);
    clip_mode = cut ? 2 : 1;
    confirm_paste = 0;
    set_msg(1, cut ? "已剪切，请进入目标目录后点击粘贴" : "已复制，请进入目标目录后点击粘贴");
}
static void do_paste(void) {
    if (clip_mode == 0 || !clip_path[0]) { set_msg(3, "剪贴板为空"); return; }
    const char *base = strrchr(clip_path, '/');
    base = base ? base + 1 : clip_path;
    char dst[PATH_MAX];
    snprintf(dst, sizeof(dst), "%s/%s", cwd, base);
    if (!path_safe(dst)) { set_msg(2, "目标路径非法"); return; }
    if (strcmp(clip_path, dst) == 0 || starts_with(dst, clip_path) && strlen(dst) > strlen(clip_path) && dst[strlen(clip_path)] == '/') {
        set_msg(2, "不能复制到自身或其子目录"); return;
    }
    struct stat st;
    if (lstat(dst, &st) == 0) {
        if (!confirm_paste) { confirm_paste = 1; set_msg(3, "目标已存在，再次点击「确认粘贴」覆盖"); return; }
        int cnt = 0;
        if (remove_tree(dst, 0, &cnt) != 0) { set_msg(2, "无法覆盖目标"); return; }
    }
    confirm_paste = 0;
    if (clip_mode == 2) {
        if (rename(clip_path, dst) != 0) {
            int cnt = 0;
            if (copy_tree(clip_path, dst, 0, &cnt) != 0) { set_msg(2, "移动失败"); return; }
            int cnt2 = 0;
            if (remove_tree(clip_path, 0, &cnt2) != 0) { set_msg(3, "已复制但无法删除源项目"); clip_mode = 0; load_dir(); return; }
        }
        clip_mode = 0; clip_path[0] = 0;
        set_msg(1, "已移动到当前目录");
    } else {
        int cnt = 0;
        if (copy_tree(clip_path, dst, 0, &cnt) != 0) { set_msg(2, "复制失败"); return; }
        set_msg(1, "已复制到当前目录");
    }
    load_dir();
    snprintf(selected, sizeof(selected), "%s", base);
    snprintf(name_in, sizeof(name_in), "%s", base);
}
static void draw(zui_t *ui) {
    zui_begin_column(ui, 10, 4);
    zui_begin_row(ui, 8);
    zui_text(ui, "文件管理", "heading");
    zui_button_w(ui, "share", "共享目录", "normal", 100);
    zui_button_w(ui, "config", "配置目录", "normal", 100);
    zui_button_w(ui, "up", "上级", "normal", 76);
    zui_button_w(ui, "refresh", "刷新", "primary", 84);
    zui_spacer(ui, 1);
    zui_button_w(ui, "close", "关闭", "normal", 84);
    zui_end(ui);
    zui_begin_row(ui, 8);
    zui_badge(ui, "路径", "info");
    zui_text(ui, cwd, "mono");
    char cb[64]; snprintf(cb, sizeof(cb), "%d 项", ent_count);
    zui_spacer(ui, 1);
    zui_badge(ui, cb, "muted");
    if (clip_mode == 1) zui_badge(ui, "剪贴板：复制", "warning");
    else if (clip_mode == 2) zui_badge(ui, "剪贴板：剪切", "warning");
    zui_end(ui);
    if (msg[0]) zui_alert(ui, msg, msg_kind == 1 ? "success" : msg_kind == 2 ? "error" : msg_kind == 3 ? "warning" : "info");
    zui_begin_row(ui, 12);
    zui_begin_column_w(ui, 8, 0, 560);
    if (preview_mode) {
        zui_begin_row(ui, 8);
        char pt[256]; snprintf(pt, sizeof(pt), "预览：%s", preview_name);
        zui_text(ui, pt, "accent");
        zui_spacer(ui, 1);
        zui_button_w(ui, "back", "返回列表", "primary", 110);
        zui_end(ui);
        zui_textarea(ui, preview_text, 410);
    } else {
        zui_begin_scroll(ui, 420, 0);
        zui_list_begin_sel(ui, "files", selected);
        char szb[64], tb[64];
        for (int i = 0; i < ent_count; i++) {
            char title[240], sub[140];
            snprintf(title, sizeof(title), "%s%s", ents[i].name, ents[i].isdir ? "/" : "");
            if (ents[i].isdir) {
                struct stat st; char full[PATH_MAX];
                snprintf(full, sizeof(full), "%s/%s", cwd, ents[i].name);
                if (stat(full, &st) == 0) fmt_time(st.st_mtime, tb, sizeof(tb)); else snprintf(tb, sizeof(tb), "-");
                snprintf(sub, sizeof(sub), "目录  ·  %s", tb);
            } else {
                fmt_size(szb, sizeof(szb), ents[i].size);
                fmt_time(ents[i].mtime, tb, sizeof(tb));
                snprintf(sub, sizeof(sub), "%s  ·  %s", szb, tb);
            }
            zui_list_item(ui, ents[i].name, title, sub);
        }
        zui_list_end(ui);
        zui_end(ui);
    }
    zui_end(ui);
    /* right panel */
    zui_begin_card(ui, 8, 12);
    zui_text(ui, "选中项", "accent");
    char meta_name[192] = "-", meta_type[32] = "-", meta_size[64] = "-", meta_time[64] = "-";
    if (selected[0]) {
        char full[PATH_MAX]; struct stat st;
        snprintf(full, sizeof(full), "%s/%s", cwd, selected);
        if (lstat(full, &st) == 0) {
            snprintf(meta_name, sizeof(meta_name), "%s", selected);
            if (S_ISDIR(st.st_mode)) snprintf(meta_type, sizeof(meta_type), "目录");
            else if (S_ISREG(st.st_mode)) snprintf(meta_type, sizeof(meta_type), "文件");
            else if (S_ISLNK(st.st_mode)) snprintf(meta_type, sizeof(meta_type), "符号链接");
            else snprintf(meta_type, sizeof(meta_type), "其他");
            fmt_size(meta_size, sizeof(meta_size), (long long)st.st_size);
            fmt_time(st.st_mtime, meta_time, sizeof(meta_time));
        }
    }
    zui_kv_begin(ui);
    zui_kv_item(ui, "名称", meta_name);
    zui_kv_item(ui, "类型", meta_type);
    zui_kv_item(ui, "大小", meta_size);
    zui_kv_item(ui, "修改时间", meta_time);
    zui_end(ui);
    zui_input(ui, "name", "名称（新建 / 重命名）", name_in, "输入名称");
    zui_begin_row(ui, 8);
    zui_button_w(ui, "open", "打开", "primary", 128);
    zui_button_w(ui, "copy", "复制", "normal", 128);
    zui_end(ui);
    zui_begin_row(ui, 8);
    zui_button_w(ui, "cut", "剪切", "normal", 128);
    zui_button_w(ui, "paste", confirm_paste ? "确认粘贴" : "粘贴", confirm_paste ? "danger" : "normal", 128);
    zui_end(ui);
    zui_begin_row(ui, 8);
    zui_button_w(ui, "rename", "重命名", "normal", 128);
    zui_button_w(ui, "delete", confirm_delete && strcmp(confirm_target, selected) == 0 ? "确认删除" : "删除", "danger", 128);
    zui_end(ui);
    zui_begin_row(ui, 8);
    zui_button_w(ui, "newfile", "新建文件", "normal", 128);
    zui_button_w(ui, "newdir", "新建文件夹", "normal", 128);
    zui_end(ui);
    zui_text(ui, "点击列表选中项目；目录点击「打开」进入，文本文件可预览。删除/覆盖需二次确认。", "caption");
    zui_end(ui);
    zui_end(ui);
    zui_end(ui);
}
int main(void) {
    zui_t *ui = zui_new("文件管理");
    if (!ui) return 1;
    load_dir();
    draw(ui); zui_render(ui);
    zui_event_t ev;
    while (zui_wait_event(ui, &ev, 1000) >= 0) {
        if (zui_is_event(&ev, "close", "click")) break;
        msg[0] = 0; msg_kind = 0;
        if (zui_is_event(&ev, "share", "click")) { snprintf(cwd, sizeof(cwd), ROOT "/share"); selected[0] = 0; name_in[0] = 0; preview_mode = 0; load_dir(); }
        else if (zui_is_event(&ev, "config", "click")) { snprintf(cwd, sizeof(cwd), ROOT "/config"); selected[0] = 0; name_in[0] = 0; preview_mode = 0; load_dir(); }
        else if (zui_is_event(&ev, "up", "click")) go_up();
        else if (zui_is_event(&ev, "refresh", "click")) { preview_mode = 0; load_dir(); set_msg(0, "已刷新"); }
        else if (zui_is_event(&ev, "back", "click")) preview_mode = 0;
        else if (zui_is_event(&ev, "open", "click")) open_selected();
        else if (zui_is_event(&ev, "copy", "click")) do_copy(0);
        else if (zui_is_event(&ev, "cut", "click")) do_copy(1);
        else if (zui_is_event(&ev, "paste", "click")) do_paste();
        else if (zui_is_event(&ev, "rename", "click")) do_rename();
        else if (zui_is_event(&ev, "delete", "click")) do_delete();
        else if (zui_is_event(&ev, "newfile", "click")) do_create(0);
        else if (zui_is_event(&ev, "newdir", "click")) do_create(1);
        else if (zui_is_event(&ev, "name", "change")) { snprintf(name_in, sizeof(name_in), "%s", ev.value); confirm_delete = 0; }
        else if (!strcmp(ev.event, "click") && ev.target[0]) select_item(ev.target);
        draw(ui); zui_render(ui);
    }
    zui_free(ui);
    return 0;
}
