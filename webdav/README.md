# webdav

把 nginx 上的 WebDAV 从一台服务器迁到另一台。四个独立脚本，各自单文件就能跑，不用 clone，也不用 chmod。

## 先选模式

| B 的现状 | 用哪个 | 会动什么 |
|---|---|---|
| **已有 WebDAV 在跑**，只想把文件放进去 | `b-sync.sh` | 只写数据文件。不装模块、不写配置、不动密码、不重启服务 |
| 装了 nginx 但没配 WebDAV | `b-native.sh` | 装 dav-ext、新建一个独立站点、拉数据 |
| 装了 Docker 但没起 WebDAV | `b-docker.sh` | 拉镜像、起容器、拉数据 |

第三种情况最容易判断错：**B 上已经有 WebDAV 服务、数据目录和账号，就不要用后两个**。`b-native.sh` / `b-docker.sh` 会新建一套实例（新端口、新密码文件、新配置），在已有服务旁边多出一个谁也不用的副本。

## 直接跑

```bash
# A 服务器：收集（全程只读，可选，但能让 B 自动知道 A 的路径和数据量）
bash <(curl -Ls https://raw.githubusercontent.com/arhaha/server-ops/main/webdav/a-collect.sh)

# B 服务器：三选一
bash <(curl -Ls https://raw.githubusercontent.com/arhaha/server-ops/main/webdav/b-sync.sh)     # B 已有 WebDAV
bash <(curl -Ls https://raw.githubusercontent.com/arhaha/server-ops/main/webdav/b-native.sh)   # 用 nginx 新建
bash <(curl -Ls https://raw.githubusercontent.com/arhaha/server-ops/main/webdav/b-docker.sh)   # 用 Docker 新建
```

都要 root：

```bash
sudo bash <(curl -Ls https://raw.githubusercontent.com/arhaha/server-ops/main/webdav/a-collect.sh)
```

脚本会逐项提问，直接回车用方括号里的默认值。

## 为什么是 `bash <(...)` 而不是 `curl | bash`

```bash
curl -Ls URL | bash        # 交互会失效
bash <(curl -Ls URL)       # 正常
```

管道写法把脚本内容接到 bash 的 stdin，脚本里的 `read` 读到的就是脚本自身而不是键盘，所有输入项会瞬间拿到空值或错行。`<(...)` 是进程替换，bash 从命名管道读脚本，stdin 仍然连着终端，`read` 才能等你敲字。

代价是 `<(...)` 只有 bash 支持，`sh` 下不可用。所以调用时显式写 `bash`，不要写 `sh`。

## 带参数

进程替换后面可以直接跟参数，会按位置传进脚本：

```bash
bash <(curl -Ls .../b-sync.sh) 10.0.0.5 22 /data/dav
```

## 想先看再跑

```bash
curl -Ls https://raw.githubusercontent.com/arhaha/server-ops/main/webdav/a-collect.sh | less
```

看完直接跑也行，参数照旧加在末尾。

## 私有仓库

仓库变私有后，raw 地址要带 token：

```bash
TOKEN=你的token
bash <(curl -Ls -H "Authorization: token $TOKEN" \
  https://raw.githubusercontent.com/arhaha/server-ops/main/webdav/a-collect.sh)
```

raw 直连 404 时改用 API：

```bash
bash <(curl -Ls -H "Authorization: token $TOKEN" \
  -H "Accept: application/vnd.github.raw" \
  "https://api.github.com/repos/arhaha/server-ops/contents/webdav/a-collect.sh?ref=main")
```

## 落盘再跑

需要反复执行时（比如 `b-sync.sh` 要跑好几遍补增量），先存下来省事：

```bash
curl -fsSL https://raw.githubusercontent.com/arhaha/server-ops/main/webdav/a-collect.sh \
  -o /root/a-collect.sh
bash /root/a-collect.sh
```

`bash 文件` 不需要执行权限，`chmod +x` 只在想用 `./a-collect.sh` 时才必要。

## 脚本

| 文件 | 在哪跑 | 会问什么 | 干什么 |
|---|---|---|---|
| `a-collect.sh` | A | 数据目录、配置文件、密码文件（都有默认值） | 检查、统计、打包成 `dav-export.tgz`，默认只读 |
| `b-sync.sh` | B（已有 WebDAV） | A 的地址、SSH 端口、B 的数据目录、是否镜像删除 | 只 rsync 数据文件，其余一概不碰 |
| `b-native.sh` | B（有 nginx） | A 的地址、SSH 端口、B 的端口、B 的数据目录 | 装 dav-ext、起独立站点、rsync 拉数据 |
| `b-docker.sh` | B（有 docker） | A 的地址、镜像名、SSH 端口、端口、容器内端口、B 的数据目录 | 起容器、拉数据、对齐 uid |

`b-*.sh` 会读 A 打包里的 `INFO.txt`，数据量、文件数、运行用户、**A 的原始路径**都自动取。B 的数据目录留空就沿用 A 的；填了就用你指定的。

`b-sync.sh` 读不到 `INFO.txt` 也能跑（A 上没跑过 `a-collect.sh` 时），只是 A 的路径要你手填。

## 参数对照

位置参数按顺序对应提问：

| 位置 | `b-sync.sh` | `b-native.sh` | `b-docker.sh` |
|---|---|---|---|
| 1 | A 的 IP | A 的 IP | A 的 IP |
| 2 | A 的 SSH 端口 | A 的 SSH 端口 | 镜像名:tag |
| 3 | B 的数据目录 | B 的端口 | A 的 SSH 端口 |
| 4 | `--delete` | B 的数据目录 | B 的端口 |
| 5 | — | — | 容器内端口 |
| 6 | — | — | B 的数据目录 |

`b-sync.sh` 的第 4 位是开关不是值，写 `--delete` 才启用镜像删除，不写就是只增不删。

A 的 SSH 端口不是 22 时（换过端口、走跳板机映射），在这一位填实际值，脚本里的 rsync 和 scp 都会跟着用它。

## 非交互执行

参数直接给，脚本不会提问：

```bash
bash b-sync.sh 10.0.0.5                          # 只给 IP，其余全问
bash b-sync.sh 10.0.0.5 22 /data/dav             # 全给，只增不删
bash b-sync.sh 10.0.0.5 22 /data/dav --delete    # 全给，B 与 A 完全一致

bash b-native.sh 10.0.0.5                        # 只给 IP，其余全问
bash b-native.sh 10.0.0.5 22                     # A 走 22
bash b-native.sh 10.0.0.5 2222 8081 /data/dav    # 全给，不问

bash b-docker.sh 10.0.0.5 ugeek/webdav:latest
bash b-docker.sh 10.0.0.5 ugeek/webdav:latest 22 8081 8080 /data/dav
```

没有终端（`[ -t 0 ]` 为假）时，`a-collect.sh` 会用默认路径静默执行；缺必填项则直接报错退出，不会挂住。

## 三条纪律

1. **`dav-export.tgz` 不入库**。里面有 htpasswd 的密码哈希，可离线爆破。`.gitignore` 已挡，别用 `git add -f` 绕过。
2. **`dav2-compose.yml` 不入库**。里面有明文密码。
3. **脚本保持 LF**。`.gitattributes` 里有 `*.sh text eol=lf`，别删。

## 迁移怎么走

```
A 收集（a-collect.sh，只读）
  → B 同步或建实例（b-sync / b-native / b-docker）
  → B 验收：能列、能写、能删
  → 再跑一次增量（只传有差异的，几十秒）
  → 改 DNS 或反代指向 B
  → 切完再跑一次，把切换期间落到 A 的新文件补过来
  → A 的数据留几天再清
```

**A 全程不用停写、不用停服务。** 迁移是拷贝，不是割接——第一次没搬全就再跑一次，rsync 只传有差异的文件。

唯一要留意的是最后一步：改完入口之后要再补一次，否则切换那一刻正在上传的文件会留在 A 上。那是几个文件的事，重传一遍即可。
