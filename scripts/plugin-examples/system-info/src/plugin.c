#include "zvmm_ui.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/utsname.h>
#include <sys/sysinfo.h>
#include <sys/statvfs.h>

static char ver[64], slot[32], hostname_s[128], kernel_s[160], load_s[96], uptime_s[64];
static char mem_used_s[96], mem_free_s[96], disk_used_s[96], disk_free_s[96];
static double mem_pct = 0, disk_pct = 0;
static char vms[6][192];
static int vm_count = 0, vm_running = 0;

static void trim(char *s) {
    size_t n = strlen(s);
    while (n > 0 && (s[n-1] == '\n' || s[n-1] == '\r')) s[--n] = 0;
}
static void read_first(const char *path, char *out, size_t cap) {
    out[0] = 0;
    FILE *f = fopen(path, "rb");
    if (!f) return;
    if (!fgets(out, (int)cap, f)) out[0] = 0;
    fclose(f);
    trim(out);
}
static void fmt_size(char *buf, size_t cap, double mb) {
    if (mb >= 1024.0) snprintf(buf, cap, "%.1f GB", mb / 1024.0);
    else snprintf(buf, cap, "%.0f MB", mb);
}
static void collect(void) {
    read_first("/etc/zvmm/version", ver, sizeof(ver));
    read_first("/etc/zvmm/slot", slot, sizeof(slot));
    if (gethostname(hostname_s, sizeof(hostname_s)) != 0) snprintf(hostname_s, sizeof(hostname_s), "unknown");
    struct utsname u;
    if (uname(&u) == 0) snprintf(kernel_s, sizeof(kernel_s), "%s %s", u.sysname, u.release);
    else snprintf(kernel_s, sizeof(kernel_s), "未知");
    char lb[64];
    read_first("/proc/loadavg", lb, sizeof(lb));
    sscanf(lb, "%31s %31s %31s", load_s, load_s + 32, load_s + 64);
    char line2[96];
    snprintf(line2, sizeof(line2), "%.2f / %.2f / %.2f", atof(load_s), atof(load_s + 32), atof(load_s + 64));
    snprintf(load_s, sizeof(load_s), "%s", line2);
    read_first("/proc/uptime", lb, sizeof(lb));
    double up = atof(lb);
    int days = (int)(up / 86400), hours = ((int)up % 86400) / 3600, mins = ((int)up % 3600) / 60;
    if (days > 0) snprintf(uptime_s, sizeof(uptime_s), "%d 天 %d 小时", days, hours);
    else snprintf(uptime_s, sizeof(uptime_s), "%d 小时 %d 分", hours, mins);
    struct sysinfo si;
    if (sysinfo(&si) == 0) {
        double total = (double)si.totalram * si.mem_unit / 1048576.0;
        double freeb = (double)si.freeram * si.mem_unit / 1048576.0;
        double avail = freeb + (double)si.bufferram * si.mem_unit / 1048576.0;
        if (avail > total) avail = total;
        double used = total - avail;
        mem_pct = total > 0 ? used / total : 0;
        fmt_size(mem_used_s, sizeof(mem_used_s), used);
        fmt_size(mem_free_s, sizeof(mem_free_s), avail);
    }
    struct statvfs vfs;
    if (statvfs("/mnt/appdata", &vfs) == 0 && vfs.f_blocks > 0) {
        double total = (double)vfs.f_blocks * vfs.f_frsize / 1048576.0;
        double avail = (double)vfs.f_bavail * vfs.f_frsize / 1048576.0;
        double used = total > avail ? total - avail : 0;
        disk_pct = total > 0 ? used / total : 0;
        fmt_size(disk_used_s, sizeof(disk_used_s), used);
        fmt_size(disk_free_s, sizeof(disk_free_s), avail);
    } else {
        snprintf(disk_used_s, sizeof(disk_used_s), "未知");
        snprintf(disk_free_s, sizeof(disk_free_s), "未知");
    }
    vm_count = 0; vm_running = 0;
    FILE *p = popen("/usr/bin/zvmmctl --run-dir /run/zvmm list 2>/dev/null", "r");
    if (p) {
        char line[256];
        while (fgets(line, sizeof(line), p) && vm_count < 6) {
            trim(line);
            char st[32] = "", nm[64] = "", mem[32] = "";
            if (sscanf(line, "vm %63s %31s %31s", nm, st, mem) == 3) {
                if (strcmp(st, "running") == 0) vm_running++;
                snprintf(vms[vm_count], sizeof(vms[vm_count]), "%s|%s|%s", nm, st, mem);
                vm_count++;
            }
        }
        pclose(p);
    }
}
static void draw(zui_t *ui) {
    zui_begin_column(ui, 10, 4);
    zui_begin_row(ui, 8);
    zui_text(ui, "系统概览", "heading");
    zui_spacer(ui, 1);
    zui_button_w(ui, "refresh", "刷新", "primary", 96);
    zui_button_w(ui, "close", "关闭", "normal", 88);
    zui_end(ui);
    zui_begin_row(ui, 8);
    char b[64];
    snprintf(b, sizeof(b), "版本 %s", ver[0] ? ver : "?"); zui_badge(ui, b, "info");
    snprintf(b, sizeof(b), "槽位 %s", slot[0] ? slot : "?"); zui_badge(ui, b, "info");
    snprintf(b, sizeof(b), "运行 %s", uptime_s); zui_badge(ui, b, "success");
    snprintf(b, sizeof(b), "VM %d/%d 运行", vm_running, vm_count); zui_badge(ui, b, vm_running ? "success" : "muted");
    zui_end(ui);
    zui_begin_scroll(ui, 470, 10);
    zui_begin_column(ui, 10, 0);
    zui_begin_card(ui, 2, 14);
    zui_text(ui, "主机信息", "accent");
    zui_kv_begin(ui);
    zui_kv_item(ui, "主机名", hostname_s);
    zui_kv_item(ui, "内核", kernel_s);
    zui_kv_item(ui, "负载 (1/5/15)", load_s);
    zui_end(ui);
    zui_end(ui);
    zui_begin_card(ui, 8, 14);
    zui_text(ui, "内存与存储", "accent");
    zui_progress(ui, "内存使用率", mem_pct);
    zui_kv_begin(ui);
    zui_kv_item(ui, "内存已用 / 可用", mem_used_s);
    zui_kv_item(ui, "内存可用", mem_free_s);
    zui_end(ui);
    zui_progress(ui, "数据盘 /mnt/appdata", disk_pct);
    zui_kv_begin(ui);
    zui_kv_item(ui, "数据盘已用", disk_used_s);
    zui_kv_item(ui, "数据盘剩余", disk_free_s);
    zui_end(ui);
    zui_end(ui);
    zui_begin_card(ui, 2, 14);
    zui_text(ui, "虚拟机", "accent");
    if (vm_count == 0) {
        zui_text(ui, "没有虚拟机", "muted");
    } else {
        zui_list_begin(ui, "vms");
        for (int i = 0; i < vm_count; i++) {
            char nm[64] = "", st[32] = "", mem[32] = "";
            sscanf(vms[i], "%63[^|]|%31[^|]|%31s", nm, st, mem);
            const char *st_cn = strcmp(st, "running") == 0 ? "运行中" : (strcmp(st, "stopped") == 0 ? "已停止" : st);
            char sub[96];
            snprintf(sub, sizeof(sub), "%s · %s MB", st_cn, mem);
            zui_list_item(ui, "", nm, sub);
        }
        zui_list_end(ui);
    }
    zui_end(ui);
    zui_end(ui);
    zui_end(ui);
    zui_end(ui);
}
int main(void) {
    zui_t *ui = zui_new("系统信息");
    if (!ui) return 1;
    collect();
    draw(ui); zui_render(ui);
    zui_event_t ev;
    while (zui_wait_event(ui, &ev, 1000) >= 0) {
        if (zui_is_event(&ev, "close", "click")) break;
        if (zui_is_event(&ev, "refresh", "click")) { collect(); draw(ui); zui_render(ui); }
        else if (ev.target[0]) { /* ignore unknown clicks */ }
    }
    zui_free(ui);
    return 0;
}
