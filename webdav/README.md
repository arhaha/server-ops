# webdav-migrate

把 nginx 上的 WebDAV 从一台服务器迁到另一台。三个独立脚本，各自单文件就能跑，不用 clone 整个仓库。

## 装到服务器上

三个脚本互不依赖，缺哪个下哪个。

**公开仓库（GitHub）**

```bash
# A 服务器
curl -fsSL https://raw.githubusercontent.com/arhaha/server-ops/main/webdav/a-collect.sh -o /root/a-collect.sh
chmod +x /root/a-collect.sh

# B 服务器
curl -fsSL https://raw.githubusercontent.com/arhaha/server-ops/main/webdav/b-native.sh -o /root/b-native.sh
chmod +x /root/b-native.sh
```

没有 curl 就用 wget，写法等价：

```bash
wget -qO /root/a-collect.sh https://raw.githubusercontent.com/arhaha/server-ops/main/webdav/a-collect.sh
chmod +x /root/a-collect.sh
```

**Gitee**（只在 Gitee 也建了同名仓库时用，没有就跳过）

```bash
curl -fsSL https://gitee.com/arhaha/server-ops/raw/main/webdav/a-collect.sh -o /root/a-collect.sh
```

**私有仓库**（要带 token，token 至少要有 `repo` 读权限）

```bash
TOKEN=<你的token>
curl -fsSL -H "Authorization: token $TOKEN" \
  https://raw.githubusercontent.com/arhaha/server-ops/main/webdav/a-collect.sh \
  -o /root/a-collect.sh
chmod +x /root/a-collect.sh
```

GitHub 私有仓库如果 raw 直连 404，改走 API：

```bash
curl -fsSL -H "Authorization: token $TOKEN" \
     -H "Accept: application/vnd.github.raw" \
     "https://api.github.com/repos/arhaha/server-ops/contents/webdav/a-collect.sh?ref=main" \
     -o /root/a-collect.sh
```

**省掉 chmod 的一行版**

```bash
curl -fsSL https://raw.githubusercontent.com/arhaha/server-ops/main/webdav/a-collect.sh | bash
```

管道直接执行看不到内容，正式环境建议先下载、`less` 看一眼、再跑。要带参数就用 `bash -s --`：

```bash
curl -fsSL <地址> | bash -s -- stop-write
```

## 脚本

| 文件 | 在哪跑 | 干什么 |
|---|---|---|
| `a-collect.sh` | A（源） | 收集：检查路径、统计、打包配置与密码、生成 `dav-export.tgz`。默认全程只读 |
| `b-native.sh` | B（已装 nginx） | 装 dav-ext、起独立实例、拉数据、自检。不碰 B 现有站点 |
| `b-docker.sh` | B（已装 docker） | 起容器、拉数据、对齐 uid、自检 |

```bash
# A
/root/a-collect.sh                    # 收集，只读
/root/a-collect.sh stop-write         # 切换时刻：停写
/root/a-collect.sh restore            # 后悔了：回滚配置

# B，二选一
/root/b-native.sh <A的IP> 8081
/root/b-docker.sh <A的IP> <镜像名:tag> 8081 8080
```

## 改参数

`a-collect.sh` 开头三个变量按 A 的实际情况改：

```bash
DAV_DIR="/mnt/data/www/webdav"
CONF="/etc/nginx/conf.d/webdav.conf"
HTPASSWD="/mnt/data/pw/.obsidian"
```

`b-*.sh` 的数据目录默认与 A 一致（`/mnt/data/www/webdav`），要改就改脚本里的 `DAV_DIR`。

## 三条纪律

1. **`dav-export.tgz` 不入库**。里面有 htpasswd 的密码哈希，拿到就能离线爆破。`.gitignore` 已经挡住，别 `git add -f` 绕过。
2. **`dav2-compose.yml` 不入库**。b-docker.sh 生成的这个文件里有明文密码。
3. **仓库里的脚本保持 LF**。`.gitattributes` 已经写了 `*.sh text eol=lf`，别删。单文件下载不存在这个问题，但 clone 到 Windows 再提交会。

## 更新脚本

改完推上去，服务器上重下覆盖即可，不用管版本：

```bash
curl -fsSL <地址> -o /root/a-collect.sh && chmod +x /root/a-collect.sh
```

## 切换顺序

```
A 停写（a-collect.sh stop-write）
  → B 补最后一批（rsync 带 --delete）
  → B 验收三条 curl
  → 改 DNS 或反代指向 B
  → A 数据留只读 7 天再清理
```

反了这个顺序就是两边都有新数据，之后分不清哪份是正本。
