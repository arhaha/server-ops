#!/usr/bin/env bash
# ============================================================================
# a-collect.sh —— 在 A 服务器上运行，收集 WebDAV 迁移所需的全部材料
#
# 用法：
#   bash <(curl -Ls .../webdav/a-collect.sh)              收集（默认，只读）
#   bash <(curl -Ls .../webdav/a-collect.sh) stop-write   切换时刻：停写
#   bash <(curl -Ls .../webdav/a-collect.sh) restore      后悔了：回滚配置
#   bash a-collect.sh [stop-write|restore]                已落盘到本地时的写法
#
# 默认模式全程只读，只往 /root/dav-export 写文件。
# 路径可交互填写，直接回车就用默认值。
# ============================================================================
set -euo pipefail

# ---------- 默认值（交互时直接回车即用这些） ----------
DAV_DIR_DEFAULT="/mnt/data/www/webdav"
CONF_DEFAULT="/etc/nginx/conf.d/webdav.conf"
HTPASSWD_DEFAULT="/mnt/data/pw/.obsidian"
# -----------------------------------------------------

OUT="/root/dav-export"
MODE="${1:-collect}"

say()  { printf '\n\033[1m== %s\033[0m\n' "$*"; }
info() { printf '   %s\n' "$*"; }
die()  { printf '\n\033[1m[错误]\033[0m %s\n' "$*" >&2; exit 1; }

# 交互输入：$1 提示，$2 默认值，$3 接收结果的变量名
# 非终端环境（管道、CI）自动用默认值，不会卡住
ask() {
  local prompt="$1" def="$2" var="$3" val=""
  if [ -t 0 ]; then
    if [ -n "$def" ]; then
      printf '   %s [%s]: ' "$prompt" "$def" >&2
    else
      printf '   %s: ' "$prompt" >&2
    fi
    read -r val || val=""
  fi
  printf -v "$var" '%s' "${val:-$def}"
}

# 必填项：空值会一直问，非终端直接报错
ask_required() {
  local prompt="$1" var="$2" val=""
  [ -t 0 ] || die "缺少「$prompt」，当前不是交互终端，请用参数提供"
  while :; do
    printf '   %s: ' "$prompt" >&2
    read -r val || die "没有读到输入"
    [ -n "$val" ] && break
    printf '   不能为空，请重新输入\n' >&2
  done
  printf -v "$var" '%s' "$val"
}

# ============================================================================
say "1/5 确认路径（直接回车用默认值）"
# ============================================================================
ask "数据目录"       "$DAV_DIR_DEFAULT"  DAV_DIR
ask "nginx 配置文件" "$CONF_DEFAULT"     CONF
ask "密码文件"       "$HTPASSWD_DEFAULT" HTPASSWD

[ "$(id -u)" -eq 0 ] || die "请用 root 运行（sudo bash ...）"
[ -f "$CONF" ]       || die "配置文件不存在：$CONF"
[ -f "$HTPASSWD" ]   || die "密码文件不存在：$HTPASSWD（注意这是文件，不是目录）"
[ -d "$DAV_DIR" ]    || die "数据目录不存在：$DAV_DIR"
command -v nginx >/dev/null || die "没找到 nginx 命令"

printf '\n'
info "数据目录   $DAV_DIR"
info "配置文件   $CONF"
info "密码文件   $HTPASSWD"

if [ -t 0 ] && [ "$MODE" = "collect" ]; then
  printf '\n   确认无误，开始收集？[Y/n]: ' >&2
  read -r ans || ans=""
  case "${ans:-Y}" in
    [nN]*) die "已取消，什么都没改" ;;
  esac
fi

# ============================================================================
say "2/5 读取 nginx 与目录信息"
# ============================================================================
WORKER="$(ps -eo user,comm | awk '$2=="nginx"{print $1; exit}')"
WORKER="${WORKER:-www-data}"

LOC_LINE="$(grep -E '^[[:space:]]*(root|alias)[[:space:]]' "$CONF" | head -1 | sed 's/^[[:space:]]*//')"
LOC_LINE="${LOC_LINE:-（配置里没找到 root/alias，需人工确认）}"

if nginx -V 2>&1 | grep -qi 'dav.ext'; then HAS_EXT="yes"; else HAS_EXT="no"; fi

info "nginx 运行用户   $WORKER"
info "root/alias 配置  $LOC_LINE"
info "dav-ext 模块     $HAS_EXT"

info "正在统计（目录大时要几秒）…"
SIZE_BYTES="$(du -sb "$DAV_DIR" | cut -f1)"
FILE_COUNT="$(find "$DAV_DIR" -type f | wc -l)"

info "总大小           $(numfmt --to=iec "$SIZE_BYTES" 2>/dev/null || echo "${SIZE_BYTES}B")"
info "文件数           $FILE_COUNT"

if [ "$FILE_COUNT" -eq 0 ]; then
  die "数据目录里没有文件。若确认有数据，检查 root/alias 拼接：root 会多一层 location 路径，alias 不会。"
fi

# ============================================================================
say "3/5 打包配置文件与密码文件"
# ============================================================================
mkdir -p "$OUT"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

cp "$CONF"     "$STAGE/webdav.conf"
cp "$HTPASSWD" "$STAGE/htpasswd"

cat > "$STAGE/INFO.txt" <<EOF
# 由 a-collect.sh 生成，B 上的迁移脚本会读这个文件
generated_at=$(date -Is)
hostname=$(hostname)
dav_dir=$DAV_DIR
dav_size_bytes=$SIZE_BYTES
dav_file_count=$FILE_COUNT
worker_user=$WORKER
nginx_conf=$CONF
location_line=$LOC_LINE
dav_ext=$HAS_EXT
htpasswd=$HTPASSWD
EOF

tar czf "$OUT/dav-export.tgz" -C "$STAGE" .
info "已生成 $OUT/dav-export.tgz"
tar tzf "$OUT/dav-export.tgz" | sed 's/^/   /'

# ============================================================================
say "4/5 检查 ssh 出站（B 需要用 ssh 进来拉数据）"
# ============================================================================
info "监听中的 ssh 端口："
if ss -lntp 2>/dev/null | grep -qE ':(22|2222)\b'; then
  ss -lntp 2>/dev/null | grep -E ':(22|2222)\b' | sed 's/^/   /'
else
  info "   （没看到 22 或 2222，确认 sshd 是否在跑）"
fi

# ============================================================================
if [ "$MODE" = "stop-write" ]; then
  say "5/5 停掉写入（把 dav_methods 注释掉）"
  BACKUP="$OUT/webdav.conf.bak.$(date +%F-%H%M)"
  cp "$CONF" "$BACKUP"
  info "已备份到 $BACKUP"

  if grep -qE '^[[:space:]]*dav_methods' "$CONF"; then
    sed -i 's/^\([[:space:]]*\)dav_methods/\1#dav_methods/' "$CONF"
    info "已注释 dav_methods"
  else
    info "dav_methods 已经是注释状态，跳过"
  fi

  nginx -t || die "配置检查失败，请手动恢复：cp $BACKUP $CONF"
  systemctl reload nginx
  info "nginx 已 reload，现在只读"

  printf '\n验证停写（应返回 405 或 403）：\n'
  printf '   curl -u <用户名>:<密码> -T /etc/hostname http://127.0.0.1/ -o /dev/null -w "%%{http_code}\\n"\n'

elif [ "$MODE" = "restore" ]; then
  say "5/5 从最近一次备份恢复配置"
  LAST="$(ls -1t "$OUT"/webdav.conf.bak.* 2>/dev/null | head -1 || true)"
  [ -n "$LAST" ] || die "$OUT 下没有备份文件"
  cp "$LAST" "$CONF"
  info "已从 $LAST 恢复"
  nginx -t && systemctl reload nginx
  info "nginx 已 reload，写入恢复"

else
  say "5/5 完成（未改动任何运行中的配置）"
fi

# ============================================================================
cat <<EOF

------------------------------------------------------------------
下一步，在 B 服务器上执行：

  bash <(curl -Ls https://raw.githubusercontent.com/arhaha/server-ops/main/webdav/b-native.sh)
  或
  bash <(curl -Ls https://raw.githubusercontent.com/arhaha/server-ops/main/webdav/b-docker.sh)

脚本会问 A 的地址和端口，数据包会自动从 A 拉。

切换时刻回到 A 执行：

  bash <(curl -Ls https://raw.githubusercontent.com/arhaha/server-ops/main/webdav/a-collect.sh) stop-write

确认 B 一切正常、七天后再清理 A 的数据。
------------------------------------------------------------------
EOF
