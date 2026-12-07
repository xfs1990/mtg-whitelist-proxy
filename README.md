# mtg-whitelist-proxy

带动态 IP 白名单的 Telegram MTProto 代理。在手机上打开白名单地址，放行当前网络后，点「打开 Telegram」导入节点。

## 方式一 · Docker 一键脚本

在 Linux VPS 上以 root 运行。Debian / Ubuntu（systemd）缺少 Docker 时，脚本会用系统软件源安装 `docker.io`。镜像启动后，终端会直接显示白名单地址。

```bash
curl -fsSL https://raw.githubusercontent.com/xfs1990/mtg-whitelist-proxy/main/run-docker.sh | bash
```

在管道右侧加 `AUTO_INSTALL_DOCKER=0 bash` 可关闭 Docker 自动安装。更新已有容器时用 `RECREATE=1 bash`，并保留原数据目录。

<details>
<summary>手动 docker run</summary>

```bash
docker run -d --pull=always \
  --name mtg-whitelist-proxy \
  --restart unless-stopped \
  --network host \
  --cap-add NET_ADMIN \
  -v /opt/mtg-whitelist-proxy/data:/data \
  ghcr.io/xfs1990/mtg-whitelist-proxy:latest

docker logs mtg-whitelist-proxy --tail=100
```

从日志获取 `IPv4-URL` 或 `IPv6-URL`。

</details>

同一台 VPS 从 tiny 切换到 Docker 前，先停掉 tiny 的代理和白名单服务。两种方式默认使用同一张防火墙表。

## 方式二 · tiny

适合低配机器。用 root 在 Debian、Ubuntu 或 Alpine 上运行，安装完成后直接打印白名单地址。

```bash
curl -fsSL https://raw.githubusercontent.com/xfs1990/mtg-whitelist-proxy/main/install-tiny.sh | bash
```

Alpine 极简系统只有 `wget` 时，用下面这条。

```sh
wget -qO- https://raw.githubusercontent.com/xfs1990/mtg-whitelist-proxy/main/bootstrap-tiny.sh | sh
```

IPv6-only VPS 可以直接用默认命令。官方下载不可用时，tiny 会尝试仓库的 `vendor-bin` 备用包。仍然失败时，可用 `MTG_FILE` 指定已上传的压缩包。

## 宿主机设置

Docker 和 tiny 一键脚本都默认设置 `Asia/Shanghai` 时区、启用 NTP，并在内核支持时启用和保存 BBR。脚本沿用网卡当前队列。时间不同步会导致 FakeTLS 握手失败。

Debian / Ubuntu 缺少同步服务时会尝试安装 `systemd-timesyncd`。Alpine / OpenRC 会复用运行中的 NTP 服务，或启用 `chronyd`。脚本会提示同步结果，失败时继续部署。

在管道右侧加 `HOST_TIMEZONE=UTC bash` 可覆盖时区，加 `HOST_SETUP=0 bash` 可跳过这三项设置。使用 Alpine bootstrap 时把示例中的 `bash` 换成 `sh`。

## NAT 或端口受限的 VPS

从服务商分配的范围内选两个 **不同** 的 TCP 端口。面板上分别转发到 VPS 的同号端口。将下面的三个占位值换成面板提供的公网 IPv4 和端口。

```bash
curl -fsSL https://raw.githubusercontent.com/xfs1990/mtg-whitelist-proxy/main/install-tiny.sh |
  PUBLIC_IPV4=你的公网IPv4 PORT=代理端口 ADD_PORT=白名单网页端口 bash
```

Docker 也可用相同参数，在镜像名之前分别加 `-e PUBLIC_IPV4=… -e PORT=… -e ADD_PORT=…`。

## 常用选项

`docker run` 用 `-e 参数=值`，一键脚本和 tiny 则在管道右侧用 `参数=值 bash`。第一次启动默认生成并保存端口、白名单令牌和代理密钥。

| 参数 | 默认 | 用途 |
| --- | --- | --- |
| `PORT` / `ADD_PORT` | 自动分配 | Telegram 代理端口 / 白名单网页端口 |
| `PUBLIC_IPV4` / `PUBLIC_IPV6` | 自动识别 | 覆盖白名单地址显示的公网 IP |
| `PUBLIC_HOST` | 页面访问地址 | 覆盖 Telegram 导入链接的服务器地址 |
| `ADD_TOKEN` / `SECRET` | 随机生成 | 白名单访问令牌 / 代理密钥 |
| `SECRET_MODE` | `tls` | MTG v2 FakeTLS。设为 `simple` 切到 MTG v1 直连，切换后重新导入节点 |
| `DOMAIN` / `MTG_DOH_IP` | `cloudflare.com` / 自动选择 | FakeTLS 域名 / DoH 地址 |
| `IP_MODE` | `auto` | 启动时探测 Telegram 出站。可选 `prefer-ipv4`、`prefer-ipv6`、`only-ipv4`、`only-ipv6` |
| `WHITELIST_MODE` | `SUBNET` | 默认 IPv4 /32、IPv6 /64。设为 `IP` 仅允许单个地址，设为 `OFF` 关闭 IP 限制 |

## 连不上时

- **白名单页打不开**：先检查云防火墙或 NAT 是否放行 `ADD_PORT`，再在 VPS 上访问 `http://127.0.0.1:白名单网页端口/healthz`。返回 `ok` 代表本机白名单 HTTP 服务可用。
- **加白成功，Telegram 连不上**：FakeTLS 模式先用 `timedatectl status` 确认 VPS 时间已同步。再检查 `PORT` 是否也已放行。用手机预期连接 Telegram 的同一网络打开白名单页。默认从 IPv4 页面导入 IPv4 节点，从 IPv6 页面导入 IPv6 节点。浏览器代理或 iCloud 私密转送可能改变加白时的来源地址。
- **看日志**：Docker 用 `docker logs mtg-whitelist-proxy --tail=100`。tiny 在 systemd 上用 `journalctl -u mtg-whitelist-proxy -u mtg-whitelist-server -n 100`，Alpine 上看 `/var/log/mtg-whitelist-proxy.log` 和 `/var/log/mtg-whitelist-server.log`。

项目使用独立的 nftables 表 `inet mtproxy_guard`。白名单保存在数据目录里的 `whitelist.json`。白名单 URL 含访问令牌，拿到链接的人可以自行加白并取得代理导入链接，请私下保存和分享。
