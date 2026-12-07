#!/usr/bin/env bash
set -euo pipefail

image="${IMAGE:-ghcr.io/xfs1990/mtg-whitelist-proxy:latest}"
container="${CONTAINER_NAME:-mtg-whitelist-proxy}"
data_dir="${DATA_DIR:-/opt/mtg-whitelist-proxy/data}"
replace="${RECREATE:-0}"

public_ipv4="${PUBLIC_IPV4:-}"
public_ipv6="${PUBLIC_IPV6:-}"

apt_cmd() {
  DEBIAN_FRONTEND=noninteractive apt-get \
    -o DPkg::Lock::Timeout=30 -o Acquire::Retries=0 \
    -o Acquire::http::Timeout=10 -o Acquire::https::Timeout=10 "$@"
}

install_docker() {
  local os_id
  if [ "${AUTO_INSTALL_DOCKER:-1}" = "0" ]; then
    echo "未找到 Docker，且已关闭自动安装。" >&2
    return 1
  fi

  os_id="$(. /etc/os-release && printf '%s' "${ID:-}")"
  case "$os_id" in
    debian|ubuntu) ;;
    *)
      echo "Docker 自动安装支持 Debian 和 Ubuntu。其他系统可先安装 Docker，低配机可用 tiny 版。" >&2
      return 1
      ;;
  esac
  if [ "$EUID" -ne 0 ]; then
    echo "未找到 Docker。请以 root 运行一键脚本以自动安装。" >&2
    return 1
  fi
  if ! command -v systemctl >/dev/null 2>&1 || [ ! -d /run/systemd/system ]; then
    echo "Docker 自动安装需要运行 systemd 的 VPS。" >&2
    return 1
  fi

  echo "未找到 Docker，正在从系统软件源安装 docker.io。"
  # On Debian releases with a separate CLI package, docker.io recommends docker-cli.
  if ! apt_cmd -y --no-remove --install-recommends install docker.io; then
    echo "正在刷新 apt 索引并重试 Docker 安装。"
    if ! apt_cmd update || ! apt_cmd -y --no-remove --install-recommends install docker.io; then
      echo "Docker 安装失败，请检查上方的 apt 错误。" >&2
      return 1
    fi
  fi

  systemctl enable --now docker
}

require_docker() {
  if ! command -v docker >/dev/null 2>&1; then
    install_docker
  fi
  if docker info >/dev/null 2>&1; then
    return
  fi

  if [ "$EUID" -eq 0 ] && command -v systemctl >/dev/null 2>&1; then
    echo "Docker 服务不可用，尝试启动。"
    if systemctl start docker && docker info >/dev/null 2>&1; then
      return
    fi
  fi

  echo "无法连接 Docker 服务，请检查 docker info 的报错。" >&2
  return 1
}

setup_host_time() {
  local host_timezone="${HOST_TIMEZONE:-Asia/Shanghai}"
  local ntp_available

  if ! command -v timedatectl >/dev/null 2>&1 ||
    ! ntp_available="$(timedatectl show -p CanNTP --value 2>/dev/null)"; then
    echo "无法通过 timedatectl 设置时区和 NTP，请检查宿主机的时间同步。" >&2
    return
  fi

  if timedatectl set-timezone "$host_timezone"; then
    echo "宿主机时区：$host_timezone"
  else
    echo "无法设置宿主机时区：$host_timezone" >&2
  fi

  if [ "$ntp_available" = "no" ] && command -v apt-get >/dev/null 2>&1; then
    if ! apt_cmd -q -y --no-remove --no-install-recommends install systemd-timesyncd; then
      echo "时间同步服务安装失败。容器仍会启动，请检查宿主机时钟。" >&2
      return
    fi
  fi

  if ! timedatectl set-ntp true; then
    echo "无法启用 NTP。容器仍会启动，请检查宿主机时钟。" >&2
    return
  fi

  for _ in $(seq 1 10); do
    if [ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" = "yes" ]; then
      echo "宿主机时间已同步。"
      return
    fi
    sleep 1
  done
  echo "NTP 已启用，尚未确认同步。若 Telegram 连接中，请检查 timedatectl status。" >&2
}

setup_host_bbr() {
  local bbr_config="/etc/sysctl.d/90-mtg-whitelist-bbr.conf"

  if ! command -v sysctl >/dev/null 2>&1 ||
    ! sysctl -w net.ipv4.tcp_congestion_control=bbr >/dev/null; then
    echo "宿主机无法启用 BBR，继续启动容器。" >&2
    return
  fi

  if printf '%s\n' 'net.ipv4.tcp_congestion_control = bbr' > "$bbr_config"; then
    echo "宿主机 BBR 已启用，新 TCP 连接生效，配置已保存。"
  else
    echo "BBR 已临时启用，无法写入 $bbr_config。" >&2
  fi
}

setup_host() {
  if [ "${HOST_SETUP:-1}" = "0" ]; then
    return
  fi
  if [ "$(uname -s)" != "Linux" ] || [ "$EUID" -ne 0 ]; then
    echo "宿主机设置需要 Linux root 权限，继续启动容器。" >&2
    return
  fi

  setup_host_time
  setup_host_bbr
}

container_exists() {
  docker ps -a --format '{{.Names}}' | grep -Fxq "$container"
}

container_running() {
  docker ps --format '{{.Names}}' | grep -Fxq "$container"
}

env_args() {
  for name in \
    ADD_TOKEN SECRET SECRET_MODE DOMAIN PORT ADD_PORT IP_MODE WHITELIST_MODE \
    IPV4_SUBNET IPV6_SUBNET PUBLIC_HOST PUBLIC_IPV4 PUBLIC_IPV6 \
    LOG_LEVEL NFT_TABLE MTG_DOH_IP; do
    value="${!name:-}"
    if [ -n "$value" ]; then
      printf '%s\0%s\0' "-e" "${name}=${value}"
    fi
  done
}

detect_public_addresses() {
  if [ -z "$public_ipv4" ] && command -v curl >/dev/null 2>&1; then
    public_ipv4="$(curl -fsS --max-time 4 https://api.ipify.org 2>/dev/null || true)"
  fi
  if [ -z "$public_ipv6" ] && command -v curl >/dev/null 2>&1; then
    public_ipv6="$(curl -6 -fsS --max-time 4 https://api64.ipify.org 2>/dev/null || true)"
  fi

  if [ -z "$public_ipv4" ]; then
    public_ipv4="$(ip -o -4 addr show scope global 2>/dev/null | awk 'NR == 1 { split($4, a, "/"); value = a[1] } END { if (value) print value }')"
  fi
  if [ -z "$public_ipv6" ]; then
    public_ipv6="$(ip -o -6 addr show scope global 2>/dev/null | awk 'NR == 1 { split($4, a, "/"); value = a[1] } END { if (value) print value }')"
  fi
}

wait_generated_values() {
  for _ in $(seq 1 20); do
    if [ -s "${data_dir}/generated/add_token" ] && [ -s "${data_dir}/generated/add_port" ]; then
      return 0
    fi
    sleep 0.5
  done

  echo "容器已启动，但还没有生成白名单地址。最近日志：" >&2
  docker logs "$container" --tail=80 >&2 || true
  exit 1
}

print_urls() {
  local add_token
  local add_port
  local proxy_port

  add_token="$(head -n 1 "${data_dir}/generated/add_token")"
  add_port="$(head -n 1 "${data_dir}/generated/add_port")"
  proxy_port="$(head -n 1 "${data_dir}/generated/port" 2>/dev/null || true)"
  detect_public_addresses

  echo
  echo "MTG Docker 版已启动。"
  if [ -n "$proxy_port" ]; then
    echo "代理端口：${proxy_port}"
  fi
  if [ -n "$public_ipv4" ]; then
    echo "IPv4-URL: http://${public_ipv4}:${add_port}/add/${add_token}"
  fi
  if [ -n "$public_ipv6" ]; then
    echo "IPv6-URL: http://[${public_ipv6}]:${add_port}/add/${add_token}"
  fi
  echo "配置目录：${data_dir}"
  echo "日志：docker logs -f ${container}"
  echo
}

require_docker
setup_host
mkdir -p "$data_dir"

docker pull "$image" >/dev/null

if [ "$replace" = "1" ] && container_exists; then
  docker rm -f "$container" >/dev/null
fi

if container_exists; then
  if ! container_running; then
    docker start "$container" >/dev/null
  fi
else
  args=()
  while IFS= read -r -d '' item; do
    args+=("$item")
  done < <(env_args)

  docker run -d \
    --name "$container" \
    --restart unless-stopped \
    --network host \
    --cap-add NET_ADMIN \
    -v "${data_dir}:/data" \
    "${args[@]}" \
    "$image" >/dev/null
fi

wait_generated_values
print_urls
