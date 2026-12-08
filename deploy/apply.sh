#!/usr/bin/env bash
# 部署 Next.js 静态导出：/home/wyx/zero-to-tech/out
#
#   npm run build                    # 先执行静态导出（需要 output: "export"）
#   sudo bash deploy/apply.sh        # 部署
#   sudo bash deploy/rollback.sh     # 回滚
#
# 只安装本站配置并增删 sites-enabled/ 下的软链，不修改 nginx 自带配置正文。
# 幂等：可重复执行。nginx -t 或 reload 失败会自动回滚。

set -euo pipefail

[[ $EUID -eq 0 ]] || { echo "请用 sudo 运行：sudo bash deploy/apply.sh"; exit 1; }

# 用脚本自身位置寻找配置，因此从任何目录调用都可以。
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

SITE_NAME=zero-to-tech
PROJECT_ROOT=/home/wyx/zero-to-tech
DOC_ROOT=$PROJECT_ROOT/out
CONF_SRC="$HERE/$SITE_NAME.conf"
AVAIL=/etc/nginx/sites-available/$SITE_NAME
ENABLED=/etc/nginx/sites-enabled/$SITE_NAME
DEFAULT_LINK=/etc/nginx/sites-enabled/default
VERIFY_BODY=/tmp/nginx_verify.html
TS=$(date +%Y%m%d-%H%M%S)

echo "== 0. 前置检查 =="
if [[ ! -f $DOC_ROOT/index.html ]]; then
  echo "静态导出产物缺失: $DOC_ROOT/index.html"
  echo "请确认 next.config.mjs 包含 output: \"export\"，然后在 $PROJECT_ROOT 执行 npm run build"
  exit 1
fi
[[ -f $CONF_SRC ]] || { echo "配置模板缺失: $CONF_SRC"; exit 1; }
[[ -f $DOC_ROOT/text-lab/index.html ]] || { echo "缺少 out/text-lab/index.html，请确认 trailingSlash: true 并重新构建"; exit 1; }
[[ -f $DOC_ROOT/text-lab/index.txt ]] || { echo "缺少 out/text-lab/index.txt（客户端导航数据），请重新构建"; exit 1; }
[[ -f $DOC_ROOT/404.html ]] || { echo "缺少 out/404.html，请重新构建"; exit 1; }
[[ -d $DOC_ROOT/_next/static ]] || { echo "缺少 out/_next/static（构建不完整）"; exit 1; }

echo "   配置模板: $CONF_SRC"
echo "   站点根:   $DOC_ROOT"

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
  echo "   已恢复 default 站点；nginx 进程仍使用原配置"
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
BASE=${BASE:-http://127.0.0.1}
VERIFY_BODY=${VERIFY_BODY:-/tmp/nginx_verify.html}
fail=0

# 断言状态码：assert <路径> <期望码> [说明]
assert() {
  local path=$1 want=$2 note=${3:-}
  local got
  # 独立临时文件，避免覆盖后续检查需要的响应体。
  got=$(curl -sS -o "$VERIFY_BODY.tmp" -w '%{http_code}' "$BASE$path")
  if [[ $got == "$want" ]]; then
    printf '   %-42s -> %s  ✅ %s\n' "$path" "$got" "$note"
  else
    printf '   %-42s -> %s  ❌ 期望 %s %s\n' "$path" "$got" "$want" "$note"
    fail=1
  fi
}

# 保存首页响应体用于内容检查。
curl -sS -o "$VERIFY_BODY" "$BASE/"
assert / 200 "首页"
assert /text-lab 200 "直达或刷新，应映射到 text-lab/index.html"
assert /text-lab/ 200 "带尾斜杠也应正常"
assert /text-lab/index.txt 200 "Next.js 客户端导航数据"
assert /definitely-not-a-route 404 "未知路径不回退"
assert /src/main.jsx 404 "旧源码路径不可访问"

if grep -q 'zero to tech' "$VERIFY_BODY"; then
  echo "   首页含静态渲染内容 ✅"
else
  echo "   首页内容异常 ❌：$(head -1 "$VERIFY_BODY")"
  fail=1
fi

# 未知路径必须使用 Next.js 的 404 页面，且保持 404 状态码。
curl -sS -o "$VERIFY_BODY.404" "$BASE/definitely-not-a-route"
if grep -q 'This page could not be found' "$VERIFY_BODY.404"; then
  echo "   404 页面来自 Next.js 静态导出 ✅"
else
  echo "   404 页面不是预期的 Next.js 页面 ❌"
  fail=1
fi

# 从入口 HTML 动态提取资源，不写死每次构建都会变化的 hash 文件名。
while read -r asset; do
  [[ -z $asset ]] && continue
  assert "$asset" 200 "首页引用的构建资源"
done < <(grep -oE '/_next/static/[^" ]+\.(js|css)' "$DOC_ROOT/index.html" | sort -u)

# HTML/路由数据不缓存，hash 静态资源长缓存。
for path in / /text-lab; do
  cc=$(curl -sS -D- -o /dev/null "$BASE$path" | grep -i '^cache-control' | tr -d '\r' | cut -d' ' -f2-)
  if [[ $cc == *no-cache* ]]; then
    printf '   %-42s -> %s  ✅\n' "Cache-Control: $path" "$cc"
  else
    printf '   %-42s -> %s  ❌ 应为 no-cache\n' "Cache-Control: $path" "${cc:-无}"
    fail=1
  fi
done

asset_path=$(grep -oE '/_next/static/[^" ]+\.js' "$DOC_ROOT/index.html" | head -1)
cc_asset=$(curl -sS -D- -o /dev/null "$BASE$asset_path" | grep -i '^cache-control' | tr -d '\r' | cut -d' ' -f2-)
if [[ $cc_asset == *immutable* ]]; then
  printf '   %-42s -> %s  ✅\n' 'Cache-Control: /_next/static/' "$cc_asset"
else
  printf '   %-42s -> %s  ❌ 应为 immutable\n' 'Cache-Control: /_next/static/' "${cc_asset:-无}"
  fail=1
fi

rm -f "$VERIFY_BODY.tmp" "$VERIFY_BODY.404"
if [[ $fail -ne 0 ]]; then
  echo
  echo "自检失败 ❌ 配置已生效但结果不符预期；查日志：sudo tail -20 /var/log/nginx/error.log"
  exit 1
fi

echo
echo "完成。http://localhost/ 与 http://localhost/text-lab 都应返回 200，未知路径返回 Next.js 404 页面。"
echo "回滚：sudo bash $HERE/rollback.sh"