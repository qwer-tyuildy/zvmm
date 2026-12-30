#!/bin/busybox sh
# zvmm 示例插件：只读系统信息
case "$ZVMM_PLUGIN_ACTION" in
    info)
        echo "zvmm $(cat /etc/zvmm/version 2>/dev/null) · slot $(cat /etc/zvmm/slot 2>/dev/null)"
        echo "主机：$(uname -a)"
        read U _ < /proc/uptime
        echo "运行时间：${U} 秒"
        awk '/MemTotal/{t=$2} /MemAvailable/{a=$2} END{printf "内存：%.0f MB 可用 / %.0f MB 总量\n", a/1024, t/1024}' /proc/meminfo 2>/dev/null
        echo "虚拟机列表："
        /usr/bin/zvmmctl --run-dir /run/zvmm list 2>/dev/null | sed 's/^/  /'
        ;;
    test)
        echo "插件动作执行成功，插件目录：$ZVMM_PLUGIN_DIR"
        ;;
    *)
        echo "未知动作：$ZVMM_PLUGIN_ACTION"
        exit 2
        ;;
esac
