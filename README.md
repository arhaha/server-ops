# server-ops

服务器运维脚本集合。每个子目录一个主题，脚本互相独立，用 curl 单文件下载即可执行，不必 clone 整个仓库。

| 目录 | 内容 |
|---|---|
| `webdav/` | nginx WebDAV 迁移（A→B）：收集材料、原生 nginx 接住、Docker 接住 |
| `acme/` | Cloudflare DNS API 模式申请 / 续期 Let's Encrypt 证书（不依赖 80/443 端口） |
| _（预留）_ | 备份、容器等，按主题并列新增 |

## 怎么用

进各子目录看 README。通用写法：

```bash
curl -fsSL https://raw.githubusercontent.com/arhaha/server-ops/main/webdav/a-collect.sh \
  -o /root/a-collect.sh && chmod +x /root/a-collect.sh
/root/a-collect.sh
```

## 仓库约定

1. **脚本一律 LF**。`.gitattributes` 里 `*.sh text eol=lf` 兜底，Windows 上提交也不会变成 CRLF。
2. **不放数据、不放凭据**。`.gitignore` 挡了 `*.tgz`、`htpasswd`、`*compose.yml`——里面可能有密码哈希和明文密码，别用 `git add -f` 绕过。
3. **脚本单文件自包含**。不 source 同目录的其他文件，这样 `curl | bash` 和单文件下载都能跑。
4. **每个子目录自带 README**，写清用途、参数、前置条件和回滚方式。
