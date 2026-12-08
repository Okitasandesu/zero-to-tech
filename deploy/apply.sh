#!/usr/bin/env bash
# 把 /home/wyx/zero-to-tech/dist 设为 nginx 本机主页面（方案 B：独立站点 + 停用 default 软链）
#
#   npm run build                    # 先构建产物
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
PROJECT_ROOT=/home/wyx/zero-to-tech
DOC_ROOT=$PROJECT_ROOT/dist          # 站点根必须指向构建产物
CONF_SRC="$HERE/$SITE_NAME.conf"
AVAIL=/etc/nginx/sites-available/$SITE_NAME
ENABLED=/etc/nginx/sites-enabled/$SITE_NAME
DEFAULT_LINK=/etc/nginx/sites-enabled/default
VERIFY_BODY=/tmp/nginx_verify.html
TS=$(date +%Y%m%d-%H%M%S)

echo "== 0. 前置检查 =="
if [[ ! -f $DOC_ROOT/index.html ]]; then
  echo "构建产物缺失: $DOC_ROOT/index.html"
  echo "请先在 $PROJECT_ROOT 执行： npm run build"
  exit 1
fi
[[ -f $CONF_SRC ]] || { echo "配置模板缺失: $CONF_SRC"; exit 1; }

# 产物里有 hash 资源吗？没有说明构建异常或 dist 是旧的
[[ -d $DOC_ROOT/assets ]] || { echo "缺少 $DOC_ROOT/assets（构建不完整）"; exit 1; }
[[ $(find "$DOC_ROOT/assets" -maxdepth 1 -name 'index-*' | wc -l) -gt 0 ]] \
  || { echo "$DOC_ROOT/assets 里没有 index-<hash> 产物，请重新 npm run build"; exit 1; }

echo "   配置模板: $CONF_SRC"
echo "   站点根:   $DOC_ROOT"
echo "   入口:     $(grep -oE '/assets/index-[^"]+' "$DOC_ROOT/index.html" | head -2 | tr '\n' ' ')"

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
BASE=http://127.0.0.1
fail=0

# 断言状态码： assert <路径> <期望码> [说明]
assert() {
  local path=$1 want=$2 note=${3:-}
  local got
  # 每次用独立临时文件，避免冲掉其他检查所需响应体
  got=$(curl -s -o "$VERIFY_BODY.tmp" -w '%{http_code}' "$BASE$path")
  if [[ $got == "$want" ]]; then
    printf '   %-34s -> %s  ✅ %s\n' "$path" "$got" "$note"
  else
    printf '   %-34s -> %s  ❌ 期望 %s %s\n' "$path" "$got" "$want" "$note"
    fail=1
  fi
}

# 先取一份首页响应体用于内容检查
curl -s -o "$VERIFY_BODY" "$BASE/"
assert / 200 "入口"
assert /text-lab 404 "前端路由无回退，应为 404（设计如此）"
assert /src/main.jsx 404 "源码不应可访问"

# 首页确实是 React 入口（Vite 构建产物里 #root 挂载点由 JS 注入）
if grep -q 'id="root"' "$VERIFY_BODY"; then
  echo "   首页含 #root 挂载点 ✅"
else
  echo "   首页内容异常 ❌： $(head -1 "$VERIFY_BODY")"
  fail=1
fi

# 入口清单引用的每个 hash 资源都必须真实存在且返回 200
while read -r asset; do
  [[ -z $asset ]] && continue
  assert "$asset" 200 "index.html 引用的资源"
done < <(grep -oE '/assets/[^"]+' "$DOC_ROOT/index.html" | sort -u)

# 缓存策略：入口不缓存、hash 资源长缓存
cc_index=$(curl -sS -D- -o /dev/null "$BASE/" | grep -i '^cache-control' | tr -d '\r' | cut -d' ' -f2-)
if [[ $cc_index == *no-cache* ]]; then
  printf '   %-34s -> %s  ✅\n' 'Cache-Control: /' "$cc_index"
else
  printf '   %-34s -> %s  ❌ 入口应 no-cache\n' 'Cache-Control: /' "${cc_index:-无}"
  fail=1
fi

asset_path=$(grep -oE '/assets/[^"]+\.js' "$DOC_ROOT/index.html" | head -1)
cc_asset=$(curl -sS -D- -o /dev/null "$BASE$asset_path" | grep -i '^cache-control' | tr -d '\r' | cut -d' ' -f2-)
if [[ $cc_asset == *immutable* ]]; then
  printf '   %-34s -> %s  ✅\n' 'Cache-Control: assets' "$cc_asset"
else
  printf '   %-34s -> %s  ❌ hash 资源应 immutable\n' 'Cache-Control: assets' "${cc_asset:-无}"
  fail=1
fi

if [[ $fail -ne 0 ]]; then
  echo
  echo "自检失败 ❌ 配置已生效但结果不符预期，查日志： sudo tail -20 /var/log/nginx/error.log"
  rm -f "$VERIFY_BODY.tmp"
  exit 1
fi
rm -f "$VERIFY_BODY.tmp"

echo
echo "完成。访问 http://localhost/"
echo "注意：/text-lab 刷新会 404，这是有意关闭 SPA 回退的结果。"
echo "回滚： sudo bash $HERE/rollback.sh"