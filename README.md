# zvmm 多虚拟机桌面系统 使用说明

zvmm 是一套裸机 UEFI 直启的多虚拟机桌面系统：主板直接启动 Linux/KVM + QEMU，
由全屏 3×3 监控墙统一显示最多 9 台虚拟机，并提供即时全屏切换、虚拟机管理、网络管理、
共享目录、USB/声卡直通、文件管理、内置终端和系统更新功能。

## 快速开始

### 硬件与启动

- x86_64 主板，支持 UEFI 启动、Intel VT-x/AMD-V 虚拟化；建议 16GB 及以上内存。
- 将磁盘镜像写入 U 盘或硬盘后，从该设备 UEFI 启动：

  ```sh
  sudo dd if=images/zvmm-disk.img of=/dev/sdX bs=4M status=progress conv=fsync
  ```

  > 请确认 `/dev/sdX` 是目标 U 盘/硬盘，写入会清空该设备。

- 系统默认不强制 Secure Boot；如启用 Secure Boot，请先把 `images/zvmm-db.cer`
  导入固件信任列表，或暂时关闭 Secure Boot。
- 首次启动进入 3×3 主界面。默认只预装 1 台虚拟机 `vm1`（Alpine Linux，登录账号
  `root`，密码 `root`），其余 8 格为空位。

### 首次使用

1. 点击左上角 `vm1` 预览或按 `右 Ctrl + 1` 进入全屏。
2. 在 guest 登录界面输入 `root` / `root` 登录。
3. 按 `右 Ctrl + 0` 或 `Esc` 返回 3×3 网格。
4. 右侧边栏按分组提供虚拟机控制、系统操作以及网络/终端/文件管理入口。

## 界面与操作

### 主界面

- **3×3 网格**：每格显示一台 VM 的实时画面，空位显示 `空位 N` 卡片。
- **虚拟机卡片**：显示状态、系统、CPU/内存/存储占用、IP、实时 CPU/内存/IO 监控和 sparkline；
  鼠标悬停时出现快捷按钮。
- **右侧边栏**：顶部为系统/槽位/资源状态面板，中部为分组控制按钮，下方为最近事件列表。
- **控制按钮布局**：
  - **虚拟机**：启动全部、停止全部、重载配置、新建虚拟机
  - **系统**：重启系统、关机
  - **工具**：网络、终端、文件
  - 两列紧凑按钮 + 三列工具按钮，深色卡片、彩色图标和悬停高亮。
- **右上角 Debug 按钮**：绿色表示调试端口 1234 已启用（默认启用），灰色表示已关闭。

### 键盘与鼠标

默认宿主热键前缀（Host 键）为 **右 Ctrl**，可在配置中修改。

| 操作 | 按键 |
|---|---|
| 全屏显示第 1–9 台虚拟机 | `Host + 1` … `Host + 9` |
| 返回 3×3 网格 | `Host + 0`、`Host + G` 或 `Esc` |
| 切换全屏/网格 | `Host + F` 或 `Host + Enter` |
| 切换焦点虚拟机 | `Host + Tab`、方向键，或无 Host 时点击卡片 |
| 全屏下释放/退出 | `Host + 0` 或 `Esc` |

- 单击虚拟机卡片聚焦，双击进入全屏。
- 右键虚拟机卡片打开快捷菜单：进入全屏、左右/上下反转、启动/停止、重启客户机、配置、
  创建/恢复快照、克隆、导出、删除。
- 全屏焦点模式下鼠标为绝对定位并捕获给 guest；返回网格后恢复界面鼠标操作。
- 切换回 3×3 网格时会强制刷新光标状态并重绘；如遇指针重影或异常，可按 `Host + 0`
  或 `Esc` 返回网格刷新。
- 空位卡片可点击直接打开「新建虚拟机」对话框。

### 侧边栏按钮

| 分组 | 按钮 | 功能 |
|---|---|---|
| 虚拟机 | 启动全部 | 按配置启动所有未运行的 VM |
| 虚拟机 | 停止全部 | 安全关闭所有正在运行的 guest |
| 虚拟机 | 重载配置 | 重新读取 `/mnt/appdata/config/zvmm.toml`，无需重启 |
| 虚拟机 | 新建虚拟机 | 打开 5 分页新建对话框 |
| 系统 | 重启系统 | 先安全关闭所有虚拟机，再重启 appliance |
| 系统 | 关机 | 先安全关闭所有虚拟机，再关机 |
| 工具 | 网络 | 网络管理：主机网络、虚拟网络、Wi-Fi、网络诊断 |
| 工具 | 终端 | 打开内置 PTY 命令行终端 |
| 工具 | 文件 | 打开文件管理器 |

> 关机/重启会先向 guest 发送 ACPI 电源键（Windows/Linux 安全落盘），
> 等待 guest 退出或超时后再执行电源操作。

## 虚拟机管理

### 新建/配置虚拟机

「新建虚拟机」和右键「配置虚拟机」均为 5 个分页：

- **基本**：名称、内存 MB、vCPU。
- **存储**：磁盘大小 MB（新建时自动创建 qcow2）、磁盘路径；ISO 安装镜像路径。
- **显示**：视频模式 `virtio-2d` / `virtio-gl` / `vga`、自动启动。
- **网络**：`tap` / `user` / `none`，SSH 转发端口。
- **USB/音频**：ALSA 音频设备（如 `plughw:0,0`）、USB 总线列表（如 `7,8`）。

配置对话框会直接修改 `/mnt/appdata/config/zvmm.toml` 并触发重载；
修改运行中的 VM 参数会重启该 VM。ISO 选择器默认浏览 `/mnt/appdata` 下的镜像。

### 删除虚拟机

在右键菜单选择「删除虚拟机」，弹出确认框后必须手动输入大写 `DELETE` 才能确认。
删除会移除配置和磁盘文件，请提前备份。

### 快照、克隆、导出

- **创建/恢复快照**：需先停止虚拟机，使用 qemu-img 内部快照。
- **克隆**：需停止源虚拟机，在新 VM 槽位创建链接克隆。
- **导出**：需停止虚拟机，导出到 `/mnt/appdata/share/exports/<vm>-<时间>/`。

### 画面翻转

右键菜单提供「左右反转」「上下反转」，切换后立即写入 VM 配置并持久化，
适用于修复 guest 画面方向异常。

## 网络管理

「网络」打开网络管理，包含 4 个标签页：

### 主机网络

- 选择主机接口（如 `eth0`、`wlan0`）。
- 配置静态 IPv4/前缀、默认网关、DNS（多个 DNS 用逗号分隔），或留空使用 DHCP。
- 应用前自动备份为 `.bak`，可恢复上一次配置。
- 配置保存到 `/mnt/appdata/config/network.conf`。

### 虚拟网络

- 配置网桥名（默认 `br0`）、网桥 IPv4/前缀、DHCP 起始/结束 IP、租期、下发 DNS、
  NAT 出口网卡和默认 VM 网络模式。
- 保存到 `/mnt/appdata/config/bridge.conf`，并重启网桥、udhcpd 与 nft NAT。
- 默认示例：`br0=192.168.100.1/24`，DHCP 池 `192.168.100.100–199`，
  VM 使用 `tap` 接入 `br0`，经主机 NAT 访问外网。
- 网桥使用固定 MAC 地址，避免 Windows 每次启动误判为新网络而重复弹出网络发现提示。

### Wi-Fi

- 选择无线接口，扫描可见 SSID，选择后输入密码连接；支持断开当前连接。

### 网络诊断

- 一键检查接口、路由、DNS、网关、主机与 guest 连通性等信息。

## 文件管理、U 盘与 up2k

### 文件管理

- 默认打开 `/mnt/appdata`，可浏览目录/文件，支持新建目录、新建文件、重命名、编辑、
  删除、复制、剪切、粘贴。
- 文本编辑器支持中英文输入、方向键、Home/End、PgUp/PgDn，`Ctrl+S` 保存（最大 256KB）。
- 支持 `Ctrl+C/X/V/N`、`Delete`、`F2`、`Enter` 等快捷键。

### 挂载 U 盘

- 点击工具栏「挂载U盘」自动探测外部 USB/可移动块设备，忽略系统盘和已挂载分区。
- 支持多分区，自动识别 vfat/exfat/ntfs3/ext4，挂载到 `/mnt/usb/<设备名>`，支持中文 iocharset=utf8。
- 再次点击可卸载当前挂载的 U 盘。

### up2k 文件服务

- 文件管理器工具栏提供动态按钮「启动up2k-server」/「关闭up2k-server」。
- 开机默认**不启动**；点击后以 `/mnt/appdata/share` 为根目录启动，端口 `3931`：
  - 浏览/下载：`http://<主机IP>:3931/`
  - WebDAV：`http://<主机IP>:3931/dav`
  - API：`http://<主机IP>:3931/api`
  - 下载路径：`/d`
- 再次点击「关闭up2k-server」停止服务。

## 命令行终端

- 侧边栏点击「终端」打开内置终端，使用宿主 PTY 交互 shell。
- 内置终端与界面使用 **Noto Sans Mono CJK SC** 中文等宽字体，支持中英文和等宽排版。
- 支持 UTF-8 中文宽字符显示、滚动历史、复制粘贴和常用控制键。
- 可用于查看日志、编辑 `/mnt/appdata/config` 配置、挂载设备、执行 `zvmmctl` 等命令。

## 虚拟机配置与数据目录

数据盘挂载在 `/mnt/appdata`，主要目录：

| 路径 | 说明 |
|---|---|
| `/mnt/appdata/config/zvmm.toml` | 主配置文件（VM 列表、网络、共享目录等） |
| `/mnt/appdata/config/network.conf` | 主机网络配置 |
| `/mnt/appdata/config/bridge.conf` | 虚拟网桥/DHCP/NAT 配置 |
| `/mnt/appdata/config-share/` | 管理共享配置目录 |
| `/mnt/appdata/disks/` | 虚拟机 qcow2 磁盘 |
| `/mnt/appdata/seeds/` | cloud-init seed ISO 等安装介质 |
| `/mnt/appdata/share/` | 所有虚拟机共享目录，virtiofs 标签 `share` |
| `/mnt/appdata/exports/` 或 `share/exports/` | 导出目录 |

### 配置示例

```toml
[system]
run_dir = "/run/zvmm"
memory_budget = "16G"
share_dir = "/mnt/appdata/share"
accel = "kvm"

[[vm]]
name = "vm1"
memory = "512M"
vcpus = 2
video = "virtio-2d"
disk = "/mnt/appdata/disks/alpine-vm1.qcow2"
disk_if = "virtio"
network = "tap"
nic = "virtio"
autostart = true
grid = true
```

常用 `[[vm]]` 字段：

- `name`（必填）、`memory`、`vcpus`
- `video = "vga" | "virtio-2d" | "virtio-gl"`
- `disk`、`disk_if = "ide" | "virtio" | "scsi"`、`cdrom`
- `network = "none" | "user" | "tap"`、`nic = "virtio" | "e1000"`
- `hostfwd = ["tcp:127.0.0.1:2202-:22"]`
- `usb_buses = "7,8"`、`audio = "plughw:0,0"`
- `hyperv = true`（Windows guest 优化）
- `overlay_cursor = true`（开启前端覆盖指针，适合软件光标较慢的 Windows 桌面）
- `autostart = true`、`grid = true`、`evictable = true`
- `flip_x = true|false`、`flip_y = true|false`
- `shares = ["tag:/path"]`、`extra_args = [...]`

修改配置后点击侧边栏「重载配置」或在命令行执行：

```sh
/usr/bin/zvmmctl --run-dir /run/zvmm reload
```

### 共享目录

所有虚拟机默认通过 virtiofs 挂载宿主目录 `/mnt/appdata/share`（tag 为 `share`）。
guest 内可按发行版使用 `mount -t virtiofs share /mnt/share` 或 9p/virtiofs 客户端挂载。

### USB 与音频直通

- USB：配置 `usb_buses = "7,8"` 后，VMM 通过独立的 QEMU xHCI 控制器连接对应宿主
  USB 总线上的设备（`usb-host`），支持运行时热插拔：插入 U 盘/移动硬盘会自动出现在
  虚拟机中，拔出时自动移除，无需重启 VM。
- 音频：配置 `audio = "plughw:0,0"`（或指定 ALSA 设备）后，宿主声卡映射为 guest
  Intel HDA 双向声卡。

### Windows 虚拟机建议

Windows 10/11 推荐配置：

```toml
[[vm]]
name = "vm4"
memory = "8G"
vcpus = 4
video = "virtio-gl"
disk = "/mnt/appdata/disks/windows10.qcow2"
disk_if = "scsi"
network = "tap"
nic = "virtio"
usb_buses = "7,8"
audio = "plughw:0,0"
autostart = true
grid = true
hyperv = true
overlay_cursor = true
```

- 驱动：安装 virtio-win 的 `vioscsi`/`viostor`、`NetKVM`、`viogpudo`。
- 普通硬件光标模式：可在 Windows 内把当前显示适配器驱动键 `HWCursor` DWORD 设为 `1`
  后重启（或使用 `scripts/win_hwcursor_hive.py` 离线修改 `System32/config/SYSTEM`）。
- 软件光标加速模式：设置 `overlay_cursor = true` 后，前端按宿主刷新率直接绘制唯一指针，
  不等客户机软件光标更新。配合以下 Windows 设置可避免双光标：
  - 当前用户及 `HKU\.DEFAULT` 的鼠标指针方案全部指向透明光标 `blank.cur`；
  - `C:\Windows\Cursors` 中的系统光标与光标方案统一为透明光标；
  - 显示驱动实例 `HWCursor = 0`。
  该模式指针统一显示为标准箭头，适合远程控制/虚拟机桌面，切换回 3×3 网格时前端会强制
  刷新光标和画面。

## 调试端口 1234

默认启用 `zvmm-debugd` 监听 `0.0.0.0:1234`，可用右上角 Debug 按钮关闭/开启。
接口无认证、无 TLS，**仅限隔离测试网络使用**：

```sh
# 健康检查
curl http://<主机IP>:1234/ping

# 上传文件到目标路径（可执行 0755）
curl -X PUT --data-binary @file.bin 'http://<主机IP>:1234/file/tmp/file.bin?mode=0755'

# 下载文件
curl http://<主机IP>:1234/file/out/uki-ui.log

# 执行 shell 命令（执行超时参数 timeout=秒）
curl -X POST --data-binary 'cat /out/uki-slot.txt' 'http://<主机IP>:1234/exec?timeout=5'
```

关闭 Debug 按钮后远程 1234 不可用，可通过重启系统或物理操作重新开启。

## 系统更新与恢复

系统采用 A/B 双槽和 dm-verity 只读 rootfs；更新包写入非当前槽，重启验证成功后自动标记 good，
失败会自动回滚到上一槽。

1. 上传更新包到 appliance。
2. 写入非活动槽：

   ```sh
   /usr/bin/zvmm-update /path/update-xxx.tar.gz
   cat /mnt/esp/EFI/zvmm/state
   ```

   输出类似 `active=b pending=a remaining=002`，重启后尝试新槽。
3. 点击侧边栏「重启系统」或命令行执行 `sync; reboot`。
4. 查看当前版本与槽位：

   ```sh
   cat /out/uki-slot.txt
   cat /etc/zvmm/version
   cat /etc/zvmm/slot
   ```

## 常用日志与排查

| 路径 | 内容 |
|---|---|
| `/out/uki-ui.log` | UI 日志与性能统计（tick） |
| `/out/uki-vmm.log` | VMM 与 VM 启动日志 |
| `/out/uki-slot.txt` | 当前槽位/版本/rootfs 状态 |
| `/out/uki-bridge.log` | 网桥/DHCP/NAT 日志 |
| `/out/uki-fileserver.log` | up2k 日志 |
| `/run/zvmm/logs/vm*.log` | 各 QEMU 进程日志 |
| `/run/zvmm/logs/vm*-serial.log` | guest 串口日志 |

- 无法切换到某台 VM：确认配置中该 VM 名称/槽位，按 `Host + 数字` 或点击卡片后检查
  `/out/uki-vmm.log` 是否启动失败。
- 鼠标/键盘无响应：确认已进入全屏焦点模式；网格模式下需先点击目标 VM 卡片。
- 指针重影/异常：按 `Host + 0`、`Host + G` 或 `Esc` 返回 3×3 主屏，前端会强制刷新光标状态。
- 网络不通：打开「网络 → 网络诊断」，检查主机接口、默认网关、DNS、`br0` 与 NAT。
- U 盘未挂载：确认设备为外部 USB/可移动盘，文件管理器点击「挂载U盘」后查看 `/mnt/usb`。

---

## 效果展示

### 主界面：3×3 网格、VM 卡片监控与分组侧边栏

![主界面](docs/v48_real_ui.png)
