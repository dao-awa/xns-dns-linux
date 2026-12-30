# xns-dns —— NovaXNS 原生 DoT 管理脚本（Linux / systemd-resolved）

把 NovaXNS 的 DNS-over-TLS 节点直接接进 `systemd-resolved`：不装代理、不跑 Docker、不下二进制，
全系统 DNS 走加密链路。单文件 Bash 脚本，自带 RFC 7858 测速选点、自动故障切换与一键回滚。

## 快速开始（Quick Start）

1. 在 Telegram 打开官方机器人，点一下即可获取登录链接：
   **https://t.me/novaxns_bot?start=login**
2. 复制机器人返回的登录链接，运行脚本后按提示粘贴即可完成同步、测速与应用：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/dao-awa/xns-dns-linux/main/xns-dns.sh)
```

## 一行安装

```bash
# 推荐（交互式 TTY，会打开中文菜单）
bash <(curl -fsSL https://raw.githubusercontent.com/dao-awa/xns-dns-linux/main/xns-dns.sh)

# 管道安装到本机：curl | bash 也能 install，无需先把脚本落盘
curl -fsSL https://raw.githubusercontent.com/dao-awa/xns-dns-linux/main/xns-dns.sh | sudo bash -s -- install

# 传统方式：先保存再执行
curl -fsSL https://raw.githubusercontent.com/dao-awa/xns-dns-linux/main/xns-dns.sh -o xns-dns.sh
sudo bash xns-dns.sh install      # 复制到 /usr/local/bin/xns-dns
sudo xns-dns apply                # 测速 → 写入 → 重启 → 验证
```

## TG 登录链接同步

- 官方机器人：**https://t.me/novaxns_bot?start=login**
- 打开后点 Start，机器人会返回一次性登录链接；复制整条链接执行：

```bash
sudo xns-dns sync '<TG 登录链接>'
```

`sync` 会自动抓取 NickID、SUID、到期日与节点列表；登录链接、Cookie 与 JWT 只存在于内存或临时文件，
用完即弃，**绝不落盘**。没有任何链接时，也可以手动输入 `@NickID`、`tls://` DoT 地址或 DoH 地址。

## 为什么是原生 DoT

- 只改 `systemd-resolved` 的 drop-in（`/etc/systemd/resolved.conf.d/99-xns-dns.conf`），
  没有额外进程、没有 TUN 设备、没有端口劫持。
- 已核验 6 个 DoT 集群：`hk`、`jp`、`us`、`hk-kahkee`、`hk-pro`、`jp-pro`
  （端口 `853`、`8853`，`hk-pro` 为 `853`、`6053`）。
- 测速严格遵循 RFC 7858：每条查询带 2 字节大端长度前缀，响应按长度精确读取，不依赖 EOF。
- `systemd < 247` 自动退回 853 端口写法（老版本不支持 `IP:PORT#SNI`）。
- 默认写入 `Domains=~.`，让所有域名都走加密链路，避免明文泄漏；`--no-global-route` 可关闭。

## 支持的 4 合 1 输入

| 输入 | 示例 | 说明 |
| --- | --- | --- |
| TG 登录链接 | `https://dash.xns.one/Account/Login?x=...` | 自动抓取 NickID、SUID、到期日与节点列表；链接与 Cookie 用完即弃 |
| `@NickID` | `@demo1234` | 8 位字母数字 |
| DoT 地址 | `tls://at-demo1234---box.hk.nxns.link:8853` | 可带设备 tag |
| DoH 地址 | `https://global.novaxns.one/@demo1234/dns-query` | 也可用 11 位 SUID 形式 |
| 11 位 SUID 令牌 | `<YOUR_SUID_TOKEN>` | **仅能查询 DoH 配额**；DoT 依赖 SNI，必须再提供 `@NickID` 或 TG 链接，否则 `apply`/`switch` 会直接报错退出，绝不写入坏配置 |

## 常用命令

```bash
sudo xns-dns bench                 # 全部 DoT 节点测速（可加 --json / --ipv6 / --tag NAME）
sudo xns-dns bench --doh           # 顺带测 20 个 DoH 节点与 6 小时配额
sudo xns-dns apply                 # 选最优节点并生效（先备份，失败自动回滚）
sudo xns-dns apply --dry-run       # 只打印将要做的事，零改动
sudo xns-dns apply --auto          # 全自动优选最快主用 + 不同集群备用（无交互，可配 --dry-run / --yes）
sudo xns-dns switch                # 重新测速并切换，保持配置整洁
sudo xns-dns switch --auto         # 全自动重新优选并切换（快主用 + 不同集群备用）
sudo xns-dns sync                  # 用 TG 链接刷新凭据/节点（含新节点提醒）
sudo xns-dns status                # 当前节点、端口、TLS 状态
sudo xns-dns doctor                # 体检：解析、证书、延迟、resolv.conf 一致性
sudo xns-dns timer install         # 每 15 分钟自动检查并抗抖动切换
sudo xns-dns timer status
sudo xns-dns timer remove
sudo xns-dns restore --list        # 列出所有快照
sudo xns-dns restore latest        # 回滚到最近一次（initial 为最初状态）
sudo xns-dns uninstall --yes       # 无人值守卸载并恢复原始 DNS（--keep-backups 保留备份）
```

常用开关：`--dry-run`、`--yes`、`--auto`、`--ipv6`、`--json`、`--tag <设备名>`、`--nick <NickID>`、
`--nodes-url <地址>`、`--no-global-route`、`--no-bench`、`--keep-backups`、`--list`、`--quiet`、
`--timeout <秒>`、`--min-gain-ms`、`--min-gain-pct`。
其它：`sudo xns-dns menu` 打开交互菜单，`xns-dns --help` 查看全部命令，`xns-dns --version` 查看版本。

## 安全与回滚

- 凭据写在 `/etc/xns-dns/config.env`，权限 `600`，只保存长期字段（NickID、SUID、tag、到期日、当前选点）。
- **从不落盘**：TG 登录 URL、Cookie、JWT；日志与终端输出对密钥做掩码。
- 每次 `apply` 先生成带时间戳的快照（`resolv.conf` 内容与软链目标、`chattr +i` 标志、
  `resolved.conf`、既有 drop-in、NetworkManager 配置、`metadata.env`），并维护 `latest` / `initial` 软链。
- **1 秒级死人开关**：重启 `systemd-resolved` 后立即查询 `example.com`、`cloudflare.com`、`github.com`，
  任一失败即自动还原快照并再次验证，绝不留半死状态。
- 自动检查抗抖动：新节点需同时领先 `20ms` 且 `25%` 才切换；当前节点不健康则立即切换。

## 环境要求

Linux + `systemd-resolved` + `bash 4` + `python3`（用于并行 TLS 测速）。不支持 Windows / macOS 原生解析器。
