#!/usr/bin/env bash

host_apt_install() {
  local apt_options=()
  if [ "${FORCE_IPV4:-0}" = "1" ]; then
    apt_options+=(-o Acquire::ForceIPv4=true)
  elif [ "${FORCE_IPV6:-0}" = "1" ]; then
    apt_options+=(-o Acquire::ForceIPv6=true)
  fi
  DEBIAN_FRONTEND=noninteractive apt-get "${apt_options[@]}" \
    -o "DPkg::Lock::Timeout=${APT_LOCK_TIMEOUT:-30}" -o Acquire::Retries=0 \
    -o Acquire::http::Timeout=10 -o Acquire::https::Timeout=10 \
    -y --no-remove --no-install-recommends install "$@"
}

setup_systemd_time() {
  local host_timezone="${HOST_TIMEZONE:-Asia/Shanghai}"
  local ntp_available

  if ! ntp_available="$(timedatectl show -p CanNTP --value 2>/dev/null)"; then
    echo "无法通过 timedatectl 设置时区和 NTP，请检查宿主机的时间同步。" >&2
    return
  fi

  if timedatectl set-timezone "$host_timezone"; then
    echo "宿主机时区：$host_timezone"
  else
    echo "无法设置宿主机时区：$host_timezone" >&2
  fi

  if [ "$ntp_available" = "no" ] && command -v apt-get >/dev/null 2>&1; then
    if ! host_apt_install systemd-timesyncd; then
      echo "时间同步服务安装失败。安装仍会继续，请检查宿主机时钟。" >&2
      return
    fi
  fi

  if ! timedatectl set-ntp true; then
    echo "无法启用 NTP。安装仍会继续，请检查宿主机时钟。" >&2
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

setup_alpine_time() {
  local host_timezone="${HOST_TIMEZONE:-Asia/Shanghai}"
  local service
  local zoneinfo="/usr/share/zoneinfo/$host_timezone"

  if [[ "$host_timezone" != /* && "$host_timezone" != *..* ]] &&
    { [ -f "$zoneinfo" ] || apk add --no-progress tzdata; } &&
    [ -f "$zoneinfo" ] && ln -snf "$zoneinfo" /etc/localtime; then
    echo "宿主机时区：$host_timezone"
  else
    echo "无法设置宿主机时区：$host_timezone" >&2
  fi

  for service in ntpd openntpd; do
    if rc-service "$service" status >/dev/null 2>&1; then
      echo "宿主机已有运行中的 $service，请通过该服务确认时间同步。"
      return
    fi
  done

  if { [ -x /etc/init.d/chronyd ] || apk add --no-progress chrony chrony-openrc; } &&
    rc-update add chronyd default >/dev/null && rc-service chronyd start; then
    if chronyc waitsync 10 1 0 1 >/dev/null 2>&1; then
      echo "宿主机时间已同步。"
    else
      echo "chronyd 已启动，尚未确认同步。可用 chronyc tracking 检查。" >&2
    fi
  else
    echo "无法启用 chronyd，安装仍会继续。请检查宿主机时钟。" >&2
  fi
}

setup_host_bbr() {
  local bbr_config="/etc/sysctl.d/90-mtg-whitelist-bbr.conf"

  if ! command -v sysctl >/dev/null 2>&1 ||
    ! sysctl -w net.ipv4.tcp_congestion_control=bbr >/dev/null; then
    echo "宿主机无法启用 BBR，继续安装。" >&2
    return
  fi

  if printf '%s\n' 'net.ipv4.tcp_congestion_control = bbr' > "$bbr_config"; then
    echo "宿主机 BBR 已启用，新 TCP 连接生效，配置已保存。"
  else
    echo "BBR 已临时启用，无法写入 $bbr_config。" >&2
  fi
}

if [ "${HOST_SETUP:-1}" = "0" ]; then
  exit 0
fi
if [ "$(uname -s)" != "Linux" ] || [ "$EUID" -ne 0 ]; then
  echo "宿主机设置需要 Linux root 权限，继续安装。" >&2
  exit 0
fi

if command -v timedatectl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
  setup_systemd_time
elif command -v apk >/dev/null 2>&1 && command -v rc-service >/dev/null 2>&1; then
  setup_alpine_time
else
  echo "未找到支持的时间同步服务管理器，请检查宿主机时钟。" >&2
fi

setup_host_bbr
