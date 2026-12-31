#include "zvmm_ui.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <limits.h>
#include <fcntl.h>
#include <dirent.h>
#include <errno.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <ifaddrs.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/ioctl.h>
#include <net/if.h>

#define MAX_IF 16
#define MAX_VM 24
#define ROOTCFG "/mnt/appdata/config"
typedef struct {
    char name[32], mac[32], state[16], cidr[64], gw[64], mode[16], addr[64], dns[64];
    int wireless;
} Iface;
static Iface ifs[MAX_IF]; static int if_count = 0;
static char primary_if[32] = "";
static int page = 0;
static int sel_if = -1;
static char sel_if_name[32] = "";
static char msg[256]; static int msg_kind = 0;
static int confirm_dhcp = 0, confirm_bridge = 0;
static char in_addr[64], in_gw[64], in_dns[96];
/* bridge config */
static char br_name[64] = "br0", br_addr[64] = "192.168.100.1/24", br_ps[64] = "192.168.100.10", br_pe[64] = "192.168.100.200", br_lease[32] = "86400", br_dns[96] = "223.5.5.5,8.8.8.8", br_uplink[64] = "auto";
static int br_nat = 1;
/* wifi/diag */
typedef struct { char ssid[128]; int sig; char sec[32]; } AP;
static AP aps[40]; static int ap_count = 0, sel_ap = -1;
static char wifi_if[32] = "";
static char wifi_ssid[96] = "", wifi_pass[96] = "";
static char output_buf[12000] = "";
static char diag_buf[8000] = "";

static void set_msg(int kind, const char *m) { msg_kind = kind; snprintf(msg, sizeof(msg), "%s", m ? m : ""); }
static void trim(char *s) { size_t n = strlen(s); while (n > 0 && (s[n-1]=='\n'||s[n-1]=='\r'||s[n-1]==' '||s[n-1]=='\t')) s[--n]=0; }
static int valid_chars(const char *s, const char *allowed) {
    if (!s || !*s) return 0;
    for (; *s; s++) if (!strchr(allowed, *s)) return 0;
    return 1;
}
static int valid_ipv4(const char *s) {
    int part = 0, dots = 0, val = 0;
    for (const char *p = s; *p; p++) {
        if (*p == '.') { if (part == 0) return 0; dots++; part = 0; val = 0; continue; }
        if (*p < '0' || *p > '9') return 0;
        val = val * 10 + (*p - '0');
        if (++part > 3 || val > 255) return 0;
    }
    return part > 0 && dots == 3;
}
static int valid_cidr(const char *s) {
    char ip[64]; snprintf(ip, sizeof(ip), "%s", s);
    char *slash = strchr(ip, '/');
    if (slash) {
        *slash = 0;
        int pfx = atoi(slash + 1);
        if (pfx < 0 || pfx > 32) return 0;
    }
    return valid_ipv4(ip);
}
static int valid_dns_list(const char *s) {
    if (!s || !*s) return 1;
    char tmp[256]; snprintf(tmp, sizeof(tmp), "%s", s);
    char *save = NULL;
    for (char *tok = strtok_r(tmp, ", ", &save); tok; tok = strtok_r(NULL, ", ", &save)) {
        if (!valid_ipv4(tok)) return 0;
    }
    return 1;
}
static int valid_ifname(const char *s) {
    if (!s || !*s || strlen(s) > 15) return 0;
    for (const char *p = s; *p; p++) {
        if (!((*p >= 'a' && *p <= 'z') || (*p >= 'A' && *p <= 'Z') || (*p >= '0' && *p <= '9') || *p == '_' || *p == '-' || *p == '.')) return 0;
    }
    return 1;
}
static int exists(const char *p) { struct stat st; return lstat(p, &st) == 0; }
static void backup_file(const char *path) {
    char src[PATH_MAX], dst[PATH_MAX];
    snprintf(src, sizeof(src), "%s", path);
    snprintf(dst, sizeof(dst), "%s.bak-net", path);
    FILE *in = fopen(src, "rb"); if (!in) return;
    FILE *out = fopen(dst, "wb");
    if (out) { char b[4096]; size_t n; while ((n = fread(b,1,sizeof b,in)) > 0) fwrite(b,1,n,out); fclose(out); }
    fclose(in);
}
static int run_capture(const char *cmd, char *out, size_t cap) {
    if (!out || cap < 2) return -1;
    out[0] = 0;
    FILE *p = popen(cmd, "r");
    if (!p) return -1;
    size_t used = 0; char line[512];
    while (fgets(line, sizeof(line), p) && used + strlen(line) + 2 < cap) {
        used += (size_t)snprintf(out + used, cap - used, "%s", line);
    }
    int rc = pclose(p);
    return rc;
}
static int run_shell(const char *cmd) { int rc = system(cmd); return rc == 0 ? 0 : -1; }
static const char *get_cfg_val(const char *path, const char *want, char *out, size_t cap) {
    out[0] = 0;
    FILE *f = fopen(path, "r"); if (!f) return out;
    char line[512];
    while (fgets(line, sizeof(line), f)) {
        trim(line);
        char *eq = strchr(line, '='); if (!eq) continue;
        *eq = 0; char *k = line, *v = eq + 1;
        if (strcmp(k, want) == 0) { snprintf(out, cap, "%s", v); break; }
    }
    fclose(f);
    return out;
}
static void load_if_config(Iface *ifc) {
    char path[PATH_MAX], key[128], val[128];
    snprintf(ifc->mode, sizeof(ifc->mode), "dhcp");
    ifc->addr[0] = 0; ifc->gw[0] = 0; ifc->dns[0] = 0;
    if (primary_if[0] && strcmp(ifc->name, primary_if) == 0) {
        snprintf(path, sizeof(path), ROOTCFG "/network.conf");
        if (get_cfg_val(path, "mode", val, sizeof(val))[0]) snprintf(ifc->mode, sizeof(ifc->mode), "%s", val);
        if (get_cfg_val(path, "addr", val, sizeof(val))[0]) snprintf(ifc->addr, sizeof(ifc->addr), "%s", val);
        if (get_cfg_val(path, "gw", val, sizeof(val))[0]) snprintf(ifc->gw, sizeof(ifc->gw), "%s", val);
        if (get_cfg_val(path, "dns", val, sizeof(val))[0]) snprintf(ifc->dns, sizeof(ifc->dns), "%s", val);
    }
    snprintf(path, sizeof(path), ROOTCFG "/interfaces.conf");
    snprintf(key, sizeof(key), "if.%s.mode", ifc->name);
    if (get_cfg_val(path, key, val, sizeof(val))[0]) snprintf(ifc->mode, sizeof(ifc->mode), "%s", val);
    snprintf(key, sizeof(key), "if.%s.addr", ifc->name);
    if (get_cfg_val(path, key, val, sizeof(val))[0]) snprintf(ifc->addr, sizeof(ifc->addr), "%s", val);
    snprintf(key, sizeof(key), "if.%s.gw", ifc->name);
    if (get_cfg_val(path, key, val, sizeof(val))[0]) snprintf(ifc->gw, sizeof(ifc->gw), "%s", val);
    snprintf(key, sizeof(key), "if.%s.dns", ifc->name);
    if (get_cfg_val(path, key, val, sizeof(val))[0]) snprintf(ifc->dns, sizeof(ifc->dns), "%s", val);
}
static void enumerate_ifaces(void) {
    if_count = 0;
    char cfg_path[PATH_MAX];
    snprintf(cfg_path, sizeof(cfg_path), ROOTCFG "/network.conf");
    if (!get_cfg_val(cfg_path, "iface", primary_if, sizeof(primary_if))[0]) primary_if[0] = 0;
    /* default gateway iface from /proc/net/route */
    char def_gw_if[32] = ""; char def_gw[64] = "";
    FILE *rf = fopen("/proc/net/route", "r");
    if (rf) {
        char line[512];
        fgets(line, sizeof(line), rf);
        while (fgets(line, sizeof(line), rf)) {
            char iface[32], dest[32], gw[32]; unsigned flags;
            if (sscanf(line, "%31s %31s %31s %x", iface, dest, gw, &flags) == 4 && strcmp(dest, "00000000") == 0) {
                snprintf(def_gw_if, sizeof(def_gw_if), "%s", iface);
                unsigned int g = (unsigned int)strtoul(gw, NULL, 16);
                snprintf(def_gw, sizeof(def_gw), "%u.%u.%u.%u", g & 255, (g >> 8) & 255, (g >> 16) & 255, (g >> 24) & 255);
                break;
            }
        }
        fclose(rf);
    }
    DIR *d = opendir("/sys/class/net");
    if (!d) return;
    struct dirent *de;
    while ((de = readdir(d)) && if_count < MAX_IF) {
        if (de->d_name[0] == '.') continue;
        if (strcmp(de->d_name, "lo") == 0) continue;
        if (!valid_ifname(de->d_name)) continue;
        Iface *ifc = &ifs[if_count];
        memset(ifc, 0, sizeof(*ifc));
        snprintf(ifc->name, sizeof(ifc->name), "%s", de->d_name);
        char path[PATH_MAX], val[128];
        snprintf(path, sizeof(path), "/sys/class/net/%s/address", de->d_name);
        if (get_cfg_val(path, "noeq", val, sizeof(val))[0]) {}
        FILE *f = fopen(path, "r"); if (f) { if (fgets(val, sizeof(val), f)) { trim(val); snprintf(ifc->mac, sizeof(ifc->mac), "%s", val); } fclose(f); }
        snprintf(path, sizeof(path), "/sys/class/net/%s/operstate", de->d_name);
        f = fopen(path, "r"); if (f) { if (fgets(val, sizeof(val), f)) { trim(val); snprintf(ifc->state, sizeof(ifc->state), "%s", val); } fclose(f); }
        if (ifc->state[0] == 0) snprintf(ifc->state, sizeof(ifc->state), "unknown");
        snprintf(path, sizeof(path), "/sys/class/net/%s/wireless", de->d_name);
        ifc->wireless = exists(path) || exists("/sys/class/net") ? (access(path, F_OK) == 0) : 0;
        snprintf(path, sizeof(path), "/sys/class/net/%s/phy80211", de->d_name);
        if (access(path, F_OK) == 0) ifc->wireless = 1;
        load_if_config(ifc);
        if (def_gw_if[0] && strcmp(ifc->name, def_gw_if) == 0 && def_gw[0]) snprintf(ifc->gw, sizeof(ifc->gw), "%s", def_gw);
        if_count++;
    }
    closedir(d);
    struct ifaddrs *ifap = NULL;
    if (getifaddrs(&ifap) == 0) {
        for (struct ifaddrs *ifa = ifap; ifa; ifa = ifa->ifa_next) {
            if (!ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_INET) continue;
            for (int i = 0; i < if_count; i++) {
                if (strcmp(ifs[i].name, ifa->ifa_name) != 0) continue;
                char buf[INET_ADDRSTRLEN] = "";
                struct sockaddr_in *sa = (struct sockaddr_in *)ifa->ifa_addr;
                inet_ntop(AF_INET, &sa->sin_addr, buf, sizeof(buf));
                int pfx = 0;
                if (ifa->ifa_netmask) {
                    uint32_t m = ntohl(((struct sockaddr_in *)ifa->ifa_netmask)->sin_addr.s_addr);
                    while (m & 0x80000000U) { pfx++; m <<= 1; }
                }
                snprintf(ifs[i].cidr, sizeof(ifs[i].cidr), "%s/%d", buf, pfx);
                break;
            }
        }
        freeifaddrs(ifap);
    }
    if (sel_if_name[0]) {
        sel_if = -1;
        for (int i = 0; i < if_count; i++) if (strcmp(ifs[i].name, sel_if_name) == 0) { sel_if = i; break; }
    }
    if (sel_if < 0 && if_count > 0) { sel_if = 0; snprintf(sel_if_name, sizeof(sel_if_name), "%s", ifs[0].name); }
}
static void load_selected_if_fields(void) {
    if (sel_if < 0 || sel_if >= if_count) return;
    snprintf(in_addr, sizeof(in_addr), "%s", ifs[sel_if].addr);
    snprintf(in_gw, sizeof(in_gw), "%s", ifs[sel_if].gw);
    snprintf(in_dns, sizeof(in_dns), "%s", ifs[sel_if].dns);
}
static void write_if_configs(void) {
    backup_file(ROOTCFG "/network.conf");
    backup_file(ROOTCFG "/interfaces.conf");
    char tmp[PATH_MAX]; snprintf(tmp, sizeof(tmp), ROOTCFG "/interfaces.conf.tmp");
    FILE *f = fopen(tmp, "w");
    if (f) {
        for (int i = 0; i < if_count; i++) {
            fprintf(f, "if.%s.mode=%s\n", ifs[i].name, ifs[i].mode);
            fprintf(f, "if.%s.addr=%s\n", ifs[i].name, ifs[i].addr);
            fprintf(f, "if.%s.gw=%s\n", ifs[i].name, ifs[i].gw);
            fprintf(f, "if.%s.dns=%s\n", ifs[i].name, ifs[i].dns);
        }
        fclose(f);
        rename(tmp, ROOTCFG "/interfaces.conf");
    }
    if (sel_if >= 0 && sel_if < if_count && primary_if[0] && strcmp(ifs[sel_if].name, primary_if) == 0) {
        char ptmp[PATH_MAX]; snprintf(ptmp, sizeof(ptmp), ROOTCFG "/network.conf.tmp");
        FILE *pf = fopen(ptmp, "w");
        if (pf) {
            fprintf(pf, "mode=%s\niface=%s\naddr=%s\ngw=%s\ndns=%s\n", ifs[sel_if].mode, ifs[sel_if].name, ifs[sel_if].addr, ifs[sel_if].gw, ifs[sel_if].dns);
            fclose(pf);
            rename(ptmp, ROOTCFG "/network.conf");
        }
    }
}
static void apply_static(void) {
    if (sel_if < 0 || sel_if >= if_count) { set_msg(2, "未选择网卡"); return; }
    if (!valid_cidr(in_addr)) { set_msg(2, "IPv4/CIDR 格式无效"); return; }
    if (in_gw[0] && !valid_ipv4(in_gw)) { set_msg(2, "网关格式无效"); return; }
    if (!valid_dns_list(in_dns)) { set_msg(2, "DNS 格式无效（逗号分隔 IPv4）"); return; }
    Iface *ifc = &ifs[sel_if];
    snprintf(ifc->mode, sizeof(ifc->mode), "static");
    snprintf(ifc->addr, sizeof(ifc->addr), "%s", in_addr);
    snprintf(ifc->gw, sizeof(ifc->gw), "%s", in_gw);
    snprintf(ifc->dns, sizeof(ifc->dns), "%s", in_dns);
    write_if_configs();
    char cmd[1024];
    int primary = primary_if[0] && strcmp(ifc->name, primary_if) == 0;
    if (primary && in_gw[0]) {
        char dns1[64] = ""; sscanf(in_dns, "%63[^, ]", dns1);
        snprintf(cmd, sizeof(cmd), "/bin/busybox ip link set '%s' up; /bin/busybox ip addr flush dev '%s'; /bin/busybox ip addr add '%s' dev '%s'; /bin/busybox ip link set '%s' up; /bin/busybox ip route replace default via '%s' dev '%s'; mkdir -p /run; printf 'nameserver %s\\n' > /run/resolv.conf", ifc->name, ifc->name, in_addr, ifc->name, ifc->name, in_gw, ifc->name, dns1[0] ? dns1 : "223.5.5.5");
    } else {
        snprintf(cmd, sizeof(cmd), "/bin/busybox ip link set '%s' up; /bin/busybox ip addr flush dev '%s'; /bin/busybox ip addr add '%s' dev '%s'; /bin/busybox ip link set '%s' up", ifc->name, ifc->name, in_addr, ifc->name, ifc->name);
    }
    if (run_shell(cmd) != 0) set_msg(2, "应用静态配置失败（请检查地址/网关）");
    else set_msg(1, primary ? "静态网络已应用（含默认路由/DNS）" : "静态地址已应用到非主网卡（未改默认路由）");
    confirm_dhcp = 0;
    enumerate_ifaces(); load_selected_if_fields();
}
static void apply_dhcp(void) {
    if (sel_if < 0 || sel_if >= if_count) { set_msg(2, "未选择网卡"); return; }
    if (!confirm_dhcp) { confirm_dhcp = 1; set_msg(3, "再次点击「确认切换到 DHCP」执行"); return; }
    Iface *ifc = &ifs[sel_if];
    snprintf(ifc->mode, sizeof(ifc->mode), "dhcp");
    ifc->addr[0] = 0; ifc->gw[0] = 0;
    write_if_configs();
    char cmd[512];
    snprintf(cmd, sizeof(cmd), "/bin/busybox ip link set '%s' up; /bin/busybox ip addr flush dev '%s'; /bin/busybox ip link set '%s' up; ( /bin/busybox udhcpc -i '%s' -n -q -t 6 -T 1 -s /etc/udhcpc/default.script >/run/zvmm-net-plugin.log 2>&1 & )", ifc->name, ifc->name, ifc->name, ifc->name);
    if (run_shell(cmd) != 0) set_msg(2, "DHCP 命令执行失败");
    else set_msg(1, "已切换为 DHCP，稍后点击刷新查看地址");
    confirm_dhcp = 0;
    enumerate_ifaces(); load_selected_if_fields();
}
static void load_bridge(void) {
    char path[PATH_MAX], v[128];
    snprintf(path, sizeof(path), ROOTCFG "/bridge.conf");
    if (get_cfg_val(path, "name", v, sizeof(v))[0]) snprintf(br_name, sizeof(br_name), "%s", v);
    if (get_cfg_val(path, "addr", v, sizeof(v))[0]) snprintf(br_addr, sizeof(br_addr), "%s", v);
    if (get_cfg_val(path, "pool_start", v, sizeof(v))[0]) snprintf(br_ps, sizeof(br_ps), "%s", v);
    if (get_cfg_val(path, "pool_end", v, sizeof(v))[0]) snprintf(br_pe, sizeof(br_pe), "%s", v);
    if (get_cfg_val(path, "lease", v, sizeof(v))[0]) snprintf(br_lease, sizeof(br_lease), "%s", v);
    if (get_cfg_val(path, "dns", v, sizeof(v))[0]) snprintf(br_dns, sizeof(br_dns), "%s", v);
    if (get_cfg_val(path, "uplink", v, sizeof(v))[0]) snprintf(br_uplink, sizeof(br_uplink), "%s", v);
    if (get_cfg_val(path, "nat", v, sizeof(v))[0]) br_nat = atoi(v) != 0;
}
static void apply_bridge(void) {
    if (!valid_ifname(br_name)) { set_msg(2, "网桥名称非法"); return; }
    if (!valid_cidr(br_addr) || !valid_ipv4(br_ps) || !valid_ipv4(br_pe)) { set_msg(2, "网桥地址/地址池格式无效"); return; }
    if (!valid_dns_list(br_dns)) { set_msg(2, "DNS 格式无效"); return; }
    int lease = atoi(br_lease); if (lease < 600 || lease > 604800) { set_msg(2, "租期应为 600-604800 秒"); return; }
    if (strcmp(br_uplink, "auto") != 0 && strcmp(br_uplink, "none") != 0 && !valid_ifname(br_uplink)) { set_msg(2, "上行接口非法"); return; }
    if (!confirm_bridge) { confirm_bridge = 1; set_msg(3, "虚拟网络变更可能影响 VM 网络，再次点击「确认应用」"); return; }
    confirm_bridge = 0;
    backup_file(ROOTCFG "/bridge.conf");
    char tmp[PATH_MAX]; snprintf(tmp, sizeof(tmp), ROOTCFG "/bridge.conf.tmp");
    FILE *f = fopen(tmp, "w");
    if (!f) { set_msg(2, "无法写入 bridge.conf"); return; }
    fprintf(f, "name=%s\naddr=%s\npool_start=%s\npool_end=%s\nlease=%d\ndns=%s\nnat=%d\nuplink=%s\n", br_name, br_addr, br_ps, br_pe, lease, br_dns, br_nat ? 1 : 0, br_uplink);
    fclose(f); rename(tmp, ROOTCFG "/bridge.conf");
    char cmd[512];
    snprintf(cmd, sizeof(cmd), "/usr/sbin/zvmm-bridge-up '%s' > /run/zvmm-bridge-last.log 2>&1", br_name);
    if (run_shell(cmd) != 0) { set_msg(2, "应用虚拟网络失败，请查看 /run/zvmm-bridge-last.log"); return; }
    /* update zvmm.toml system bridge */
    char toml[PATH_MAX]; snprintf(toml, sizeof(toml), ROOTCFG "/zvmm.toml");
    FILE *tf = fopen(toml, "rb");
    char *buf = malloc(131072);
    if (tf && buf) {
        size_t n = fread(buf, 1, 131071, tf); buf[n] = 0; fclose(tf);
        char out[131072]; size_t o = 0; int in_sys = 0, done = 0;
        char *p = buf;
        while (*p && o + 256 < sizeof(out)) {
            char *nl = strchr(p, '\n'); size_t len = nl ? (size_t)(nl - p) : strlen(p);
            char line[512]; if (len >= sizeof(line)) len = sizeof(line) - 1;
            memcpy(line, p, len); line[len] = 0; trim(line);
            if (line[0] == '[') {
                if (in_sys && !done) { o += (size_t)snprintf(out + o, sizeof(out) - o, "bridge = \"%s\"\n", br_name); done = 1; }
                in_sys = strcmp(line, "[system]") == 0;
            } else if (in_sys && strncmp(line, "bridge", 6) == 0) {
                done = 1; p = nl ? nl + 1 : p + len; continue;
            }
            if (o + len + 2 < sizeof(out)) { memcpy(out + o, p, len); o += len; out[o++] = '\n'; }
            p = nl ? nl + 1 : p + len;
        }
        if (in_sys && !done && o + 64 < sizeof(out)) o += (size_t)snprintf(out + o, sizeof(out) - o, "bridge = \"%s\"\n", br_name);
        backup_file(toml);
        tf = fopen(toml, "wb"); if (tf) { fwrite(out, 1, o, tf); fclose(tf); }
    }
    free(buf);
    (void)run_shell("/usr/bin/zvmmctl --run-dir /run/zvmm reload >/dev/null 2>&1");
    set_msg(1, "虚拟网络配置已应用并重载 VMM");
    enumerate_ifaces();
}
static int cmp_ap(const void *a, const void *b) {
    return ((const AP *)b)->sig - ((const AP *)a)->sig;
}
static void do_wifi_scan(void) {
    if (!wifi_if[0]) { set_msg(3, "未检测到无线网卡"); return; }
    char cmd[256];
    snprintf(cmd, sizeof(cmd), "/bin/busybox ip link set dev '%s' up 2>/dev/null; /usr/sbin/rfkill unblock wifi 2>/dev/null; /usr/sbin/iw dev '%s' scan 2>&1", wifi_if, wifi_if);
    static char raw[65536];
    run_capture(cmd, raw, sizeof(raw));
    ap_count = 0; sel_ap = -1;
    char *p = raw;
    int cur = -1;
    while (*p && ap_count < 40) {
        char *nl = strchr(p, '\n'); size_t len = nl ? (size_t)(nl - p) : strlen(p);
        char line[1024]; if (len >= sizeof(line)) len = sizeof(line) - 1;
        memcpy(line, p, len); line[len] = 0;
        if (strncmp(line, "BSS ", 4) == 0) {
            cur = -1;
        } else if (strstr(line, "SSID:")) {
            char *q = strstr(line, "SSID:") + 5;
            while (*q == ' ' || *q == '\t') q++;
            size_t ql = strlen(q); while (ql > 0 && (q[ql-1]=='\r'||q[ql-1]=='\n'||q[ql-1]==' ')) q[--ql]=0;
            if (ql > 0 && ap_count < 40) {
                int dup = 0;
                for (int i = 0; i < ap_count; i++) if (strcmp(aps[i].ssid, q) == 0) { dup = 1; cur = i; break; }
                if (!dup) {
                    cur = ap_count++;
                    memset(&aps[cur], 0, sizeof(aps[cur]));
                    snprintf(aps[cur].ssid, sizeof(aps[cur].ssid), "%s", q);
                    aps[cur].sig = -999;
                    snprintf(aps[cur].sec, sizeof(aps[cur].sec), "开放");
                }
            }
        } else if (cur >= 0 && strstr(line, "signal:")) {
            char *q = strstr(line, "signal:") + 7;
            while (*q == ' ' || *q == '\t') q++;
            aps[cur].sig = atoi(q);
        } else if (cur >= 0 && (strstr(line, "RSN:") || strstr(line, "WPA:"))) {
            snprintf(aps[cur].sec, sizeof(aps[cur].sec), "加密");
        }
        if (!nl) break;
        p = nl + 1;
    }
    if (ap_count > 1) qsort(aps, (size_t)ap_count, sizeof(AP), cmp_ap);
    if (ap_count == 0) set_msg(3, "未扫描到 Wi-Fi 网络（请检查无线网卡/扫描权限）");
    else set_msg(0, "扫描完成，点击网络可填入 SSID");
}
static void do_wifi_connect(void) {
    if (!wifi_if[0]) { set_msg(3, "未检测到无线网卡"); return; }
    if (!wifi_ssid[0] || strlen(wifi_ssid) > 32 || strpbrk(wifi_ssid, "\r\n")) { set_msg(2, "SSID 非法"); return; }
    size_t pl = strlen(wifi_pass);
    if (pl > 0 && (pl < 8 || pl > 63 || strpbrk(wifi_pass, "\r\n"))) { set_msg(2, "Wi-Fi 密码长度应为 8-63（开放网络留空）"); return; }
    char cfg[PATH_MAX]; snprintf(cfg, sizeof(cfg), ROOTCFG "/wpa_supplicant-%s.conf", wifi_if);
    FILE *f = fopen(cfg, "w");
    if (!f) { set_msg(2, "无法写入 Wi-Fi 配置"); return; }
    fprintf(f, "ctrl_interface=/run/wpa_supplicant\nupdate_config=1\ncountry=CN\nnetwork={\n    ssid=\"%s\"\n", wifi_ssid);
    if (pl > 0) fprintf(f, "    psk=\"%s\"\n}\n", wifi_pass);
    else fprintf(f, "    key_mgmt=NONE\n}\n");
    fclose(f); chmod(cfg, 0600);
    char cmd[1024];
    snprintf(cmd, sizeof(cmd), "P=/run/wpa_supplicant-%s.pid; [ -f \"$P\" ] && /bin/busybox kill $(/bin/busybox cat \"$P\") 2>/dev/null; /bin/busybox rm -f \"$P\"; ( /usr/sbin/wpa_supplicant -B -i '%s' -c '%s' -P \"$P\"; sleep 1; /bin/busybox ip link set dev '%s' up; /bin/busybox udhcpc -i '%s' -n -q -t 8 -T 1 -s /etc/udhcpc/default.script ) > /run/zvmm-wifi-last.log 2>&1", wifi_if, wifi_if, cfg, wifi_if, wifi_if);
    if (run_shell(cmd) != 0) set_msg(2, "Wi-Fi 连接命令失败，请查看日志");
    else set_msg(1, "Wi-Fi 已连接并启动 DHCP");
    enumerate_ifaces();
}
static void do_wifi_disconnect(void) {
    if (!wifi_if[0]) return;
    char cmd[512];
    snprintf(cmd, sizeof(cmd), "P=/run/wpa_supplicant-%s.pid; [ -f \"$P\" ] && /bin/busybox kill $(/bin/busybox cat \"$P\") 2>/dev/null; /bin/busybox rm -f \"$P\"; /bin/busybox ip addr flush dev '%s' 2>/dev/null; true", wifi_if, wifi_if);
    run_shell(cmd);
    set_msg(1, "已断开 Wi-Fi");
    enumerate_ifaces();
}
static void do_diag(void) {
    char cmd[512];
    snprintf(cmd, sizeof(cmd), "echo '== IPv4 =='; /bin/busybox ip -4 addr show 2>&1; echo; echo '== 路由 =='; /bin/busybox ip route show 2>&1; echo; echo '== DNS =='; /bin/busybox cat /run/resolv.conf 2>/dev/null; echo; echo '== 网关连通 =='; GW=$(/bin/busybox ip route show default 2>/dev/null | /bin/busybox awk '{print $3; exit}'); if [ -n \"$GW\" ]; then /bin/busybox ping -c 1 -W 2 \"$GW\" 2>&1; else echo '无默认网关'; fi");
    run_capture(cmd, diag_buf, sizeof(diag_buf));
    set_msg(0, "网络诊断完成");
}
static const char *wifi_list_ifaces(void) {
    wifi_if[0] = 0;
    for (int i = 0; i < if_count; i++) if (ifs[i].wireless) { snprintf(wifi_if, sizeof(wifi_if), "%s", ifs[i].name); break; }
    return wifi_if;
}
static void draw_tabs(zui_t *ui) {
    const char *labels[4] = {"主机网卡", "虚拟网络", "Wi-Fi", "诊断"};
    const char *ids[4] = {"tab0", "tab1", "tab2", "tab3"};
    zui_begin_row(ui, 6);
    for (int i = 0; i < 4; i++) zui_button_w(ui, ids[i], labels[i], i == page ? "primary" : "normal", 112);
    zui_spacer(ui, 1);
    zui_button_w(ui, "refresh", "刷新", "normal", 76);
    zui_button_w(ui, "close", "关闭", "normal", 76);
    zui_end(ui);
}
static void draw_host(zui_t *ui) {
    zui_begin_row(ui, 12);
    zui_begin_column_w(ui, 8, 0, 280);
    zui_text(ui, "主机网卡", "accent");
    zui_begin_scroll(ui, 420, 0);
    zui_list_begin_sel(ui, "ifaces", sel_if >= 0 ? ifs[sel_if].name : "");
    for (int i = 0; i < if_count; i++) {
        char sub[128];
        snprintf(sub, sizeof(sub), "%s · %s%s", ifs[i].state[0] ? ifs[i].state : "?", ifs[i].wireless ? "无线" : "有线", ifs[i].cidr[0] ? "" : " · 无IPv4");
        zui_list_item(ui, ifs[i].name, ifs[i].name, sub);
    }
    zui_list_end(ui);
    zui_end(ui);
    zui_end(ui);
    zui_begin_card(ui, 8, 12);
    if (sel_if >= 0 && sel_if < if_count) {
        Iface *ifc = &ifs[sel_if];
        char t[160]; snprintf(t, sizeof(t), "网卡详情：%s", ifc->name);
        zui_text(ui, t, "accent");
        zui_kv_begin(ui);
        zui_kv_item(ui, "类型", ifc->wireless ? "无线" : "有线");
        zui_kv_item(ui, "链路状态", ifc->state);
        zui_kv_item(ui, "MAC", ifc->mac[0] ? ifc->mac : "-");
        zui_kv_item(ui, "IPv4", ifc->cidr[0] ? ifc->cidr : "未配置");
        zui_kv_item(ui, "当前配置模式", ifc->mode);
        zui_kv_item(ui, "主上行", (primary_if[0] && strcmp(ifc->name, primary_if) == 0) ? "是" : "否");
        zui_end(ui);
        zui_input(ui, "if_addr", "IPv4 / CIDR（如 192.168.10.2/24）", in_addr, "留空表示不使用静态地址");
        zui_input(ui, "if_gw", "默认网关", in_gw, "如 192.168.10.1");
        zui_input(ui, "if_dns", "DNS（逗号分隔）", in_dns, "如 223.5.5.5,8.8.8.8");
        zui_begin_row(ui, 8);
        zui_button_w(ui, "apply_if", "应用静态", "primary", 132);
        zui_button_w(ui, "dhcp_if", confirm_dhcp ? "确认切换 DHCP" : "切换到 DHCP", confirm_dhcp ? "danger" : "normal", 156);
        zui_end(ui);
        zui_text(ui, "提示：输入框按 Enter 生效；主上行会更新默认路由/DNS，非主网卡仅配置地址；修改后可用「刷新」确认结果。", "caption");
    } else {
        zui_text(ui, "未检测到主机网卡", "muted");
    }
    zui_end(ui);
    zui_end(ui);
}
static void draw_bridge(zui_t *ui) {
    zui_begin_scroll(ui, 580, 10);
    zui_begin_column(ui, 10, 0);
    zui_begin_card(ui, 8, 14);
    zui_text(ui, "虚拟网络（桥接 / DHCP / NAT）", "accent");
    zui_input(ui, "br_name", "网桥名称", br_name, "br0");
    zui_input(ui, "br_addr", "网桥地址（IP/前缀）", br_addr, "192.168.100.1/24");
    zui_begin_row(ui, 8);
    zui_input(ui, "br_ps", "DHCP 起始地址", br_ps, "192.168.100.10");
    zui_input(ui, "br_pe", "DHCP 结束地址", br_pe, "192.168.100.200");
    zui_end(ui);
    zui_begin_row(ui, 8);
    zui_input(ui, "br_lease", "租期（秒）", br_lease, "86400");
    zui_input(ui, "br_dns", "下发 DNS（逗号分隔）", br_dns, "223.5.5.5,8.8.8.8");
    zui_end(ui);
    zui_begin_row(ui, 8);
    zui_input(ui, "br_uplink", "NAT 上行接口（auto/none/网卡名）", br_uplink, "auto");
    zui_checkbox(ui, "br_nat", "启用 NAT", br_nat);
    zui_end(ui);
    zui_begin_row(ui, 8);
    zui_button_w(ui, "apply_bridge", confirm_bridge ? "确认应用虚拟网络" : "应用虚拟网络", confirm_bridge ? "danger" : "primary", 180);
    zui_button_w(ui, "refresh", "刷新配置", "normal", 120);
    zui_end(ui);
    zui_text(ui, "配置保存到 /mnt/appdata/config/bridge.conf 并调用 zvmm-bridge-up，同时更新 zvmm.toml 的 bridge 后重载 VMM。变更会影响使用 tap 网络的虚拟机。", "caption");
    zui_end(ui);
    /* current bridge/ports summary */
    char cur[4000] = "";
    run_capture("/bin/busybox ip -4 addr show 2>/dev/null | /bin/busybox grep -E '^[0-9]+:|inet ' | /bin/busybox head -20; echo '--- 桥接端口 ---'; ls /sys/class/net/*/brport 2>/dev/null | /bin/busybox sed 's,.*/net/\\([^/]*\\)/brport,\\1,'", cur, sizeof(cur));
    zui_begin_card(ui, 4, 12);
    zui_text(ui, "当前虚拟网络状态", "accent");
    zui_text(ui, cur[0] ? cur : "无网络信息", "mono");
    zui_end(ui);
    zui_end(ui);
    zui_end(ui);
}
static void draw_wifi(zui_t *ui) {
    zui_begin_column(ui, 10, 0);
    zui_begin_card(ui, 8, 12);
    zui_text(ui, "Wi-Fi 管理", "accent");
    const char *wi = wifi_list_ifaces();
    char hb[160];
    if (wi && wi[0]) snprintf(hb, sizeof(hb), "无线网卡：%s", wi);
    else snprintf(hb, sizeof(hb), "未检测到无线网卡（可先刷新主机网卡）");
    zui_text(ui, hb, wi && wi[0] ? "success" : "muted");
    zui_input(ui, "wifi_ssid", "SSID", wifi_ssid, "点击下方扫描结果选择，或手动输入");
    zui_input(ui, "wifi_pass", "密码（开放网络留空）", wifi_pass, "8-63 位密码");
    zui_begin_row(ui, 8);
    zui_button_w(ui, "wifi_scan", "扫描 Wi-Fi", "normal", 120);
    zui_button_w(ui, "wifi_connect", "连接", "primary", 96);
    zui_button_w(ui, "wifi_disconnect", "断开", "normal", 96);
    zui_button_w(ui, "wifi_status", "状态", "normal", 96);
    zui_end(ui);
    zui_text(ui, "扫描结果（一行一个网络，点击选择并填入 SSID）", "accent");
    zui_begin_scroll(ui, 220, 0);
    char selid[16] = "";
    if (sel_ap >= 0) snprintf(selid, sizeof(selid), "ap%d", sel_ap);
    zui_list_begin_sel(ui, "wifi_aps", selid);
    for (int i = 0; i < ap_count; i++) {
        char id[16], sub[96];
        snprintf(id, sizeof(id), "ap%d", i);
        snprintf(sub, sizeof(sub), "%d dBm · %s", aps[i].sig, aps[i].sec);
        zui_list_item(ui, id, aps[i].ssid, sub);
    }
    zui_list_end(ui);
    zui_end(ui);
    if (ap_count == 0) zui_text(ui, "尚未扫描或没有发现网络", "muted");
    zui_end(ui);
    zui_begin_card(ui, 6, 12);
    zui_text(ui, "Wi-Fi 连接状态", "accent");
    zui_textarea(ui, output_buf[0] ? output_buf : "点击「状态」查看当前 Wi-Fi 连接信息。", 150);
    zui_end(ui);
    zui_end(ui);
}

static void draw_diag(zui_t *ui) {
    zui_begin_column(ui, 10, 0);
    zui_begin_card(ui, 8, 12);
    zui_text(ui, "网络诊断", "accent");
    zui_text(ui, "检查 IPv4、默认路由、DNS 解析配置和网关连通性。", "caption");
    zui_begin_row(ui, 8);
    zui_button_w(ui, "diag", "开始诊断", "primary", 132);
    zui_button_w(ui, "refresh", "刷新", "normal", 100);
    zui_end(ui);
    zui_textarea(ui, diag_buf[0] ? diag_buf : "点击「开始诊断」查看结果。", 480);
    zui_end(ui);
    zui_end(ui);
}

static void draw(zui_t *ui) {
    zui_begin_column(ui, 10, 4);
    draw_tabs(ui);
    if (msg[0]) zui_alert(ui, msg, msg_kind == 1 ? "success" : msg_kind == 2 ? "error" : msg_kind == 3 ? "warning" : "info");
    if (page == 0) draw_host(ui);
    else if (page == 1) draw_bridge(ui);
    else if (page == 2) draw_wifi(ui);
    else draw_diag(ui);
    zui_end(ui);
}
int main(void) {
    zui_t *ui = zui_new("网络管理");
    if (!ui) return 1;
    enumerate_ifaces();
    load_selected_if_fields();
    load_bridge();
    draw(ui); zui_render(ui);
    zui_event_t ev;
    while (zui_wait_event(ui, &ev, 1000) >= 0) {
        if (zui_is_event(&ev, "close", "click")) break;
        msg[0] = 0; msg_kind = 0;
        if (zui_is_event(&ev, "tab0", "click")) { page = 0; confirm_dhcp = 0; enumerate_ifaces(); load_selected_if_fields(); }
        else if (zui_is_event(&ev, "tab1", "click")) { page = 1; confirm_bridge = 0; load_bridge(); }
        else if (zui_is_event(&ev, "tab2", "click")) { page = 2; enumerate_ifaces(); }
        else if (zui_is_event(&ev, "tab3", "click")) { page = 3; }
        else if (zui_is_event(&ev, "refresh", "click")) { enumerate_ifaces(); load_selected_if_fields(); load_bridge(); set_msg(0, "已刷新"); }
        else if (page == 0) {
            if (zui_is_event(&ev, "if_addr", "change")) snprintf(in_addr, sizeof(in_addr), "%s", ev.value);
            else if (zui_is_event(&ev, "if_gw", "change")) snprintf(in_gw, sizeof(in_gw), "%s", ev.value);
            else if (zui_is_event(&ev, "if_dns", "change")) snprintf(in_dns, sizeof(in_dns), "%s", ev.value);
            else if (zui_is_event(&ev, "apply_if", "click")) apply_static();
            else if (zui_is_event(&ev, "dhcp_if", "click")) apply_dhcp();
            else if (!strcmp(ev.event, "click") && ev.target[0]) {
                for (int i = 0; i < if_count; i++) if (strcmp(ifs[i].name, ev.target) == 0) {
                    sel_if = i; snprintf(sel_if_name, sizeof(sel_if_name), "%s", ifs[i].name); confirm_dhcp = 0; load_selected_if_fields(); break;
                }
            }
        } else if (page == 1) {
            if (zui_is_event(&ev, "br_name", "change")) snprintf(br_name, sizeof(br_name), "%s", ev.value);
            else if (zui_is_event(&ev, "br_addr", "change")) snprintf(br_addr, sizeof(br_addr), "%s", ev.value);
            else if (zui_is_event(&ev, "br_ps", "change")) snprintf(br_ps, sizeof(br_ps), "%s", ev.value);
            else if (zui_is_event(&ev, "br_pe", "change")) snprintf(br_pe, sizeof(br_pe), "%s", ev.value);
            else if (zui_is_event(&ev, "br_lease", "change")) snprintf(br_lease, sizeof(br_lease), "%s", ev.value);
            else if (zui_is_event(&ev, "br_dns", "change")) snprintf(br_dns, sizeof(br_dns), "%s", ev.value);
            else if (zui_is_event(&ev, "br_uplink", "change")) snprintf(br_uplink, sizeof(br_uplink), "%s", ev.value);
            else if (zui_is_event(&ev, "br_nat", "change")) br_nat = ev.is_bool ? ev.bool_value : !br_nat;
            else if (zui_is_event(&ev, "apply_bridge", "click")) apply_bridge();
        } else if (page == 2) {
            if (zui_is_event(&ev, "wifi_ssid", "change")) snprintf(wifi_ssid, sizeof(wifi_ssid), "%s", ev.value);
            else if (zui_is_event(&ev, "wifi_pass", "change")) snprintf(wifi_pass, sizeof(wifi_pass), "%s", ev.value);
            else if (zui_is_event(&ev, "wifi_scan", "click")) do_wifi_scan();
            else if (zui_is_event(&ev, "wifi_connect", "click")) do_wifi_connect();
            else if (zui_is_event(&ev, "wifi_disconnect", "click")) do_wifi_disconnect();
            else if (zui_is_event(&ev, "wifi_status", "click")) {
                if (wifi_if[0]) {
                    char cmd[256];
                    snprintf(cmd, sizeof(cmd), "/usr/sbin/iw dev '%s' link 2>&1; echo '---'; /bin/busybox ip -4 addr show dev '%s' 2>&1; echo '---'; /bin/busybox cat /run/zvmm-wifi-last.log 2>/dev/null | /bin/busybox tail -5; echo '---'; /bin/busybox cat /run/resolv.conf 2>/dev/null", wifi_if, wifi_if);
                    run_capture(cmd, output_buf, sizeof(output_buf));
                } else snprintf(output_buf, sizeof(output_buf), "未检测到无线网卡");
            }
            else if (!strcmp(ev.event, "click") && strncmp(ev.target, "ap", 2) == 0) {
                int idx = atoi(ev.target + 2);
                if (idx >= 0 && idx < ap_count) {
                    sel_ap = idx;
                    snprintf(wifi_ssid, sizeof(wifi_ssid), "%s", aps[idx].ssid);
                    char m[160]; snprintf(m, sizeof(m), "已选择 SSID：%s", wifi_ssid);
                    set_msg(0, m);
                }
            }
        } else {
            if (zui_is_event(&ev, "diag", "click")) do_diag();
        }
        draw(ui); zui_render(ui);
    }
    zui_free(ui);
    return 0;
}
