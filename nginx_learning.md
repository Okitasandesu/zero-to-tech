# Nginx 部署一个静态主页：从步骤到原理

> 目标：把 `/home/wyx/zero-to-tech/index.html` 变成 `http://localhost/` 的主页面。
> 方式：方案 B —— 新建独立站点配置，而不是改写 nginx 自带的 default 站点。
> 记录时间：2026-12-06 ｜ 环境：Ubuntu + nginx 1.18.0 (systemd 管理)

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

## 3. 逐行读懂站点配置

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

## 附录 A：仓库里的 `deploy/` 目录

配置和脚本已随代码一起入库，**权威版本以文件为准**（本文档只讲解思路，避免两处内容漂移）：

```
deploy/
├── zero-to-tech.conf   # 站点配置模板（就是第 3 节那份，端口 80 + default_server）
├── apply.sh            # 部署：装配置 → 停 default → 启用 → nginx -t → reload → 自检
└── rollback.sh         # 回滚：删本站软链 → 恢复 default → reload
```

```bash
sudo bash deploy/apply.sh      # 部署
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
```