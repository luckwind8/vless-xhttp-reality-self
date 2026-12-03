# vless-xhttp-reality-self 改装版安装器

在 [tao-t356/vless-xhttp-reality-self](https://github.com/tao-t356/vless-xhttp-reality-self) 的 bootstrap 基础上，加上**安装后自动加固**的一层。

原始脚本只负责下载二进制、校验 SHA256、原子安装，然后进交互菜单。真正的协议配置由菜单生成的默认值决定，而默认值在几处是偏弱的：

| 默认行为 | 问题 | 本脚本的处理 |
|---|---|---|
| REALITY 伪装 SNI = 自建域名，握手指向本地假站 | 主动探测时看到一个写着自己域名的空壳页面，一眼可辨 | 换成大众站点（默认 `www.microsoft.com`），探测方拿到真实站点证书 |
| 订阅服务无认证，只有随机路径 | 路径一旦泄漏，5 个节点全部外泄 | 加 HTTP Basic 认证，凭据本地生成并持久化 |
| HY2 有端口跳跃的 iptables 规则，但订阅链接不带 `mport` | 客户端用不上跳跃，单点封端口即失效 | 把跳跃段写进订阅（raw / base64 / clash） |
| SSH 允许密码登录 | 可被爆破 | 可选：改端口 + 仅密钥，带 5 分钟自动回滚 |

## 安装

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/luckwind8/vless-xhttp-reality-self/main/install.sh)
```

流程：下载校验二进制 → 进上游交互菜单（选协议、等安装跑完）→ 退出菜单 → 自动执行加固 → 打印订阅地址。

加固只依赖服务器上已经生成的文件，**不改二进制、不改上游仓库**。二进制始终从上游 `main/dist` 下载并做 SHA256 校验。

## 三种模式

```bash
bash install.sh                 # 安装 + 菜单 + 自动加固
bash install.sh --harden-only   # 只对已装环境重放加固，不重新下载
bash install.sh --no-hardening  # 纯上游行为
```

`--harden-only` 是幂等的：已经加固过的机器再跑一遍只会输出「已是 / 已带」，不会产生副作用。菜单重装（换协议、改端口）之后跑一次即可恢复加固。

## 可调参数

用环境变量覆盖，全部有默认值：

```bash
REALITY_SNI=www.apple.com bash install.sh        # 换伪装目标站
SUB_AUTH=0 bash install.sh                       # 关掉订阅认证
SUB_AUTH_USER=me SUB_AUTH_PASS=mypass bash install.sh
HY2_HOP=0 bash install.sh                        # 关掉端口跳跃写入
SSH_HARDEN=1 SSH_PUBKEY="$(cat ~/.ssh/id_ed25519.pub)" bash install.sh
```

| 变量 | 默认 | 说明 |
|---|---|---|
| `REALITY_SNI` | `www.microsoft.com` | 伪装目标站。脚本会先验证服务器能否直连并校验证书，不通就保持原值不动 |
| `SUB_AUTH` | `1` | 订阅服务 Basic 认证 |
| `SUB_AUTH_USER` / `SUB_AUTH_PASS` | 自动生成 | 留空则随机生成并写入 `/etc/vless-xhttp-reality-self/`，重跑会沿用不会变 |
| `HY2_HOP` | `1` | 把端口跳跃段写进订阅 |
| `SSH_HARDEN` | `0` | 改 SSH 端口 + 禁密码。必须同时给 `SSH_PUBKEY`，否则跳过 |
| `SSH_PORT` | `22222` | 加固后的 SSH 端口 |

## 加固做了什么

每一步都是：备份 → 改 → 自检 → 失败回滚。备份在 `/root/vxrs-custom-backup-<时间戳>/`。

**1. REALITY 伪装站**

改 `/etc/sing-box/config.json` 里的 `tls.server_name` 与 `reality.handshake.server`，同步 `install.env`（防止菜单重置时被覆盖回旧值）和订阅文件（raw / base64 / clash 的 reality 节）。`clash.yaml` 里只改带 `reality-opts` 的那个 proxy 块，hy2 和 argo 的 `servername` 不动。

改完 `sing-box check` 校验，再重启验证进程存活，失败就用备份还原。

**注意**：改完所有 REALITY 客户端要重新导入订阅（SNI 变了），UUID / 端口 / 公钥 / shortId 不变。

**2. 订阅认证**

给 `vless-xhttp-reality-self-subscription-server.py` 注入 Basic 认证（源码级补丁，锚点缺失会中止并回滚），凭据写进 `EnvironmentFile` 而不是命令行参数，`ps` 里看不到密码。校验用 `hmac.compare_digest` 防时序攻击。

自检三项：无认证 401、正确凭据 200、错误密码 401。任一不符就整步回滚。

**3. 端口跳跃**

跳跃段从 `install.env` 的 `HY2_PORT_RANGE` 读（回退到 iptables 规则），写进订阅的 `mport=` 和 clash 的 `ports:`。服务端的 iptables 规则本来就由 `sing-box.service` 的 `ExecStartPre` 挂载，这一步只是让客户端用上它。

**4. SSH（可选）**

装公钥 → 写 `sshd_config.d/99-vxrs-hardening.conf` → `sshd -t` 校验 → 设 5 分钟自动回滚定时器 → 重载。验证新端口能登进去之后：

```bash
systemctl stop vxrs-ssh-rollback.timer
```

## 装了之后

加固脚本会放两个文件：`/usr/local/lib/vxrs-custom/install.sh`（完整副本，离线可用）和 `/usr/local/sbin/vxrs-custom-harden`（瘦包装）。菜单重装后直接跑，不带参数就是加固：

```bash
vxrs-custom-harden
```

用 `bash <(curl ...)` 一行命令运行时拿不到完整副本，入口脚本会自动改成从仓库拉最新版再执行。

## 已知限制

- 二进制只支持 `linux/amd64`（上游限制，本脚本未改）
- BBRv3 需要选菜单里的全套安装项，且要重启才生效；本脚本不碰内核
- 延迟取决于机房位置，配置改不了 RTT
- 上游菜单的 python 订阅脚本如果大改结构，认证补丁会因为锚点对不上而跳过（不会破坏文件），日志里会打「补丁失败」

## 撤销

```bash
# 恢复某次加固前的状态
cp -a /root/vxrs-custom-backup-<时间戳>/* /对应路径/

# 菜单里选卸载 / 恢复备份
/usr/local/bin/vless-xhttp-reality-self menu
```
