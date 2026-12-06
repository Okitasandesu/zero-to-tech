#!/usr/bin/env bash
# 回滚：停用 zero-to-tech 站点，恢复 nginx 默认站点 /var/www/html
#
#   sudo bash deploy/rollback.sh

set -euo pipefail

[[ $EUID -eq 0 ]] || { echo "请用 sudo 运行：sudo bash deploy/rollback.sh"; exit 1; }

SITE_NAME=zero-to-tech
ENABLED=/etc/nginx/sites-enabled/$SITE_NAME
DEFAULT_LINK=/etc/nginx/sites-enabled/default

rm -f "$ENABLED"
ln -sfn /etc/nginx/sites-available/default "$DEFAULT_LINK"

nginx -t && systemctl reload nginx

echo "已回到 nginx 默认站点（/var/www/html）"
printf 'GET / -> '
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1/
echo "提示：/etc/nginx/sites-available/$SITE_NAME 仍保留，想彻底删除请手动 rm"