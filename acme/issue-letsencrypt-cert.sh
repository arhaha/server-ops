#!/usr/bin/env bash
# ============================================================================
# 配置区：需要改的都在这一段，下面的逻辑一般不用动
# ============================================================================
# 要签发的域名，可多个；带泛域名时必须加单引号
# 例：DOMAINS=('exsi.arhaha.eu.org')
#     DOMAINS=('exsi.arhaha.eu.org' '*.arhaha.eu.org')
DOMAINS=('exsi.arhaha.eu.org')

# Cloudflare 凭据（DNS 托管在 Cloudflare，走 DNS-01，不需要服务器开放任何端口）
#   CF_Token  ：API Token，权限 Zone → DNS → Edit，范围限该域名所在 zone
#               （https://dash.cloudflare.com/profile/api-tokens → Create Token → Edit zone DNS）
#   CF_Zone_ID：该 zone 的 Zone ID（控制台 → 点进域名 → Overview → 右侧 API 栏）
# 留空 = 首次运行时交互输入（输入不回显），acme.sh 会存进 account.conf，之后 cron 自动复用
CF_Token=''
CF_Zone_ID=''

# acme.sh 安装目录与 CA（letsencrypt / zerossl，默认 letsencrypt）
ACME_HOME='/root/.acme.sh'
CA_SERVER='letsencrypt'

# 1 = 强制重签（覆盖现有证书 / 给同一张证书加域名时用）
# 0 = 有效期内自动跳过（平时续期不用动，cron 会自己续）
FORCE=0
# ============================================================================

# issue-letsencrypt-cert.sh —— Cloudflare DNS API 模式申请/续期 Let's Encrypt 证书
#
# 用法：
#   bash issue-letsencrypt-cert.sh                     按配置区签发
#   bash issue-letsencrypt-cert.sh -f                  强制重签
#   bash issue-letsencrypt-cert.sh <域名...>           临时覆盖配置区的域名（通配符加引号）
#
# 例：
#   bash issue-letsencrypt-cert.sh
#   bash issue-letsencrypt-cert.sh '*.arhaha.eu.org'
#
# 前提：以 root 运行，acme.sh 已装在 /root/.acme.sh（与配置区一致）。
# ============================================================================
set -euo pipefail

ACME_HOME="${ACME_HOME:-/root/.acme.sh}"
ACME="$ACME_HOME/acme.sh"
ACCT_CONF="$ACME_HOME/account.conf"

say()  { printf '\n\033[1m== %s\033[0m\n' "$*"; }
info() { printf '   %s\n' "$*"; }
die()  { printf '\n\033[1m[错误]\033[0m %s\n' "$*" >&2; exit 1; }

# 命令行可覆盖配置区：-f 强制重签，位置参数覆盖域名
while getopts ":f" opt; do
  case "$opt" in
    f) FORCE=1 ;;
    *) die "未知参数 -$OPTARG。用法: $0 [-f] [域名...]" ;;
  esac
done
shift $((OPTIND - 1))
if [ "$#" -ge 1 ]; then
  DOMAINS=("$@")
fi
[ "${#DOMAINS[@]}" -ge 1 ] || die "DOMAINS 为空：在脚本顶部配置区填域名，或用位置参数传入"
MAIN="${DOMAINS[0]}"

[ -f "$ACME" ] || die "找不到 $ACME（acme.sh 没装，或配置区的 ACME_HOME 不对）"
[ -w "$ACME_HOME" ] || die "没有 $ACME_HOME 的写权限，请用 root 运行"

# 从 account.conf 读 acme.sh 保存过的变量（形如 SAVED_CF_Token='xxx'）
saved_var() {
  local key="$1"
  [ -f "$ACCT_CONF" ] || return 0
  grep -E "^(SAVED_)?${key}=" "$ACCT_CONF" 2>/dev/null | tail -n 1 \
    | sed -E "s/^[^=]+=//; s/^'//; s/'$//"
}

# ---------- 取凭据：配置区 > account.conf 已保存 > 交互输入 ----------
if [ -z "$CF_Token" ]; then
  CF_Token="$(saved_var CF_Token)"
fi
if [ -z "$CF_Zone_ID" ] && [ -z "${CF_Account_ID:-}" ]; then
  CF_Zone_ID="$(saved_var CF_Zone_ID)"
  CF_Account_ID="$(saved_var CF_Account_ID)"
fi

if [ -z "$CF_Token" ]; then
  say "没配置 CF_Token，现在填一次（acme.sh 会保存，之后续期自动复用）"
  info "创建 Token：https://dash.cloudflare.com/profile/api-tokens → Create Token → Edit zone DNS"
  info "权限 Zone → DNS → Edit，范围只勾该域名所在的 zone"
  printf '   粘贴 API Token（不回显）: ' >&2
  read -r -s CF_Token || exit 1
  printf '\n' >&2
  [ -n "$CF_Token" ] || die "Token 为空"
fi

if [ -z "$CF_Zone_ID" ] && [ -z "${CF_Account_ID:-}" ]; then
  info "Zone ID 在 Cloudflare 控制台 → 点进域名 → Overview 页 → 右侧 API 栏"
  printf '   粘贴 Zone ID: ' >&2
  read -r CF_Zone_ID || exit 1
  [ -n "$CF_Zone_ID" ] || die "Zone ID 为空"
fi

# 复制粘贴常带进来的空白、换行、回车、引号一律清掉：
# Authorization 头里多一个 \r 或空格，Cloudflare 就回 6111 "Invalid format for Authorization header"，
# acme.sh 再把它含糊地报成 "invalid domain"
CF_Token="$(printf '%s' "$CF_Token" | tr -d "[:space:]\"'")"
CF_Zone_ID="$(printf '%s' "$CF_Zone_ID" | tr -d "[:space:]\"'")"
CF_Account_ID="$(printf '%s' "${CF_Account_ID:-}" | tr -d "[:space:]\"'")"
[ -n "$CF_Token" ] || die "CF_Token 清理后为空"
info "Token 长度 ${#CF_Token} 位（Cloudflare Token 长度不固定，这里只用于发现被截断/带空白的情况）"

export CF_Token
[ -n "$CF_Zone_ID" ] && export CF_Zone_ID
[ -n "${CF_Account_ID:-}" ] && export CF_Account_ID

# ---------- 预检：先拿 Token + Zone ID 问一次 Cloudflare，失败就直接说原因 ----------
# 不做这一步的话，凭据不对时 acme.sh 只会报一句含糊的 "invalid domain"
if [ -n "$CF_Zone_ID" ] && command -v curl >/dev/null 2>&1; then
  resp="$(curl -s --max-time 15 -H "Authorization: Bearer $CF_Token" \
    "https://api.cloudflare.com/client/v4/zones/${CF_Zone_ID}" || true)"
  if printf '%s' "$resp" | grep -q '"success":true'; then
    zone_name="$(printf '%s' "$resp" | grep -o '"name":"[^"]*"' | head -n 1 | sed 's/.*:"//; s/"$//')"
    info "Cloudflare 预检通过：Zone ID 对应的域名是 ${zone_name:-<未解析出>}"
  else
    err_msg="$(printf '%s' "$resp" | grep -o '"message":"[^"]*"' | head -n 1 | sed 's/.*:"//; s/"$//')"
    die "Cloudflare 预检失败：${err_msg:-空响应，检查网络}。请确认 CF_Token 同时有 Zone→Zone→Read 与 Zone→DNS→Edit 权限（范围限该 zone），且 CF_Zone_ID 是该域名的 Zone ID 而不是 Account ID"
  fi
fi

# ---------- 签发 ----------
say "开始签发：${DOMAINS[*]}"
LOG="$ACME_HOME/issue-$(date +%Y%m%d-%H%M%S).log"
ISSUE_ARGS=(--issue --server "$CA_SERVER" --dns dns_cf)
for d in "${DOMAINS[@]}"; do
  ISSUE_ARGS+=(-d "$d")
done
[ "$FORCE" -eq 1 ] && ISSUE_ARGS+=(--force)

set +e
"$ACME" "${ISSUE_ARGS[@]}" 2>&1 | tee "$LOG"
rc=${PIPESTATUS[0]}
set -e

case "$rc" in
  0) ;;
  2)
    info "证书还在有效期内，acme.sh 跳过了续期（到期前 cron 会自动续；要立刻重签把 FORCE 改为 1 或加 -f）"
    ;;
  *)
    die "签发失败（退出码 $rc），完整输出见 $LOG。常见原因：Token 权限不对 / Zone ID 不匹配 / 域名不在该 zone"
    ;;
esac

# ---------- 核对结果 ----------
CERT_DIR="$ACME_HOME/$MAIN"
ECC_NOTE=""
if [ -d "$ACME_HOME/${MAIN}_ecc" ]; then
  CERT_DIR="$ACME_HOME/${MAIN}_ecc"
  ECC_NOTE=" --ecc"
fi
FULLCHAIN="$CERT_DIR/fullchain.cer"

if [ -f "$FULLCHAIN" ] && [ "$rc" -eq 0 ]; then
  say "完成：证书已签发"
  info "证书目录: $CERT_DIR"
  info "  fullchain.cer（给服务的证书链） / ${MAIN}.key（私钥） / ca.cer"
  if command -v openssl >/dev/null 2>&1; then
    info "---- 证书信息 ----"
    openssl x509 -in "$FULLCHAIN" -noout -subject -issuer -dates | sed 's/^/   /'
  fi
fi

say "自动续期与部署"
if crontab -l 2>/dev/null | grep -q "acme.sh"; then
  info "· acme.sh 的 cron 任务已在（到期前自动续期，不用再管）"
else
  info "· 没检测到 acme.sh 的 cron 任务，执行一次：$ACME --install-cronjob"
fi
# 凭据存储位置取决于 acme.sh 的 dns_cf 钩子：
# 带 CF_Zone_ID 时存进域名 conf（续期会 source 它），否则存进 account.conf（SAVED_CF_Token）
CONF_OK=0
for f in "$ACCT_CONF" \
  "$ACME_HOME/$MAIN/$MAIN.conf" \
  "$ACME_HOME/${MAIN}_ecc/$MAIN.conf"; do
  if [ -f "$f" ] && grep -qE "^(SAVED_)?CF_Token=" "$f"; then
    CONF_OK=1
    info "· 凭据已保存在 $f，续期时自动复用"
  fi
done
[ "$CONF_OK" -eq 1 ] || info "· 注意：account.conf 和域名 conf 里都没看到 CF_Token，续期可能拿不到凭据，检查一下"
if [ -f "$FULLCHAIN" ]; then
  info "· 装到服务上（路径按实际改）：$ACME --install-cert -d $MAIN${ECC_NOTE} \\"
  info "      --key-file <私钥路径> --fullchain-file <证书路径> --reloadcmd \"systemctl reload nginx\""
  info "  配好 reloadcmd 后，每次续期会自动重载服务"
fi
