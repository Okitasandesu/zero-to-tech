#!/usr/bin/env bash
# 把 /home/wyx/zero-to-tech 设为 nginx 本机主页面（方案 B：独立站点 + 停用 default 软链）
#
#   sudo bash deploy/apply.sh        # 部署
#   sudo bash deploy/rollback.sh     # 回滚
#
# 只增删 /etc/nginx/sites-enabled/ 下的软链，不改动系统自带配置正文。
# 幂等：可重复执行。nginx -t 或 reload 失败会自动回滚。

set -euo pipefail

[[ $EUID -eq 0 ]] || { echo "请用 sudo 运行：sudo bash deploy/apply.sh"; exit 1; }

# 脚本所在目录（deploy/），与当前工作目录无关
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

SITE_NAME=zero-to-tech
DOC_ROOT=/home/wyx/zero-to-tech
CONF_SRC="$HERE/$SITE_NAME.conf"
AVAIL=/etc/nginx/sites-available/$SITE_NAME
ENABLED=/etc/nginx/sites-enabled/$SITE_NAME
DEFAULT_LINK=/etc/nginx/sites-enabled/default
VERIFY_BODY=/tmp/nginx_verify.html
TS=$(date +%Y%m%d-%H%M%S)

echo "== 0. 前置检查 =="
[[ -r $DOC_ROOT/index.html ]] || { echo "首页不存在或不可读: $DOC_ROOT/index.html"; exit 1; }
[[ -f $CONF_SRC ]]           || { echo "配置模板缺失: $CONF_SRC"; exit 1; }
echo "   配置模板: $CONF_SRC"
echo "   文档根:   $DOC_ROOT"

echo "== 1. 备份 default 的启用状态 =="
if [[ -e $DEFAULT_LINK ]]; then
  cp -a "$DEFAULT_LINK" "/root/nginx-default-link.$TS"
  echo "   已备份到: /root/nginx-default-link.$TS"
else
  echo "   default 未启用，跳过"
fi

rollback() {
  echo "!! 校验/加载失败，开始回滚"
  rm -f "$ENABLED"
  [[ -e $DEFAULT_LINK ]] || ln -sfn /etc/nginx/sites-available/default "$DEFAULT_LINK"
  echo "   已恢复 default 站点；线上进程仍在跑旧配置"
  exit 1
}

echo "== 2. 安装站点配置 =="
install -m 0644 -o root -g root "$CONF_SRC" "$AVAIL"

echo "== 3. 停用 default（只删软链，sites-available/default 正文不动）=="
rm -f "$DEFAULT_LINK"

echo "== 4. 启用 $SITE_NAME =="
ln -sfn "$AVAIL" "$ENABLED"

echo "== 5. 语法校验 =="
nginx -t || rollback

echo "== 6. 平滑加载 =="
systemctl reload nginx || rollback
sleep 1

echo "== 7. 自检 =="
code=$(curl -s -o "$VERIFY_BODY" -w '%{http_code}' http://127.0.0.1/)
echo "   GET / -> $code"
if grep -q 'hello, full stack' "$VERIFY_BODY"; then
  echo "   首页内容正确 ✅"
else
  echo "   首页内容不符 ❌（原文首行：$(head -1 "$VERIFY_BODY")）"
  exit 1
fi
for f in style.css script.js; do
  printf '   %-12s -> ' "$f"
  curl -s -o /dev/null -w '%{http_code}\n' "http://127.0.0.1/$f"
done
printf '   %-12s -> ' '.git/config'
curl -s -o /dev/null -w '%{http_code}  (期望 403)\n' http://127.0.0.1/.git/config

echo
echo "完成。访问 http://localhost/ （旧页面请 Ctrl+Shift+R 强刷）"
echo "回滚： sudo bash $HERE/rollback.sh"