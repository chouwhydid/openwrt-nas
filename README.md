# openwrt-nas —— GL.iNet GL-MT3000 移动硬盘轻 NAS 插件

给跑 ImmortalWrt 的 GL-MT3000（512MB 内存 / 256MB NAND / USB 3.0）配的一整套局域网 NAS 网页服务：
插上 2T 移动硬盘，手机和电脑用浏览器就能翻相册、看视频、传文件。

**组成**

| 部分 | 说明 |
| --- | --- |
| 引擎 | [filebrowser](https://github.com/filebrowser/filebrowser) v2.63.23，静态链接 ARM64 单文件（约 33MB，无依赖） |
| 服务 | `/etc/init.d/nas-web`（procd，开机自启、崩溃自动重拉、nice 降级不抢路由器的 CPU） |
| 热插拔 | `/etc/hotplug.d/block/99-nas-web`：插盘自动启动、拔盘自动停止 |
| 运维 | `nasctl`：状态/日志/账号/改端口/清缓存/备份/升级 |
| 配置 | `/etc/config/nas-web`（UCI），LuCI 管理页与 `nasctl` 读写同一份 |
| 管理页 | LuCI「NAS → 轻 NAS」：设置 + 状态（1.1 起自带） |

**能做**

- 图片：网格相册 + 缩略图 + 大图预览、幻灯片；按目录浏览，按文件名搜索
- 视频：浏览器内直接播放 MP4/H.264、WebM；拖动进度走 HTTP Range，不占额外内存
- 文件：浏览、上传（tus 分块断点续传）、下载、多选打包 zip、重命名、移动、删除、新建目录、在线文本编辑
- 多账号：管理员 / 普通 / 只读；每人可限制可见目录；可为单个文件生成分享链接
- 中文界面（账号 locale 已设为 zh-cn）；管理员默认进「马赛克」相册视图，右上角可切列表/紧凑视图

**不做（硬件与需求决定）**

- 视频转码：MT7981B 双核 A53 扛不住 1080p 实时转码，非 H.264 编码请见下方「视频怎么播」
- SMB / DLNA / WebDAV：你选了「只要网页浏览」，本插件不含；以后想加随时说

---

> 下文命令里的 `192.168.8.1` 是 ImmortalWrt 在 GL-MT3000 上的默认网关地址，请按你的实际路由器 IP 替换。

## 装法一：LuCI 上传安装包（推荐，14MB）

> 你的 ImmortalWrt **25.12.2 已改用 `apk`（APKv3）取代 `opkg`**，所以能装的产物是 `.apk`，
> 不是 `.ipk`（`.ipk` 会被 apk 直接报格式错误）。
>
> 另外 LuCI 的上传入口执行的是 `apk add /tmp/upload.apk`，**没有地方能加 `--allow-untrusted`**，
> 未签名的包会直接报 `ERROR: /tmp/upload.apk: UNTRUSTED signature`。
> 所以本项目的包是**签好名**的，公钥装进路由器一次之后，LuCI 界面就能直接点安装。

### 一次性：把签名公钥装进路由器

```sh
# 首次 build 会自动生成 keys/gl-inet-nas.priv.pem（私钥，别外传）和 keys/gl-inet-nas.pub（公钥）
sh package/build-apk.sh
scp keys/gl-inet-nas.pub root@192.168.8.1:/etc/apk/keys/
```

`/etc/apk/keys/` 里的文件名随便叫，apk v3 是按公钥指纹匹配的。这一步只做一次，
以后重装、升级都不需要再传公钥。

### 每次安装

```sh
# 1) 生成安装包（本机只要 python3 + openssl，不需要路由器联网）
sh package/build-apk.sh
#    产物： dist/gl-inet-nas_1.1-r10_aarch64_cortex-a53.apk（已签名）

# 2) 传到路由器
scp dist/gl-inet-nas_1.1-r10_aarch64_cortex-a53.apk root@192.168.8.1:/tmp/
```

然后二选一：

- **LuCI 界面**：系统 → 软件包 →「上传软件包…」，选刚传上去的 `.apk` → 确认 → 安装。
- **命令行**（等价，输出更全）：

```sh
ssh root@192.168.8.1 'apk add /tmp/gl-inet-nas_1.1-r10_aarch64_cortex-a53.apk'
```

### 不想放公钥：命令行绕过签名校验

LuCI 的上传入口没有传开关的地方，所以这条路只能走命令行（本次实机就是用它装的）：

```sh
# 传包：ImmortalWrt 精简掉 sftp-server，macOS 的新版 scp 必须加 -O 退回传统协议
scp -O dist/gl-inet-nas_1.1-r10_aarch64_cortex-a53.apk root@192.168.8.1:/tmp/
ssh root@192.168.8.1 'apk add --allow-untrusted /tmp/gl-inet-nas_1.1-r10_aarch64_cortex-a53.apk'
```

`--allow-untrusted` 直接跳过信任判定，所以签不签名都无所谓（`NOSIGN=1 sh package/build-apk.sh`
打出来的未签名包同样装得上）。区别只在于：放了公钥就能在 LuCI 界面点安装，不放就每次都得敲命令行。


安装尾部的 `post-install` 会自动跑一次 `nasctl setup`：探测最大的外接盘 → 写
`/etc/config/nas-web`（UCI）→ 建 `admin` 账号 → 注册开机自启 → 起服务，并打印：

```
  访问地址   http://192.168.8.1:8080
  用户名     admin
  密码       <一次性随机密码>
```

界面里翻不到这段输出也没关系，密码同时写在路由器 `/tmp/gl-inet-nas-pass.txt`：

```sh
ssh root@192.168.8.1 'cat /tmp/gl-inet-nas-pass.txt'
```

装完立刻改密码并删掉这个文件：

```sh
ssh root@192.168.8.1
nasctl passwd admin '你自己的新密码'   # 会自动删除 /tmp/gl-inet-nas-pass.txt
rm -f /tmp/gl-inet-nas-pass.txt
```

**硬盘没插 / 没挂载就装**：安装不会失败，只是服务不启动。插好盘后执行
`nasctl setup --root /mnt/sda1`，或直接把包卸载重装。

**卸载**：`ssh root@192.168.8.1 'apk del gl-inet-nas'`（LuCI 里移除同理）。
只删程序、自启脚本和 LuCI 页面，账号库 `/etc/nas-web/filebrowser.db` 与配置
`/etc/config/nas-web` 都会保留（硬盘上的文件不受影响）；要彻底清理：
`rm -rf /etc/nas-web && uci -q delete nas-web && uci commit`。

**前置条件**：路由器 overlay 需约 40MB 空闲（`df -h /` 看）；文件本身 14MB，装完占 33MB。

### LuCI 管理页（NAS → 轻 NAS）

1.1 起包里自带 LuCI 页面，装完在管理界面顶部菜单 **NAS** 下拉里能看到 **轻 NAS**，两个子页：

| 页面 | 内容 |
| --- | --- |
| 设置 | 存储目录、监听端口、监听地址、缩略图缓存目录、缩略图线程数、进程优先级、附加参数、登录有效期。改完点页面底部的「保存并应用」，服务会自动重启生效 |
| 状态 | 运行/监听状态、访问地址（可点）、开机自启、硬盘容量、缓存与数据库大小、内存负载、引擎版本、最近日志；带 启动/停止/重启/刷新 按钮，日志区另有「清理日志」 |

页面读写的是 UCI `/etc/config/nas-web`，和 `nasctl` 完全同一份配置，不会互相打架。
账号（新增/改密/删除）仍在 SSH 里用 `nasctl users / passwd / adduser / deluser` 管理，
这几条会为了拿数据库锁自动停起服务约 1-2 秒（见「改账号为什么要停服务」）。

装完 LuCI 里没出现菜单，多半是 rpcd 还缓存着旧的 ACL/菜单定义：

```sh
ssh root@192.168.8.1 '/etc/init.d/rpcd restart'
```

浏览器的 LuCI 页面也建议强刷一次（Cmd/Ctrl+Shift+R），JS 视图是带缓存加载的。

「清理日志」不会删系统日志。日志落在 logd 的内存环形缓冲（`/sbin/logd -S 128`）里，
BusyBox 的 `logread -e` 是**正则过滤**而不是清空，也没有按 tag 删除单条记录的手段——
真要清缓冲区会把 DHCP、防火墙之类其它服务的记录一起抹掉。所以它做的是往 syslog 里插一条
`nas-web: 日志已清空（时间）` 标记，`nasctl logs` 和状态页只显示最后一条标记之后的行。
等价命令 `nasctl log-clear`；路由器重启后缓冲和标记一起消失。

「保存并应用」为什么能重启本服务（1.1-r7 起才真正通）：LuCI 点这个按钮后走
`rpcd` 的 `uci apply` → `/sbin/uci commit` → `/sbin/reload_config` → `ubus call service event
'{"type":"config.change","data":{"package":"nas-web"}}'`。procd **只会执行服务登记过的触发器**，
登记表由 init 脚本里的 `service_triggers()` 生成（`dnsmasq`、`samba4` 都是这么写的）：

```sh
service_triggers() {
	procd_add_reload_trigger "$PKG"
}
```

少了它，`config.change` 事件发出去也没人接——实测 `ubus call service list '{"name":"nas-web","verbose":true}'`
里 `triggers` 是空数组，改完参数 pid 完全不动，必须手动重启。另外 `/usr/share/ucitrack/*.json`
在这一代固件（ImmortalWrt 25.12 / LuCI openwrt-25.12）上已经没人读了：`reload_config` 不解析它，
`/sbin/rpcd` 的字符串里也没有 `ucitrack`。包内保留只是为了兼容旧固件。

顺带一提：`/etc/init.d/nas-web` 里没写 `procd_set_param file`——实测光有那一行，`triggers` 依然是空的，
真正起作用的是上面的 `service_triggers`。

写 LuCI 表单校验时注意一个坑：这代 `validation.js` 的判定是 `if (valid !== true) 判非法`，
**自定义 `validate` 通过时必须 `return true`，返回 `null` 会被当成校验失败**——表现是字段无论填什么都变红、
点保存弹「包含无效的输入值」。返回的字符串会直接作为输入框的报错 tooltip。另外 `validate` 只在值非空时被调用，
空值由 `rmempty` / `optional` 在前面拦下，不用重复判空。

另外两个实测行为，改设置时值得知道：

- **登录有效期必须是「数字 + 单位」**（`30m`/`1h`/`12h`/`2d`）。filebrowser v2.63 解析不了的值**不报错**，
  进程照常起来监听，只是悄悄退回内置默认的 **2h**——想收紧到 30m 反而被放宽。所以设置页加了正则拦截。
- **端口冲突时进程直接退出**，不会换端口重试。`respawn 3600 5 5` 会连着重试 5 次再放弃，
  现象就是端口被占用 → 服务显示「未运行」。改端口前先确认没和 LuCI 的 80/443 撞。

**从 1.0 升级**：1.0 用的是扁平 `/etc/nas-web/nas-web.conf`。装 1.1 时会自动迁移一次，
旧文件改名成 `nas-web.conf.old` 备份；`nasctl set NAS_PORT 9000` 这类旧写法仍然兼容。

### 重新打包

改了 `nasctl`、init/hotplug 脚本或 `README.md` 之后，重跑 `sh package/build-apk.sh` 即可，
脚本会自动做结构校验（APKv3 容器、包 id 哈希、签名可用公钥验证、载荷逐字节比对、`.list` 清单）。
版本号可以传参：`sh package/build-apk.sh 1.1-r10`。

**私钥 `keys/gl-inet-nas.priv.pem` 请备份好**：它和这个包是一对，丢了就得往路由器
`/etc/apk/keys/` 再放一次新公钥（旧的可以删掉）；外泄则别人能签出你路由器无条件信任的包。
不要把它和 `dist/` 一起发给别人，要分享就只给 `keys/gl-inet-nas.pub` 和 `.apk`。

`package/build-ipk.sh` 只服务于仍在用 opkg 的老固件（ImmortalWrt 24.10 及更早），25.12 上装了会失败。

---

## 装法二：脚本安装（不打包，直接跑 install.sh）

```sh
# 1) Mac 终端确认能连上路由器（ImmortalWrt 默认 192.168.8.1）
ssh root@192.168.8.1 "cat /proc/mounts | grep -E '/dev/sd'"   # 看硬盘挂在哪，一般是 /mnt/sda1

# 2) 打包上传 + 安装（脚本会自己探测最大的外接盘）
./deploy.sh

# 3) 浏览器打开安装完成时打印的地址，例如
http://192.168.8.1:8080
```

不用 `deploy.sh` 也行，手动等价操作：

```sh
scp -O -r gl-inet-nas root@192.168.8.1:/tmp/
ssh root@192.168.8.1 "cd /tmp/gl-inet-nas && sh install.sh --root /mnt/sda1 --port 8080"
```

装完后 `install.sh` / `deploy.sh` 这两个文件就可以删了，`nasctl` 已经在路由器上，日常只需：

```sh
ssh root@192.168.8.1 nasctl status
```

### install.sh 选项

| 选项 | 默认 | 说明 |
| --- | --- | --- |
| `--root PATH` | 自动探测 | 服务根目录，通常是 `/mnt/sda1`，也可以指定子目录如 `/mnt/sda1/photos` |
| `--port N` | 8080 | 网页端口，避开 80（LuCI 管理页） |
| `--addr ADDR` | 0.0.0.0 | 只想本机访问填 127.0.0.1 |
| `--user NAME` | admin | 管理员用户名 |
| `--password PASS` | 随机生成 | ≥12 位；不传则安装结束时打印一次性密码 |
| `--mirror PREFIX` | 无 | GitHub 加速前缀，例如 `https://ghproxy.net/` |
| `--file PATH` | 无 | 用已下载好的二进制，完全不联网（配合 `pre-download.sh`） |
| `--cache PATH` | `<root>/.nas-web-cache` | 缩略图缓存目录，放硬盘避免撑爆 flash |
| `--threads N` | 2 | 缩略图线程数，双核 CPU 不建议超过 2 |
| `--reset-db` | 关 | 重建数据库（清掉所有账号和分享链接） |

`pre-download.sh [版本] [架构] [加速前缀]` 在电脑上先把 ARM64 二进制下好放进 `binary/`，
之后 `deploy.sh` 会自动带上它并跳过路由器下载 —— GitHub 抽风时用这个。

---

## nasctl 常用命令

```
nasctl setup         初始化/重装后配置（探测硬盘、建 admin、开机自启、启动）
nasctl status        服务状态、端口、硬盘容量、缓存大小、最近日志
nasctl url           打印访问地址
nasctl logs 100      看日志
nasctl log-clear     清理日志显示（插分隔标记，不动其它服务的日志）
nasctl restart       改完配置重启
nasctl passwd admin  改管理员密码
nasctl adduser guest 'Passw0rd123' ro    建只读账号
nasctl users         列出账号
nasctl set port 9000           改配置并自动重启（NAS_PORT 这类旧写法也认）
nasctl set token_ttl 30m       改登录有效期
nasctl json                    一行 JSON 状态（LuCI 状态页在用）
nasctl cache-clean   清空缩略图缓存
nasctl backup        备份账号数据库和配置到 /root/nas-web-backup
nasctl upgrade --version 2.63.23 --mirror https://ghproxy.net/
```

`users / passwd / adduser / deluser / backup` 这几条会**自动暂停服务约 1-2 秒**再恢复，
原因见下面的「改账号为什么要停服务」。改完会打印 `服务已恢复（8080 已监听）`。

### 改账号为什么要停服务

filebrowser 的账号存在 bbolt 单文件库里，**打开时独占加锁**。服务在跑的时候任何
`filebrowser -d /etc/nas-web/filebrowser.db users ...` 都进不去，一路等到超时只甩一句
`Error: timeout`（实测连试 3 次全挂，停服务后立刻正常）。所以 `nasctl` 把这层包起来了：
先 `$SVC running` 判断 → 需要就 `stop` → 操作完 `start` 并等到端口重新监听。
用 `trap ... EXIT HUP INT TERM` 兜底，中途报错或按 Ctrl-C 也会把服务拉回来，
不会留下「NAS 悄悄停了」的状态。

`backup` 也走同一层：bolt 是带页内事务的库，服务写的时候热拷可能拿到撕裂副本，
而备份恰恰是要拿来恢复的。

---

## 手机 / 电脑怎么用

- **手机**：连家里 WiFi（或插路由器 LAN 口的电脑），浏览器开 `http://192.168.8.1:8080`。
  iPhone 用 Safari → 分享 → *添加到主屏幕*；Android Chrome 菜单 → *添加到主屏幕*，体验接近原生 App。
- **电脑**：直接开网页。要传大文件建议用网页拖拽上传（分片续传，中途断了能接着传）。
- **相册**：左侧「图库 / Gallery」视图看缩略图网格，点图看大图，支持全选删除、打包下载。
- **分享**：选中文件 → 生成分享链接，局域网内别人不用登录就能打开（可在设置里关掉）。
- **在外访问**：不要把端口转发到公网。用路由器自带的 WireGuard 拨回内网再访问（安全得多）。

---

## 视频怎么播

浏览器只认自己支持的编码，跟硬盘无关：

| 情况 | 怎么办 |
| --- | --- |
| MP4 (H.264 + AAC)、WebM、MP3/M4A | 网页里直接点就能播，进度随便拖 |
| MKV、HEVC/H.265、AV1、AC3/DTS 音轨 | 网页放不了。复制文件的「原始地址」（右键视频 → 复制链接），在手机 VLC / Infuse / nPlayer 里「打开网络串流」粘贴即可，这类 App 自己解码，不吃路由器性能 |
| 想要手机相册式即点即播 | 存成 MP4/H.264。Mac 上 `ffmpeg -i in.mkv -c:v libx264 -preset fast -c:a aac out.mp4`，或直接用 HandBrake |

---

## 性能与容量建议（重要）

- **缩略图是现算的**：第一次进一个几千张图的目录会明显变慢，CPU 可能跑满，之后就命中缓存。
  老照片库想省心：`--threads 1`，或 `nasctl set NAS_EXTRA_FLAGS --disableThumbnails`（改成列表视图为主）。
- **别把上百万文件平铺在一个目录**，按 `照片/2026/05/` 这样分层。
- **缓存会涨**：`.nas-web-cache` 在硬盘上，几万个缩略图可能到几个 GB，用 `nasctl cache-clean` 清。
- **账号数据库在 flash 上**：`/etc/nas-web/filebrowser.db` 通常几百 KB～几 MB，别放硬盘（防丢）。
- **硬盘一直转**：2T 机械盘长期挂 NAS 会发热耗电，需要的话再装 `hd-idle` 做休眠（唤醒会卡一下）。
- **文件系统**：ext4 / f2fs 最稳；NTFS、exFAT 能用，但权限和性能差些，而且 exFAT/NTFS 单文件 >4GB 前需确认驱动（`kmod-fs-exfat`、`kmod-fs-ntfs3`）。
- **别在路由器跑着的时候拔盘**，先 `nasctl stop`（热插拔脚本会兜底停服务）。

---

## 安全说明

- 上游 filebrowser 已于 **2026-09-01 归档**，2.63.23 是最后一版，之后不再有安全更新。
  纯局域网、防火墙默认丢弃 WAN 输入的用法可以接受；**绝对不要把 8080 端口直接映射到公网**。
  想跟上维护，可换社区分支（如 FileBrowser Quantum）：`nasctl upgrade --url <arm64 二进制地址>`，配置和账号会沿用。
- 已做的加固：关闭命令执行（`--disableExec`，上游默认值也关）、密码最短 12 位、`/etc/nas-web` 权限 700、数据库 600、隐藏点文件、登录有效期默认收到 1 小时（`token_ttl`）。
- **关掉浏览器再打开还是直接进主界面**，这不是没退出成功：filebrowser 把登录凭证（JWT）存在浏览器的
  `localStorage` 里，`localStorage` 不随浏览器关闭而清除，凭证只要没过期就能继续用。能做的是缩短有效期：

  ```sh
  nasctl set token_ttl 30m      # 或 15m、1h、12h；LuCI「轻 NAS → 设置 → 登录有效期」同样能改
  ```

  改完服务自动重启，**对已签发的旧凭证不生效**（旧 token 还按原来的时间到期），
  要让当前设备立刻重新登录，就在网页右上角点「退出登录」或清一下该站点的浏览器数据。
  公用/别人的设备上用完务必手动退出。
- 更严一点：`nasctl set addr 192.168.8.1` 只绑内网网口；给访客单独建只读账号并用「目录规则」限制可见范围。
- 命令行传密码会在极短时间内出现在 `ps` 里，多用户环境注意；用完可 `nasctl passwd` 再改一次。

---

## 故障排查

| 现象 | 处理 |
| --- | --- |
| `ERROR: …: UNTRUSTED signature` | 公钥没进 `/etc/apk/keys/`（见「一次性：把签名公钥装进路由器」），或包是 `NOSIGN=1` 打的 —— 后者只能 `apk add --allow-untrusted` |
| `ash: /usr/libexec/sftp-server: not found` | 固件没带 sftp-server：macOS 的 scp 默认走 SFTP，加 `-O` 用传统协议重传（`scp -O …`） |
| LuCI 上传后没反应/报解析错误 | 确认传的是 `.apk` 而不是 `.ipk`；25.12 的包管理器不认 `.ipk` |
| 装完端口没监听 | `nasctl logs`；十有八九是 `root` 没挂载或路径写错 |
| 网页打不开 | 确认手机连的是这台路由器的网络；`ssh 路由器 nasctl status`；换 `curl -I http://127.0.0.1:8080` 自测 |
| 页面能开但目录空 | 硬盘没挂上或挂到别的路径：`cat /proc/mounts \| grep sd`，然后 `nasctl set root /mnt/sdxx` |
| 忘记管理员密码 | `ssh root@路由器 nasctl passwd admin 新密码`（有 root 就能重置；1.1-r9 前这条会卡成 `Error: timeout`，因为数据库被服务独占锁着，现在会自动停起服务） |
| 上传中断/失败 | 刷新页面重试（分片续传）；检查硬盘是否变成只读（`mount | grep sd` 看 `ro`） |
| 改完设置不生效 | 必须点页面底部「保存并应用」（只点「保存」不触发重启）。应急可 `ssh root@路由器 /etc/init.d/nas-web restart`；再不行查 `ubus -v call service list '{"name":"nas-web","verbose":true}'` 的 `triggers` 是不是空数组（见上文 `service_triggers`） |
| 设置页字段全变红、保存弹「包含无效的输入值」 | 1.1-r8 前的已知问题：自定义 `validate` 返回了 `null`。这代 LuCI 只认 `return true`，升级即可 |
| 路径填了带空格的目录 | 服务起不来：procd 把 command 原样交给内核，空格会拆成两个参数。设置页已拦截，`nasctl set` 也建议避开空格 |
| 关掉浏览器重开还免密 | 正常现象：凭证在浏览器 `localStorage` 里，不随关闭清除。缩短 `nasctl set token_ttl 30m`，并手动点「退出登录」 |
| 路由器变卡 | `nasctl set threads 1`；或 `nasctl set nice 15` |
| 开机没自启 | `ls /etc/rc.d \| grep nas-web`；开机时硬盘若还没挂载好，插入硬盘后 hotplug 会自动补启动 |
| GitHub 下载失败 | `install.sh --mirror https://ghproxy.net/`，或先 `sh pre-download.sh` 再 `./deploy.sh` |
| 自己改脚本时命令「静默返回空」 | 这套固件的 BusyBox 裁掉了不少 applet：`getent`、`base64`、`timeout` 都调不到（`/usr/bin/timeout` 只是指向 busybox 的空壳软链，执行报 `applet not found`），`cat -n` 也不支持。写脚本前先 `timeout 1 echo hi` 试一下 |

---

## 卸载

```sh
apk del gl-inet-nas          # 用安装包装的，就这样卸（LuCI 里移除等价）

sh uninstall.sh              # 用脚本装的
sh uninstall.sh --purge-cache  # 顺带删掉 .nas-web-cache
```

只删自己装的程序、脚本、配置和账号数据库，**不会碰硬盘上的任何照片、视频、文件**。
`apk del` 会保留 `/etc/nas-web/`（账号库和配置），方便以后重装直接沿用；彻底清理：`rm -rf /etc/nas-web`。

---

## 许可与上游

- 本仓库的脚本、LuCI 页面和文档以 **MIT 许可证**发布，见 [LICENSE](LICENSE)。
- 运行时依赖的 [filebrowser](https://github.com/filebrowser/filebrowser) 是 **Apache-2.0** 许可的独立程序。
  本项目不修改它的源码，只是下载官方 release 的二进制、用 procd 把它管起来，并通过 LuCI 页面读写同一份 UCI 配置。

仓库里**不包含**下面这些，clone 之后按需自己生成：

| 路径 | 怎么来 |
| --- | --- |
| `binary/linux-arm64-filebrowser` | `sh pre-download.sh`（官方 release，带 sha256 校验） |
| `keys/`（APK 签名密钥对） | 首次 `sh package/build-apk.sh` 自动生成 |
| `dist/*.apk` | `sh package/build-apk.sh` |

换成自己的密钥打包时，`/etc/apk/keys/` 里装的公钥也要跟着换成你新生成的那把，
否则路由器会报 `UNTRUSTED signature`。私钥任何时候都不要提交到公开仓库。

**免责**：本项目会写入 `/etc/init.d`、`/etc/apk/keys`、`/etc/config` 和 LuCI 资源目录，并会重启 rpcd。
动手前请确认能 SSH 进路由器（`nasctl` 和卸载脚本都在包里，出问题能自救）。
设备变砖、数据丢失等后果由使用者自行承担；本插件不会删除或改写硬盘上的文件，但重要数据请先自行备份。
