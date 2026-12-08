# Nginx 部署一个前端站点：从步骤到原理

> 目标：把 `/home/wyx/zero-to-tech` 发布到 `http://localhost/`。
> 方式：方案 B —— 新建独立站点配置，而不是改写 nginx 自带的 default 站点。
> 环境：Ubuntu + nginx 1.18.0 (systemd 管理)，Node 22；Vite 8 → Next.js 16
>
> **文档分三个阶段：**
> - **第 1 阶段**（第 1~7 节，2026-12-06）：纯静态 HTML，`root` 指向项目目录。
> - **第 2 阶段**（第 9 节，2026-12-08）：项目升级为 **React + Vite**，`root` 指向 `dist/`，引入 hash 缓存策略。
> - **第 3 阶段**（第 10 节，2026-12-08）：项目升级为 **Next.js 16**。当前采用**静态导出**（`out/`），同时完整记录了 **Node 生产服务 + nginx 反向代理** 的做法作为备选。
> 各阶段的 `location` 匹配规则、`-t`/`reload` 机制、权限原理、缓存原理完全通用。

---

## 0. 本次环境事实（动手前勘察出来的）

做任何 nginx 改动前，先把这几件事查清楚，后面每一条都影响方案：

| 要查什么 | 命令 | 本次结果 |
|---|---|---|
| 版本 / 编译参数 | `nginx -V` | nginx/1.18.0 (Ubuntu)，配置目录 `/etc/nginx` |
| 谁在跑、怎么起 | `ps aux \| grep nginx`、`systemctl is-active nginx` | root 起 master、www-data 跑 worker，systemd 托管且 enabled |
| 监听端口 | `ss -ltnp \| grep :80` | `0.0.0.0:80`、`[::]:80` |
| 站点配置在哪 | `ls -l /etc/nginx/sites-enabled/` | 只有一个 `default` 软链 → `sites-available/default` |
| 当前主页 | `curl -I http://127.0.0.1/` | 200，内容为 nginx 欢迎页（root 是 `/var/www/html`） |
| 目标文件权限 | `namei -l /home/wyx/zero-to-tech/index.html` | 各级目录 755/775，文件 664，www-data 可读 |
| 有没有 MAC 拦截 | `aa-status` | 无 nginx 的 AppArmor profile，不会拦 `/home` |
| 普通用户能否改 | `sudo -n true` | 需要密码；`nginx -t` 用普通用户跑会因 `/run/nginx.pid` 报错 |

最后一条很关键：**改 nginx 配置必须 root**，所以"我准备好内容、你来执行 sudo"这种分工是必要的。

---

## 1. 步骤总览

```
勘察现状 → 备份  → 写站点配置 → 沙箱验证（不改线上） → 停用 default → 启用新站点
        → nginx -t 语法校验 → systemctl reload 平滑加载 → curl 自检 → （必要时）回滚
```

### 1.1 勘察

见上表。核心是确认：**80 端口上已经有一个 `default_server`**，这决定了新配置不能直接照抄一份带 `default_server` 的 `listen`。

### 1.2 备份

```bash
# 原站点正文完全不动，只备份"启用状态"（sites-enabled 里的软链）
cp -a /etc/nginx/sites-enabled/default /root/nginx-default-link.$(date +%F)
```

### 1.3 写站点配置

把配置写到仓库里的 `deploy/zero-to-tech.conf`（正文见第 3 节），再安装到 `/etc/nginx/sites-available/zero-to-tech`。

为什么先在仓库里维护一份？配置进了版本控制，改动可追溯、可 review、可回退；而 `/etc` 下的文件是“运行时副本”，由脚本安装过去。这就把“源码”和“部署结果”分开了。

### 1.4 沙箱验证（这一步省掉了 90% 的上线风险）

**思路**：用 `nginx -p <prefix> -c <自己的配置>` 另起一个用户态实例，监听高位端口（如 8081），复用同一份站点配置和同一个 `root`，验证无误后再上线上。

```bash
mkdir -p /tmp/nginx-sim/logs /tmp/nginx-sim/tmp

# 1) 把线上配置改成监听 8081，作为沙箱站点
sed -e 's/listen 80 default_server;/listen 8081;/' \
    -e 's/listen \[::\]:80 default_server;/listen [::]:8081;/' \
    deploy/zero-to-tech.conf > /tmp/nginx-sim/site.conf

# 2) 沙箱主配置：所有路径都落在 /tmp
cat > /tmp/nginx-sim/nginx.conf <<'EOF'
worker_processes 1;
pid /tmp/nginx-sim/nginx.pid;
error_log /tmp/nginx-sim/logs/error.log;
events { worker_connections 64; }
http {
    include /etc/nginx/mime.types;
    access_log /tmp/nginx-sim/logs/access.log;
    client_body_temp_path /tmp/nginx-sim/tmp;
    include /tmp/nginx-sim/site.conf;
}
EOF

# 3) 校验 → 启动 → 真实请求 → 停止
nginx -t -p /tmp/nginx-sim -c /tmp/nginx-sim/nginx.conf
nginx    -p /tmp/nginx-sim -c /tmp/nginx-sim/nginx.conf
curl -sS -D- -o /dev/null http://127.0.0.1:8081/
nginx -p /tmp/nginx-sim -c /tmp/nginx-sim/nginx.conf -s stop
```

要点：沙箱配置里 `pid`、`error_log`、**`access_log`**、各种 `*_temp_path` 都必须指向 `/tmp` 下，否则普通用户写不进 `/var/log/nginx`、`/run/nginx.pid`，会启动失败。这里最容易漏的是 `access_log` —— 不写它时 nginx 默认去 `/var/log/nginx/access.log`，同样权限不足。（我实操时就踩过：启动失败但 `error_log` 里空无一字，因为错误输出到了 stderr。）

本次沙箱实测结果：

```
GET /            → 200  text/html; charset=utf-8
GET /style.css   → 200  text/css
GET /script.js   → 200  application/javascript
GET /.git/config → 403（隐藏文件已屏蔽）
首页响应体 vs index.html → 逐字节一致
```

### 1.5 停用 default、启用新站点

```bash
sudo install -m 0644 deploy/zero-to-tech.conf /etc/nginx/sites-available/zero-to-tech  # 装配置
sudo rm -f /etc/nginx/sites-enabled/default                                            # 只删软链，正文保留
sudo ln -sfn /etc/nginx/sites-available/zero-to-tech /etc/nginx/sites-enabled/zero-to-tech
```

（这三行就是 `deploy/apply.sh` 干的活，详见附录 A。用脚本跑可省掉重启顺序出错的风险。）

### 1.6 校验 + 平滑加载

```bash
sudo nginx -t             # 必须成功才能 reload；普通用户跑会因 pid/日志无权限报 emerg
sudo systemctl reload nginx   # 平滑加载：旧 worker 处理完存量请求再退出，不断连
# 不要用 restart，没必要中断服务
```

### 1.7 自检

```bash
curl -I http://127.0.0.1/                       # 200 + Content-Type: text/html; charset=utf-8
for f in style.css script.js; do
  curl -s -o /dev/null -w "$f -> %{http_code}\n" "http://127.0.0.1/$f"
done
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1/.git/config   # 期望 403
tail -f /var/log/nginx/error.log                # 有 403/404 立刻能看
```

### 1.8 回滚

```bash
sudo bash deploy/rollback.sh
# 等价于：rm 本站软链 → 恢复 default 软链 → nginx -t → reload
```

回滚成本极低，是因为**我们没改任何系统自带文件的内容**，只增删了 `sites-enabled/` 里的软链。这是方案 B 相对方案 A（直接改 `default` 的 `root`）的主要好处。

---

## 2. 关键目录与文件

```
/etc/nginx/
├── nginx.conf                 # 主配置：全局设置 + 用 include 拉起下面的站点
├── mime.types                 # 扩展名 → Content-Type 映射表
├── conf.d/*.conf              # 第三方软件丢进来的配置（本机为空）
├── snippets/                  # 可复用的配置片段（fastcgi-php.conf、snakeoil.conf 等）
├── sites-available/           # 【所有】站点定义，写了不等于启用
│   ├── default                #   nginx 自带的默认站点（root /var/www/html）
│   └── zero-to-tech           #   本次新建（第 3 节）
└── sites-enabled/             # 【真正生效】的站点，只放指向 sites-available 的软链
    └── zero-to-tech -> ../sites-available/zero-to-tech

/var/log/nginx/access.log      # 访问日志（每个请求一行，含状态码）
/var/log/nginx/error.log       # 错误日志（配置错误、403/404 原因都在这）
/run/nginx.pid                 # master 进程 PID 文件；systemctl / -s reload 靠它找进程
/var/www/html/                 # Ubuntu 默认站点根目录（本次被"让位"）
/usr/share/nginx/modules/      # 动态模块（.so），由 modules-enabled/*.conf 加载
```

### 2.1 `nginx.conf` 是怎么把这些串起来的

精简后的骨架（本机 `/etc/nginx/nginx.conf`）：

```nginx
user www-data;                 # worker 进程以谁的身份跑 → 决定它能读哪些文件
worker_processes auto;
pid /run/nginx.pid;            # 主进程 PID 写这里
include /etc/nginx/modules-enabled/*.conf;

events { worker_connections 768; }

http {
    sendfile on;
    include /etc/nginx/mime.types;      # 没有它，css/js 会变成 octet-stream 被下载
    default_type application/octet-stream;
    access_log /var/log/nginx/access.log;
    error_log  /var/log/nginx/error.log;
    gzip on;

    include /etc/nginx/conf.d/*.conf;   # ← 站点从这两行进来
    include /etc/nginx/sites-enabled/*;
}
```

所以 **`sites-enabled/` 才是生效入口**，`sites-available/` 只是"候选池"。nginx 眼里没有软链的概念，`include sites-enabled/*` 就是把每个文件当配置文本读进来 —— 因此一个文件里可以有多个 `server {}`，也可以像本次一样，一个文件一个站点。

### 2.2 `sites-available` / `sites-enabled` 这种两段式设计

这是 Debian/Ubuntu 打包惯例（不是 nginx 要求）：

- `sites-available/`：写好的站点都堆这，随便加，不影响线上。
- `sites-enabled/`：只放软链，`ln -s` 等于启用，`rm` 等于停用 —— **启停操作永远不会破坏配置正文**。

对比两种启停写法：

| 做法 | 效果 | 风险 |
|---|---|---|
| `rm sites-enabled/default`（仅软链） | 停用，正文完好 | 低，`ln -s` 即恢复 |
| 改 `sites-available/default` 的 `root` | 停用 + 破坏原样 | 高，忘记备份就回不去 |

### 2.3 为什么删掉 default 是必须的

```
nginx: [emerg] a duplicate default server for 0.0.0.0:80
```

同一个 `IP:端口` 上**只允许一个 `default_server`**。`default` 站点已经占了 `listen 80 default_server`，新站点也要做"兜底主页"，所以就冲突了。两条路：

1. 把 `default` 的 `default_server` 关键字去掉（要改正文）；
2. 直接停用 `default` 软链（本次选择，改正文的事完全绕过）。

---

## 3. 逐行读懂站点配置（第 1 阶段：纯静态版）

> ⏭️ **本文档分两个阶段。** 第 3~7 节是「纯静态 HTML」阶段的成果（`root` 指向项目目录、`try_files =404`）。
> 项目改用 React + Vite 之后，配置发生了几处关键变化，见 **第 9 节**。
> 两版的 `location` 匹配规则、"`expires` 与 `add_header Cache-Control` 二选一"的结论仍然通用。

`/etc/nginx/sites-available/zero-to-tech`：

```nginx
server {
    listen 80 default_server;
    listen [::]:80 default_server;

    server_name _;

    root /home/wyx/zero-to-tech;
    index index.html;
    charset utf-8;

    location / {
        try_files $uri $uri/ =404;
    }

    location ~* \.(css|js|png|jpe?g|gif|svg|ico|webp|woff2?|ttf)$ {
        expires 1h;
    }

    location ~ /\. {
        deny all;
    }
}
```

| 指令 | 含义 | 不写/写错会怎样 |
|---|---|---|
| `server { }` | 一个虚拟主机（virtual host）的定义块 | — |
| `listen 80 default_server` | 在 IPv4 的 80 端口监听，并声明"当请求的 Host 匹配不到任何 `server_name` 时，交给我" | 不写 `default_server`：用 IP/`localhost` 直接访问时会落到别处（谁标了 default_server 就去谁那） |
| `listen [::]:80` | 同上，IPv6。`[::]` 是 IPv6 通配地址，等价于 v4 的 `0.0.0.0` | 只写 v4：`curl http://[::1]/` 会连不上 |
| `server_name _;` | 占位名，`_` 是社区惯例的"无效域名"，表示不绑定具体域名 | 不写也可以用，`_` 只是让意图清晰 |
| `root /home/wyx/zero-to-tech;` | 文档根：URL 路径直接拼在这个目录后面（`/style.css` → `/home/wyx/zero-to-tech/style.css`） | 拼错 → 404；无读权限 → 403 |
| `index index.html;` | 请求的是目录时（如 `/`），依次找这些文件作为响应 | 不写默认是 `index.html`；若目录里没有则 403 |
| `charset utf-8;` | 在 `Content-Type` 后追加 `; charset=utf-8` | 不写：`text/html` 无 charset，个别场景中文乱码 |
| `location / { }` | 匹配所有以 `/` 开头的请求（最长前缀匹配的兜底） | 无任何 location 时 nginx 会用继承的默认行为，可控性差 |
| `try_files $uri $uri/ =404;` | 依次尝试：①路径对应的**文件**是否存在 ②对应的**目录**是否存在（存在则走 index）③都不行返回 404 | 常见替代是 `index.html`（SPA 单页应用回退）。本页不需要，静态多页站点用 `=404` 更符合预期 |
| `location ~* \.(css\|js\|...)$ { }` | `~*` 表示**正则匹配、忽略大小写**（`~` 是区分大小写）。`\.` 是转义的点，`$` 表示 URL 以此结尾 | 不转义写成 `.`：会匹配任意字符，`/xcss` 也被当成 css 缓存 |
| `expires 1h;` | 给响应加 `Expires` 头 + `Cache-Control: max-age=3600`，让浏览器缓存 1 小时 | 不写：nginx 不发缓存头，浏览器靠启发式缓存，行为不可预测 |
| `location ~ /\. { deny all; }` | 正则匹配路径中带 `/.` 的请求（`/.git/config`、`/.env`），一律 403 | 不写：`/home/wyx/zero-to-tech/.git/` 会被直接下载 —— **源码库泄露**，这是把网站放在 git 仓库目录里最典型的坑 |

### 3.1 `location` 的匹配优先级（必须记牢）

```
1. location = /exact      ← 完全相等，命中即用，立刻结束
2. 前缀匹配，记住"最长"的那个
     └ 若最长前缀带 ^~  → 直接用，跳过正则
3. 正则匹配 ~ / ~*，按配置里出现的先后顺序，第一个命中即用
4. 都不中 → 用第 2 步记住的最长前缀
```

拿本配置验证两个真实请求：

| 请求 | 走哪条 | 原因 |
|---|---|---|
| `/style.css` | 第 3 条：css 正则 | 正则按顺序，css 那条先命中 → 走缓存分支 |
| `/.git/config` | 第 3 条：`~ /\.` | css 正则不匹配，接着 `~ /\.` 命中 → 403 |
| `/` | 第 4 条：`location /` | 无正则命中 → 回到最长前缀 `/` |

### 3.2 一个真实踩到的细节：重复的 `Cache-Control`

最初配置写的是：

```nginx
expires 1h;
add_header Cache-Control "public";     # ← 多余
```

实测响应头里出现了**两个** `Cache-Control`：

```
Expires: Sun, 06 Dec 2026 13:09:58 GMT
Cache-Control: max-age=3600      ← expires 自动加的
Cache-Control: public            ← add_header 又加的一个
```

语法合法（HTTP 允许多个 `Cache-Control`，浏览器会合并处理），但语义重复、容易被误读。**结论：`expires` 已经负责发 `Cache-Control`，就别再手工 `add_header Cache-Control`。** 删掉后实测只剩 `Cache-Control: max-age=3600`。

---

## 4. `nginx -t` 与 `reload` 到底做了什么

### 4.1 为什么普通用户跑 `nginx -t` 会失败

```
nginx: [alert] could not open error log file: /var/log/nginx/error.log (13: Permission denied)
nginx: [warn]  the "user" directive makes sense only if the master runs with super-user privileges
nginx: [emerg] open() "/run/nginx.pid" failed (13: Permission denied)
```

`nginx -t` **会真的去打开日志文件、读写 pid 文件**，因为它要按 master 的启动路径完整预演一遍。普通用户没权限写 `/var/log/nginx`、`/run/nginx.pid`，于是报错。注意两种日志级别别混为一谈：

- `[warn]` / `[alert]`：只是提醒，语法仍然 ok；
- `[emerg]`：致命，`test failed`。

所以校验配置**必须 `sudo nginx -t`**。沙箱里用 `-p` 改 prefix、把日志路径指到 `/tmp`，就能以普通用户身份校验——这也是沙箱能跑通的原因。

### 4.2 `reload` 为什么不掉线

```
root   nginx: master        ← 读配置、管 worker
www-data nginx: worker 1..N ← 真正处理连接
```

`systemctl reload nginx` = `nginx -s reload` = 给 master 发 `HUP` 信号：

1. master 重新解析配置，**先校验，失败则保持旧配置运行**（所以 `reload` 比 `restart` 安全）；
2. 起一批新 worker 用新配置；
3. 旧 worker 停止接受新连接，把手上存量请求处理完再退出。

因此 `reload` 期间连接不中断；而 `restart` 会杀掉所有 worker，短暂 502/连接拒绝。

---

## 5. 权限：为什么 `/home/wyx/...` 里的文件 nginx 能读到

worker 以 `www-data` 身份运行，所以要按这个身份去审一遍**路径上的每一级目录**（Linux 的 DAC 规则：目录必须有 `x` 才能进入，有 `r` 才能列目录；文件有 `r` 才能读）：

```
/                       root:root   755  x→ok
/home                   root:root   755  x→ok
/home/wyx               wyx:wyx     755  x→ok   ← 如果是 700，nginx 直接 403
/home/wyx/zero-to-tech  wyx:wyx     775  x→ok
  index.html            wyx:wyx     664  r→ok
  style.css / script.js wyx:wyx     664  r→ok
```

三个常被忽略的点：

1. **家目录 700 是默认值（部分发行版/加固配置）**，此时 nginx 报 403 而 error.log 里是 `Permission denied`，跟"文件权限明明是对的"矛盾，其实错在 `/home/wyx` 这一级。
2. `www-data` 读文件即可，**不需要写权限**（写只有上传/动态场景才需要）。
3. 若 `error.log` 里是 `(13: Permission denied)` 且路径指向 `\.git` 之类，那是我们的 `deny all` 生效（403 属预期，不是故障）。

还有一个"隐藏权限层"：**SELinux / AppArmor**。本机 `aa-status` 无 nginx profile，所以 `/home` 路径不受限；在 CentOS/SELinux 上同样配置会 403，需要 `chcon -t httpd_sys_content_t`。这正是勘察阶段要查 `aa-status` 的原因。

---

## 6. 排查速查表

| 现象 | 最可能原因 | 查什么 |
|---|---|---|
| `nginx -t` 报 `duplicate default server` | 两个站点都写了 `default_server` | `grep -rn default_server /etc/nginx/sites-enabled/` |
| 访问仍是 nginx 欢迎页 | default 站点没停用 / reload 没生效 | `ls -l /etc/nginx/sites-enabled/`；`systemctl status nginx` |
| 403 | 目录缺 `x`、缺 `index.html`、或命中 `deny all` | `namei -l <路径>`；`tail /var/log/nginx/error.log` |
| 404 | `root` 拼错，或 `try_files` 找不到文件 | `curl -I` 看状态码；`ls` 核对路径大小写 |
| css/js 被当文件下载或 MIME 错 | 缺 `include mime.types;` | `curl -I` 看 `Content-Type` |
| 中文乱码 | 缺 `charset utf-8;` 且页面没 meta charset | `curl -I` 看有无 `charset` |
| 改了配置没变化 | 只改了 `sites-available` 没 reload；或浏览器缓存 | `sudo nginx -t && sudo systemctl reload nginx`；Ctrl+Shift+R |
| `403` 但 error.log 干净 | 请求没到 nginx（端口/防火墙/别的服务占着 80） | `ss -ltnp \| grep :80` |
| **白屏，控制台报 MIME / 语法错** | `root` 指着源码目录，发出了 `.jsx` | `curl -I /src/main.jsx`，若是 200 就是这种情况 |
| **刷新子路径 404，但点导航正常** | history 路由 + 无 SPA 回退（本项目有意如此） | `curl -o /dev/null -w '%{http_code}' /text-lab` |
| **发了新版，部分用户还是旧的** | `index.html` 被缓存了 | `curl -I /` 看 `Cache-Control` 是否 `no-cache` |
| **改了代码但线上没变** | 忘了 `npm run build`（`dist/` 不入库） | `ls -l dist/assets/` 看 hash 是否变了 |

---

## 7. 站点放 `/var/www/html` 还是放项目目录？

| | `/var/www/html`（惯例） | 项目目录 `/home/wyx/...`（本次） |
|---|---|---|
| 优点 | 权限/备份/迁移心智负担低；不掺个人家目录权限 | 改完文件刷新即见，和代码同仓，适合学习与联调 |
| 缺点 | 每次发布要同步一份 | 依赖家目录 `x` 权限；`.git` 等敏感文件需显式屏蔽 |
| 建议 | 生产/多站点 | 开发学习（本场景），上线前改成部署目录或做 rsync |

更规范的做法是**配置与内容分离**：`sites-available` 里写 `root`，内容目录只负责放文件，二者通过 `root` 解耦——换目录只需改一行并 reload。

---

## 8. 进阶路线（下一步可玩什么）

1. **域名**：`server_name learn.local;` + `echo "127.0.0.1 learn.local" | sudo tee -a /etc/hosts`，体会 `server_name` 的作用（此时连 `default_server` 都不用了）。
2. **HTTPS**：`listen 443 ssl;` + 自签证书（`openssl req -x509 -newkey rsa:2048 -nodes -keyout k.pem -out c.pem -days 365 -subj "/CN=localhost"`），配完 `curl -k https://localhost/` 能看到 TLS 握手。
3. **反向代理**：`location /api/ { proxy_pass http://127.0.0.1:3000/; }`，一个前端静态 + 一个后端服务同域。
4. **SPA 回退**：`try_files $uri $uri/ /index.html;`，对比这次 `=404` 的差异。
5. **gzip 生效**：全局已 `gzip on;` 但没配 `gzip_types`，所以只有 html 被压缩；加 `gzip_types text/css application/javascript;` 后用 `curl -H 'Accept-Encoding: gzip' -I` 看 `Content-Encoding`。
6. **访问日志分析**：`awk '{print $9}' access.log | sort | uniq -c` 统计状态码分布。

---

## 9. 第 2 阶段：项目升级为 React + Vite 之后

第 3~7 节的配置有一个隐含前提：**磁盘上的文件就是网站**。
引入 Vite 之后这个前提不成立了，旧配置会直接白屏。这一节记录变化的全过程。

### 9.1 症状：白屏 + 刷新 404

换框架后什么都没改，线上却是白底一片。三个实测证据：

| 请求 | 期望 | 实际 |
|---|---|---|
| `GET /` | 渲染页面 | 200，但返回的是**项目根**的 `index.html`（里面写 `<script src="/src/main.jsx">`）|
| `GET /src/main.jsx` | — | 200 `application/octet-stream` |
| `GET /text-lab` | 200 | **404** |

两个独立的错因，必须分开看：

1. **白屏** = 服务端把 **JSX 源文件**当静态文件发出去了。浏览器拿到 `type=module` 的 `.jsx`，既不认识 JSX 语法，Content-Type 也不对，所以不执行。**Vite 项目必须发构建产物，不能发源码。**
2. **404** = 前端路由是「假路径」。`useRoute` 用 `history.pushState` 把 `/text-lab` 写进地址栏，但磁盘上从没有这个文件。**刷新 = 浏览器真的向服务器请求 `/text-lab`**，服务器找不到 → 404。

### 9.2 心智模型：URL 不再对应源码

```
静态阶段：   磁盘文件 = URL
            /style.css  →  zero-to-tech/style.css

Vite 阶段：  构建产物 = 站点
            URL  →  dist/ 里的文件
```

源码里 `index.html` 只是一张**入口模板**，它的 `<script src="/src/main.jsx">` 是给 Vite 看的，不是给浏览器看的。构建时 Vite 会沿这条链把整棵模块图打包，生成一份浏览器能直接跑的东西：

```
项目根/index.html          (源码，含 /src/main.jsx)
      │  npm run build
      ▼
dist/index.html            (产物：含 /assets/index-DIBa75ql.js)
dist/assets/index-DIBa75ql.js
dist/assets/index-CoFKMB_z.css
```

所以第 2 阶段唯一的根本改动是：**`root` 指向 `dist/`，而不是项目根。**

### 9.3 构建产物里的 hash 文件名是什么意思

规则就写在 Vite 源码里（`node_modules/vite/dist/node/chunks/node.js`）：

```js
assetFileNames: "[name]-[hash].[ext]"      // → index-DIBa75ql.js
```

**hash 是内容指纹**，内容不同则名字必不同。实测（往产物末尾加一行注释）：

| 文件 | sha256 前 16 位 |
|---|---|
| `index-DIBa75ql.js` 原样 | `604896e67376108f` |
| 同一文件加一行注释 | `45abacd066510d2d` |

得到一条可依赖的不变式：

> **同名文件的内容永远不变；内容一变，URL 必变。**

这就是「长缓存」的根基。

### 9.4 为什么 `assets/` 能缓存一年，`index.html` 必须不缓存

`index.html` 是唯一的**没 hash 的文件**，它是「入口清单」：

```html
<script src="/assets/index-DIBa75ql.js"></script>
<link rel="stylesheet" href="/assets/index-CoFKMB_z.css">
```

两种文件的性质完全相反：

| | 文件名 | 内容 | 缓存策略 | 理由 |
|---|---|---|---|---|
| `assets/index-<hash>.*` | 随内容变 | 永不变 | `max-age=31536000, immutable` | 名字唯一，不会拿到旧内容 |
| `index.html` | **固定** | 每次都变 | `no-cache` | 名字固定，缓存了就拿不到新清单 |

**先推演 `index.html` 被缓存一年会发生什么**：

```
用户本地缓存着 12-06 的 index.html，里面写 index-DIBa75ql.js
12-08 你发布新版 → dist 里只剩 index-A9f2Kv3p.js
用户打开网站 → 读缓存里的旧 index.html → 请求 index-DIBa75ql.js
     → 服务器上已删 → 404 → 白屏
```

这是最典型的线上事故：代码没问题、部署也没问题，用户就是白屏；强刷能好、第二天又坏。所以策略必须反向：

```
index.html   →  no-cache           每次向服务器验证，拿到最新清单
assets/*     →  1 年 immutable     名字唯一，随便存
```

两个概念澄清：

- **`no-cache` 不是「不缓存」**，而是「可以存，但每次使用前必须向服务器验证」。配合 ETag，没变就 304，省流量。真正完全不存是 `no-store`。
- **`immutable`** 更进一步：连条件请求都省了，浏览器直接读本地，零往返。前提是文件名真的随内容变（hash 保证了这点）。

实测响应头：

```
GET /              → Cache-Control: no-cache
GET /assets/x.js   → Cache-Control: public, max-age=31536000, immutable
```

### 9.5 关掉 SPA 回退：主动选择 404

常见做法是加一行 `try_files $uri $uri/ /index.html;`，让所有找不到的路径都回退到首页，由前端 JS 决定显示哪一页。
**本项目刻意不这么做**，`location /` 保持 `=404`。

实测行为（沙箱 8099 端口 + 真实 `dist/`）：

| 请求 | 状态 | 说明 |
|---|---|---|
| `/` | 200 | 命中目录 → `index.html` |
| `/index.html` | 200 | 直接命中 |
| `/text-lab` | **404** | 磁盘无此文件，不回退 |
| `/text-lab/abc/def` | **404** | 同上 |
| `/src/main.jsx` | **404** | 源码不在 `dist/` 里，天然不可访问 |
| `/assets/index-*.js` | 200 `immutable` | 静态资源正常 |
| `/.git/config` | 403 | `deny all` 兜底 |

**这个选择的教学价值正好在于「能看见问题」**：

- 点导航进 `/text-lab` → 正常显示，因为**没有发请求**，是 JS 换的页面；
- 在 `/text-lab` 按 F5 → **404**。

这一对比把 history 路由的本质代价暴露出来：**服务端不知道 `/text-lab` 这个 URL 该返回什么**。真实项目为了修它才加 SPA 回退，或者用 SSG / Next.js 做预渲染。先看着 404，比一上来就抄回退配置更能理解它为什么存在。

> 副作用要顺带知道：没有回退，`/src/main.jsx` 这类源码路径也返回 404 而不是内容泄露，反而更安全。

### 9.6 第 2 阶段的完整配置

`deploy/zero-to-tech.conf`（权威版本在仓库里，这里只讲解）：

```nginx
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name _;

    root /home/wyx/zero-to-tech/dist;   # ① 指向构建产物
    index index.html;
    charset utf-8;

    gzip on;                             # ② 压缩：JS 229KB → 75KB
    gzip_types text/css application/javascript application/json image/svg+xml;
    gzip_min_length 1024;

    location / { try_files $uri $uri/ =404; }        # ③ 不回退

    location = /index.html {                          # ④ 清单不缓存
        add_header Cache-Control "no-cache";
    }

    location /assets/ {                               # ⑤ hash 资源长缓存
        add_header Cache-Control "public, max-age=31536000, immutable";
        access_log off;
    }

    location ~ /\. { deny all; }
}
```

与第 1 阶段（第 3 节）相比，只有四处变化：

| # | 变化 | 原因 |
|---|---|---|
| ① | `root` 项目根 → `dist/` | 只能发构建产物 |
| ② | 新增 `gzip_types` | 全局 `gzip on` 默认只压 html |
| ③ | `try_files` 保持 `=404` | 有意关闭回退 |
| ④⑤ | 删除旧的 `\.(css\|js\|...)$` 正则缓存块，改 `location /assets/` | 产物只有 `/assets/` 下带 hash 的文件，正则块已无用 |

**gzip 实测收益**（本地真实产物）：

| 文件 | 原始 | gzip 后 | 压缩率 |
|---|---|---|---|
| `index-DIBa75ql.js` | 229,893 B | 74,688 B | 67% |
| `index-CoFKMB_z.css` | 5,518 B | 1,808 B | 67% |

curl 验证：`curl -H 'Accept-Encoding: gzip' -D- -o /dev/null http://127.0.0.1/assets/index-DIBa75ql.js | grep content-encoding`

### 9.7 发布流程

```bash
npm run build                 # 生成 dist/，资源文件名带新 hash
sudo bash deploy/apply.sh     # 装配置 + nginx -t + reload + 自检（幂等）
```

要点：

- `.gitignore` 已忽略 `dist/`，**产物不入库**。所以每次发布都得先构建；服务器上没有 Node 时，改成本地构建后同步产物（`rsync -a --delete dist/ user@host:/var/www/zero-to-tech/`），nginx 的 `root` 指向那个目录。
- 因为 `index.html` 是 `no-cache`、资源是 hash 名，**发布后用户不需要强刷**：新清单带来新资源地址。这正是 hash 设计要解决的问题。
- `dist/` 位于 `/home/wyx/` 下，权限要求与第 5 节完全相同（各级目录需要 `x`，文件需要 `r`）。

### 9.8 踩坑复现：`expires` + `add_header Cache-Control` 重复

同一个坑踩了两次。第 2 阶段最初写的是：

```nginx
location /assets/ {
    expires 1y;
    add_header Cache-Control "public, immutable";   # ← 多余
}
```

实测发出**两个** `Cache-Control`：

```
Cache-Control: max-age=31536000        ← expires 加的
Cache-Control: public, immutable       ← add_header 加的
```

浏览器会把两个头合并，结果能用，但语义重复。**结论（两次踩坑后定死）**：`expires` 与 `add_header Cache-Control` 二选一；需要组合值时只用一个 `add_header` 写完整。

### 9.9 自检脚本怎么保证「真生效」

`deploy/apply.sh` 第 7 步不只看状态码 200，而是逐项断言：

```
/                            -> 200  ✅ 入口
/text-lab                    -> 404  ✅ 前端路由无回退（设计如此）
/src/main.jsx                -> 404  ✅ 源码不应可访问
首页含 #root 挂载点           ✅
index.html 引用的每个资源      -> 200  ✅（自动解析 hash 文件名，不写死）
Cache-Control: /             -> no-cache                         ✅
Cache-Control: assets        -> public, max-age=31536000, immutable ✅
```

两个设计点：

1. **不写死 `index-DIBa75ql.js`**，而是从 `dist/index.html` 里正则提取 `"/assets/..."` 再逐个断言。这样每次发版 hash 变了脚本不用改。
2. **断言失败必须能失败**。我做过反向测试：把 `=404` 故意改成 `/index.html`（开了回退），自检立刻红：

   ```
   /text-lab      -> 200  ❌ 期望 404  前端路由无回退，应为 404（设计如此）
   /src/main.jsx  -> 200  ❌ 期望 404
   自检失败 ❌ 退出码=1
   ```

   一个永远绿的检查等于没有检查。

**过程中修掉的一个真 bug**：`assert()` 最初把响应体都写到同一个临时文件，导致后面检查首页内容时读到的是上一个请求的 body，误报「首页内容异常」。正确做法是每次用独立临时文件，或在做覆盖性请求前先取好需要检查的响应体。

---

## 10. 第 3 阶段：项目升级为 Next.js 16（静态导出 + 反向代理两套方案）

Next.js 与 Vite 的根本区别：**Vite 只产出文件，Next.js 默认还包含一个服务器**。所以部署方式出现了分叉，本节两套都记录，当前采用静态导出。

### 10.1 先搞清楚：Next.js 有两种部署形态

打开 `node_modules/next/dist/docs/app/getting-started/deploying.md`，官方给出的选项：

| 部署形态 | 需要常驻 Node 进程 | 功能支持 | 本项目状态 |
|---|---|---|---|
| **Node.js 服务器**（`next start`） | 是 | 全部 | 备选，见 10.7 |
| **静态导出**（`output: 'export'`） | 否 | 受限（无服务端功能） | **当前采用** |

本项目只有两个纯展示页面，没有 API 路由、Server Actions、动态路由，静态导出完全够用，而且部署方式可以延续前两个阶段的思路：**nginx 直接服务一个目录**。

### 10.2 两个阶段的心智模型对比

```
Vite 阶段：    npm run build → dist/      → nginx root 指向 dist/
Next 静态：    npm run build → out/       → nginx root 指向 out/
Next Node：    npm run build → .next/     → next start 常驻 → nginx proxy_pass 过去
```

前两种是「nginx 读文件」，第三种是「nginx 转发请求」。这是 nginx 的两种角色：**Web 服务器** vs **反向代理**。

### 10.3 静态导出怎么配

`next.config.mjs`：

```js
const nextConfig = {
  output: "export",       // 构建为纯静态文件，输出到 out/
  trailingSlash: true,    // 见 10.5，解决 /text-lab 问题
};
```

`npm run build` 的产物（与 Vite 的 `dist/` 对比）：

```
out/
├── index.html                    ← /
├── text-lab/
│   └── index.html                ← /text-lab（trailingSlash: true 时）
├── 404.html                      ← Next.js 自己的 404 页面
├── text-lab.txt、__next.*.txt    ← 客户端导航用的数据（RSC payload）
└── _next/static/chunks/*.js|css  ← 带 hash 的资源（同 Vite 的 assets/）
```

**关键差异 1：路由是真实的 HTML 文件。** Vite 版只有一张 `index.html`，`/text-lab` 靠 JS 在浏览器里切换；Next.js 则为每条路由预渲染一个 HTML。这就是「预渲染」：用户收到的首屏 HTML 已经包含完整内容。

**关键差异 2：自带 404.html。** 不需要自己写 404 页面。

**关键差异 3：多出 `.txt` 文件。** 这是 React Server Components 的载荷，点击 `<Link>` 时浏览器会去取它来实现客户端导航。nginx 必须能正常返回这些文件，否则点击导航会失败。

### 10.4 nginx 配置

```nginx
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name _;

    root /home/wyx/zero-to-tech/out;       # ① 指向 out/，不是 dist/
    index index.html;
    charset utf-8;

    gzip on;
    gzip_types text/css application/javascript application/json image/svg+xml text/plain;
    gzip_min_length 1024;

    location / {
        add_header Cache-Control "no-cache";
        try_files $uri $uri/index.html $uri.html =404;    # ②
    }

    location /_next/static/ {                              # ③ hash 资源长缓存
        add_header Cache-Control "public, max-age=31536000, immutable";
        access_log off;
        try_files $uri =404;
    }

    error_page 404 /404.html;                              # ④ 用 Next.js 的 404
    location = /404.html {
        internal;
        add_header Cache-Control "no-cache";
    }

    location ~ /\. { deny all; }
}
```

| # | 要点 | 说明 |
|---|---|---|
| ① | `root` 指向 `out/` | 和 Vite 阶段指 `dist/` 同理：只发产物，不发源码 |
| ② | `try_files` 的四个参数 | 见下方 10.5，这是本阶段最关键的一行 |
| ③ | 资源目录从 `/assets/` 变成 `/_next/static/` | Next.js 的默认资源路径，文件名同样带 hash，缓存策略照搬 |
| ④ | `error_page 404 /404.html` + `internal` | 返回 Next.js 渲染好的 404 页，状态码仍是 404；`internal` 防止用户直接访问 `/404.html` |

缓存策略和第 9 节完全一致：**HTML `no-cache`，hash 资源 `immutable`**。仍然遵守「`expires` 与 `add_header Cache-Control` 二选一」。

### 10.5 `/text-lab` 问题：三次迭代才做对

需求是：`/text-lab` 直达和刷新都要 **200**，未知路径仍然 **404**。这一行 `try_files` 迭代了三次：

**迭代 1：`try_files $uri $uri.html $uri/ =404;`**（`trailingSlash` 默认 false，产物是 `text-lab.html`）

| 请求 | 结果 | 问题 |
|---|---|---|
| `/text-lab` | 200 ✅ | `$uri.html` 命中 |
| `/text-lab/` | **403** ❌ | 目录 `text-lab/` 存在但没有 `index.html`，nginx 拒绝列目录 |

**迭代 2：加 `trailingSlash: true`**，产物变成 `text-lab/index.html`。

| 请求 | 结果 | 问题 |
|---|---|---|
| `/text-lab/` | 200 ✅ | 目录 + `index` 命中 |
| `/text-lab` | **301** ❌ | `$uri/` 命中目录后，nginx 自动重定向到带斜杠版本 |

301 并不算错（浏览器会跟上），但多一次往返，而且和「直达要 200」的预期不符。

**迭代 3：`try_files $uri $uri/index.html $uri.html =404;`**（最终方案）

把 `$uri/` 换成 `$uri/index.html`：直接检查目录下的 `index.html` 文件，nginx 把它当普通文件返回，**不触发目录重定向**。

| 请求 | 结果 | 原因 |
|---|---|---|
| `/` | 200 | `$uri/` 不在列表里，但 `index` 指令处理根路径 |
| `/text-lab` | **200** ✅ | `$uri/index.html` → `text-lab/index.html` |
| `/text-lab/` | **200** ✅ | `$uri` 规范化后同上 |
| `/text-lab/index.txt` | 200 | `$uri` 直接命中文件 |
| `/no-such-route` | **404** ✅ | 四个候选都不存在 → `=404` → `error_page` → Next.js 404 页 |

保留 `$uri.html` 是为了兼容 `trailingSlash: false` 的产物形态，两种构建方式这份配置都能用。

**两条经验**：

1. `try_files` 里 `$uri/` 的语义是「这是目录」，命中后会走 `index` 指令，而目录 URL 没有尾斜杠时 nginx 会 **301**。想避免重定向就直接写 `$uri/index.html`。
2. 带斜杠和不带斜杠是两个不同的 URL，**测试时必须两个都测**。我在自检脚本里把 `/text-lab` 和 `/text-lab/` 列为两条独立断言。

### 10.6 发布流程与自检

```bash
npm run build                  # output: "export" → out/
sudo bash deploy/apply.sh      # 检查 out/ → 装配置 → nginx -t → reload → 自检
```

`apply.sh` 相比 Vite 阶段的变化：

- 前置检查改为 `out/index.html`、`out/text-lab/index.html`、`out/text-lab/index.txt`、`out/404.html`、`out/_next/static/`。
- 断言 `/text-lab` **和** `/text-lab/` 都是 200；`/definitely-not-a-route` 是 404，且响应体包含 Next.js 404 页面的文案。
- 资源路径的正则从 `/assets/` 改为 `/_next/static/`，仍然从 HTML 里动态提取，不写死 hash。

沙箱实测（8096 端口 + 真实 `out/`）：全部 ✅。

### 10.7 备选方案：Node 生产服务 + nginx 反向代理（完整记录）

当项目需要 API 路由、Server Actions、中间件、ISR 等**服务端能力**时，静态导出不可用，必须走这条路。

#### 第 1 步：构建配置

`next.config.mjs` **不能有** `output: "export"`（这是硬性限制，见下方踩坑）。

#### 第 2 步：nginx 改成反向代理

`deploy/zero-to-tech-proxy.conf`（已入库，未启用）：

```nginx
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name _;

    location / {
        proxy_pass http://127.0.0.1:3001;       # 转发给 Next.js
        proxy_http_version 1.1;

        proxy_set_header Host              $host;                    # 原始域名
        proxy_set_header X-Real-IP         $remote_addr;             # 真实客户端 IP
        proxy_set_header X-Forwarded-For   $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;                  # http / https

        proxy_set_header Connection "";     # 上游用 keepalive
        proxy_buffering off;                # 支持 Next.js 流式响应
        client_max_body_size 10m;
    }

    error_page 502 503 504 /50x.html;       # 后端挂了给个像样的页面
    location = /50x.html { root /usr/share/nginx/html; internal; }
}
```

**与静态方案的三个本质区别**：

| | 静态导出 | 反向代理 |
|---|---|---|
| nginx 的工作 | 自己读磁盘文件返回 | 把请求原样转给后端，把响应原样转回 |
| 有没有 `root` / `try_files` | 有，路由靠文件名 | **没有**，路由完全由 Next.js 决定 |
| 缓存头谁设置 | nginx 的 `add_header` | **Next.js 自己设置**，nginx 不要重复加 |

四个 `proxy_set_header` 的必要性：nginx 转发时，后端看到的连接来源是 `127.0.0.1`、Host 是 `127.0.0.1:3001`。如果应用要生成绝对 URL、记访问日志、判断 HTTPS，都必须靠这些头拿到真实信息。

`proxy_buffering off`：Next.js 的流式渲染（Suspense）会分块发送 HTML，nginx 默认攒满缓冲再发，会让流式失效。Next.js 官方文档也建议在自托管时关闭它。

#### 第 3 步：用 systemd 守护进程

手动 `npm run start` 有两个问题：终端关了进程就没了；崩溃后没人拉起来。生产环境必须交给 systemd。

`deploy/zero-to-tech.service`（已入库，未启用）：

```ini
[Unit]
Description=Next.js production server for zero-to-tech
After=network.target

[Service]
Type=simple
User=wyx                                   # 不用 root 跑应用
WorkingDirectory=/home/wyx/zero-to-tech
Environment=NODE_ENV=production
ExecStart=/path/to/node node_modules/next/dist/bin/next start -H 127.0.0.1 -p 3001
Restart=on-failure                          # 崩溃自动拉起
RestartSec=3
KillSignal=SIGTERM
TimeoutStopSec=20                           # 给在途请求 20 秒收尾

[Install]
WantedBy=multi-user.target                 # 开机自启
```

三个要点：

1. **`-H 127.0.0.1`**：只监听本机回环地址，外网无法绕过 nginx 直连 3001。这是反向代理架构的安全前提。
2. **`ExecStart` 用 node 的绝对路径**：systemd 的 `PATH` 很干净，`npm`/`node` 可能找不到。用 `command -v node` 查出路径写死。换机器要改。
3. **`Restart=on-failure` + `TimeoutStopSec`**：前者保证崩溃后 3 秒自动恢复；后者保证 `systemctl stop` 时给 Next.js 时间处理完正在进行的请求（官方建议 10~30 秒）。

#### 第 4 步：启用与验证

```bash
# 切换配置（去掉 output: "export"）并构建
npm run build

# 启动并设置开机自启
sudo cp deploy/zero-to-tech.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now zero-to-tech
curl -o /dev/null -w '%{http_code}\n' http://127.0.0.1:3001/text-lab     # 直连后端：200

# 切换 nginx 到代理配置
sudo install -m 0644 deploy/zero-to-tech-proxy.conf /etc/nginx/sites-available/zero-to-tech
sudo nginx -t && sudo systemctl reload nginx
curl -o /dev/null -w '%{http_code}\n' http://127.0.0.1/text-lab          # 经过 nginx：200

# 日常运维
systemctl status zero-to-tech          # 状态
journalctl -u zero-to-tech -f          # 日志
sudo systemctl restart zero-to-tech    # 重新构建后重启（静态文件在启动时读取）
```

端到端实测（Next 服务 3002 + 沙箱 nginx 8095）：

```
/                 → 200  Cache-Control: s-maxage=31536000          ← Next.js 自己设的
/text-lab         → 200
/no-such-route    → 404  响应体含 "This page could not be found"     ← Next.js 的 404 页
后端停掉后         → 502                                          ← error_page 兜底
```

### 10.8 验证过程中踩到的四个坑

**坑 1：`next start` 与 `output: "export"` 互斥。**

```
Error: "next start" does not work with "output: export" configuration.
Use "npx serve@latest out" instead.
```

我先用静态配置构建，再尝试 `next start` 验证代理方案，后端直接报错退出，nginx 返回 404。**配置和启动方式必须配套**：`output: 'export'` → nginx 读文件；无 export → `next start`。两者不能混用。

**坑 2：`distDir` 不能指向项目外的绝对路径。**

```
Read more: https://nextjs.org/docs/messages/invalid-dist-dir
```

想用 `/tmp/...` 做隔离构建行不通，`distDir` 必须在项目目录内（如 `.next-node-verify`）。

**坑 3：`next build` 会清空 `.next/`，正在运行的 `next dev` 随之失效。**

开发和生产**共用同一个 `.next/` 目录**。我在开发服务器运行时执行了 `npm run build`，3000 端口的 `next dev` 立刻失联，需要重启。**规律：先 build 再起 dev，或者让两者用不同的 `distDir`。**

**坑 4：自己清理了自己的备份。**

为验证代理方案临时改了 `next.config.mjs`，用 `cp` 做了备份；验证脚本末尾的清理命令 `rm -rf` 把备份一起删了，等 `trap` 想恢复时备份已不存在。结果项目配置一度停留在临时状态。所幸内容已知，已手动还原并重新构建验证。**教训：清理步骤要明确列出要删的东西，不要顺手删备份；破坏性操作前先确认恢复路径可用。**

### 10.9 怎么选：静态导出 vs Node 服务

| 问题 | 静态导出 | Node 服务 |
|---|---|---|
| 有 API 路由 / Server Actions？ | ❌ 不支持 | ✅ |
| 有中间件 / 请求头读取？ | ❌ | ✅ |
| 有动态路由且参数不可枚举？ | ❌ | ✅ |
| 纯展示页面、内容构建时确定？ | ✅ 最合适 | 可以但浪费 |
| 服务器资源占用 | 几乎为零（只有 nginx） | 常驻一个 Node 进程 |
| 运维复杂度 | 低：无进程、无日志、无 systemd | 高：进程守护、日志轮转、重启策略 |
| 出故障时 | 基本不会 | 后端崩了全站 502 |

**结论：能静态就静态，需要服务端能力再上 Node 服务。** 本项目当前属于前者。

---

## 附录 A：仓库里的 `deploy/` 目录

配置和脚本已随代码一起入库，**权威版本以文件为准**（本文档只讲解思路，避免两处内容漂移）：

```
deploy/
├── zero-to-tech.conf          # 当前生效：Next.js 静态导出（root 指向 out/，第 10.3~10.5 节）
├── zero-to-tech-proxy.conf     # 备选未启用：Node 生产服务的 nginx 反向代理（第 10.7 节）
├── zero-to-tech.service        # 备选未启用：systemd 单元，守护 next start（第 10.7 节）
├── apply.sh                    # 部署：检查 out/ → 装配置 → 停 default → 启用 → nginx -t → reload → 断言自检
└── rollback.sh                 # 回滚：删本站软链 → 恢复 default → reload
```

```bash
npm run build                  # 先构建产物（out/、dist/ 都不入库）
sudo bash deploy/apply.sh      # 部署（静态导出方案）
sudo bash deploy/rollback.sh   # 回滚
```

脚本核心逻辑（`deploy/apply.sh`）等价于这 8 行，其余都是检查、备份、自检和失败自动回滚：

```bash
install -m 0644 -o root -g root "$HERE/zero-to-tech.conf" /etc/nginx/sites-available/zero-to-tech
rm -f /etc/nginx/sites-enabled/default                          # 停用 default（只删软链）
ln -sfn /etc/nginx/sites-available/zero-to-tech /etc/nginx/sites-enabled/zero-to-tech
nginx -t || rollback                                            # 语法校验，失败即回滚
systemctl reload nginx || rollback                              # 平滑加载
```

两个工程化细节，值得记住：

1. **脚本用自身路径定位配置**，而不是用当前目录：
   ```bash
   HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
   CONF_SRC="$HERE/zero-to-tech.conf"
   ```
   这样 `sudo bash deploy/apply.sh`（在仓库根）和 `cd /tmp && sudo bash /path/to/deploy/apply.sh` 都能正确找到模板。
2. **`set -euo pipefail`**：任一命令失败立即中止；引用未定义变量直接报错（防止 `$AVAIL` 拼错时 `rm -f ""` 这类静默事故）。

## 附录 B：一页速记

```bash
# 看
sudo nginx -T | grep -E 'root|listen|server_name'   # 打印合并后的完整生效配置
ls -l /etc/nginx/sites-enabled/                     # 谁在生效
ss -ltnp | grep :80                                 # 谁占着端口
tail -f /var/log/nginx/error.log                    # 出错先看这

# 改
sudo vim /etc/nginx/sites-available/xxx             # 写站点
sudo ln -sfn /etc/nginx/sites-available/xxx /etc/nginx/sites-enabled/xxx   # 启用
sudo rm -f /etc/nginx/sites-enabled/yyy             # 停用（只删软链）

# 生效
sudo nginx -t && sudo systemctl reload nginx        # 校验 + 平滑加载

# 验
curl -I http://127.0.0.1/

# Vite 项目发布（第 9 节）
npm run build && sudo bash deploy/apply.sh
curl -sS -D- -o /dev/null http://127.0.0.1/assets/index-*.js | grep -i cache-control   # 应用 immutable
curl -sS -D- -o /dev/null http://127.0.0.1/ | grep -i cache-control                     # 应为 no-cache
curl -o /dev/null -w '%{http_code}\n' http://127.0.0.1/text-lab                        # 404（无回退）

# Next.js 静态导出（第 10 节，当前采用）
npm run build && sudo bash deploy/apply.sh            # out/ 由 nginx 直接服务
curl -o /dev/null -w '%{http_code}\n' http://127.0.0.1/text-lab   # 200
curl -o /dev/null -w '%{http_code}\n' http://127.0.0.1/no-such   # 404（Next.js 404 页面）

# Next.js Node 生产服务（备选，第 10.7 节）
sudo systemctl status zero-to-tech                 # 服务状态
journalctl -u zero-to-tech -f                     # 服务日志
curl -o /dev/null -w '%{http_code}\n' http://127.0.0.1:3001/text-lab   # 直连 Next 验证
```