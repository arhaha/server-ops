# acme

用 acme.sh +  Cloudflare DNS API（`dns_cf`）给域名申请 / 续期 Let's Encrypt 证书。走 DNS-01 验证，**不要求服务器开放 80 / 443**，80 被封也能签；凭据存一次，之后 cron 自动续期。

## 用法

脚本配置全在文件顶部，先下载再改再跑：

```bash
curl -fsSL https://raw.githubusercontent.com/arhaha/server-ops/main/acme/issue-letsencrypt-cert.sh \
  -o /root/issue-letsencrypt-cert.sh
chmod +x /root/issue-letsencrypt-cert.sh
vi /root/issue-letsencrypt-cert.sh     # 改顶部「配置区」
/root/issue-letsencrypt-cert.sh
```

命令行也能临时覆盖：

```bash
/root/issue-letsencrypt-cert.sh -f                        # 强制重签
/root/issue-letsencrypt-cert.sh '*.arhaha.eu.org'         # 临时换域名（通配符加引号）
```

以 root 运行。

## 配置区（脚本顶部）

| 项 | 说明 |
|---|---|
| `DOMAINS` | 要签的域名数组，如 `('exsi.arhaha.eu.org')`；泛域名必须加单引号 |
| `CF_Token` | Cloudflare API Token，权限 `Zone → DNS → Edit`，范围限该域名所在 zone |
| `CF_Zone_ID` | Cloudflare 控制台 → 点进域名 → Overview → 右侧 API 栏 |
| `ACME_HOME` | acme.sh 安装目录，默认 `/root/.acme.sh` |
| `CA_SERVER` | `letsencrypt`（默认）或 `zerossl` |
| `FORCE` | `1` 强制重签；`0` 有效期内跳过（平时保持 0） |

`CF_Token` / `CF_Zone_ID` 可以留空：首次运行交互输入（Token 不回显），acme.sh 会写进 `~/.acme.sh/account.conf`（`SAVED_CF_Token` / `SAVED_CF_Zone_ID`），之后续期自动复用，不用再填一次。

## 前置条件

1. acme.sh 已装好（`~/.acme.sh/acme.sh` 存在）。
2. 域名所在 zone 托管在 Cloudflare（免费版即可），且能创建 API Token。
3. 创建 Token：<https://dash.cloudflare.com/profile/api-tokens> → Create Token → **Edit zone DNS**，范围只勾该 zone。

## 签发之后

- 自动续期：acme.sh 的 cron 到期前自动续（脚本末尾会检查 cron 是否在）。
- 装到服务上（配 `--reloadcmd` 后续期自动重载）：

```bash
/root/.acme.sh/acme.sh --install-cert -d exsi.arhaha.eu.org \
  --key-file /etc/nginx/ssl/exsi.arhaha.eu.org.key \
  --fullchain-file /etc/nginx/ssl/exsi.arhaha.eu.org.crt \
  --reloadcmd "systemctl reload nginx"
# ECC 证书（目录名带 _ecc）要加 --ecc；脚本结尾会打印对应提示
```

- 证书目录：`~/.acme.sh/<主域名>/` 或 `~/.acme.sh/<主域名>_ecc/`，`fullchain.cer` 是给服务的证书链，`<主域名>.key` 是私钥。

## 常见问题

| 现象 | 原因 / 处理 |
|---|---|
| 退出码非 0 | 日志在 `~/.acme.sh/issue-<时间>.log`；多为 Token 权限不对、Zone ID 不匹配、域名不在该 zone |
| 日志里出现 `invalid domain` | `dns_cf.sh` 的 `_get_root` 拿不到 zone。看 `~/.acme.sh/acme.sh.log` 里 `zones/` 那次请求的 `response`：`6111 Invalid format for Authorization header` = Token 带着空白/回车/引号（脚本已自动清理）；`code 10000/9109` 一类 = Token 权限不足或不对；`Invalid zone identifier` = Zone ID 错。新版脚本会在签发前预检并直接报 Cloudflare 的原始错误 |
| 退出码 2 | 证书还在有效期内被跳过，不是失败；要立刻重签改 `FORCE=1` 或加 `-f` |
| `account.conf` 里没看到 `SAVED_CF_Token` | 填了 `CF_Zone_ID` 时凭据存在域名 conf（`~/.acme.sh/<主域名>[_ecc]/<主域名>.conf`）而不是 `account.conf`，属正常；脚本会两个位置都查 |

## 回滚

- 不需要证书了：删掉 `~/.acme.sh/<域名>` 与 `~/.acme.sh/<域名>_ecc` 目录，撤掉 crontab 里对应的 acme.sh 条目（若有），在 Cloudflare 上删掉 `_acme-challenge` TXT 记录（acme.sh 用完会自动删）。
- 撤销凭据：在 Cloudflare 的 API Tokens 页面 Roll / Delete 该 Token，并删掉 `account.conf` 里的 `SAVED_CF_Token`、`SAVED_CF_Zone_ID` 两行。
