#!/usr/bin/env bash
# ==============================================================================
# Docker Daemon systemd 代理一键配置脚本
# 适用系统：群晖 Synology DSM 7.2+ (Container Manager)、飞牛 fnOS、Debian / Ubuntu
# 功能：为 Docker 守护进程注入 HTTP/HTTPS 代理并配置 NO_PROXY 内网放行
# ==============================================================================

set -euo pipefail

DEFAULT_NO_PROXY="localhost,127.0.0.1,::1,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,.local,.lan,.home.arpa"
PROXY_URL=""
NO_PROXY_LIST="$DEFAULT_NO_PROXY"
ACTION="apply"
DRY_RUN=0

usage() {
  cat <<'EOF'
用法:
  sudo ./docker-systemd-proxy.sh --proxy <http://IP:PORT> [选项]
  sudo ./docker-systemd-proxy.sh --unset
  sudo ./docker-systemd-proxy.sh --status

选项:
  --proxy <URL>       代理地址，例如 http://192.168.1.10:7890 或 socks5://127.0.0.1:7890
  --no-proxy <LIST>   覆盖默认 NO_PROXY 列表（逗号分隔）
  --unset             移除已配置的 Docker systemd 代理并重启服务
  --status            仅查看当前检测到的 Docker 服务单元与代理配置状态
  --dry-run           仅打印将执行的操作与配置内容，不修改系统
  -h, --help          显示帮助信息
EOF
}

log_info()  { printf '[INFO] %s\n' "$*"; }
log_warn()  { printf '[WARN] %s\n' "$*" >&2; }
log_error() { printf '[ERROR] %s\n' "$*" >&2; }

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --proxy)
        [[ $# -lt 2 ]] && { log_error "--proxy 缺少参数"; exit 1; }
        PROXY_URL="$2"
        shift 2
        ;;
      --no-proxy)
        [[ $# -lt 2 ]] && { log_error "--no-proxy 缺少参数"; exit 1; }
        NO_PROXY_LIST="$2"
        shift 2
        ;;
      --unset)
        ACTION="unset"
        shift
        ;;
      --status)
        ACTION="status"
        shift
        ;;
      --dry-run)
        DRY_RUN=1
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        log_error "未知参数: $1"
        usage
        exit 1
        ;;
    esac
  done
}

require_root() {
  if [[ "$DRY_RUN" -eq 0 && "$ACTION" != "status" && "$(id -u)" -ne 0 ]]; then
    log_error "请使用 root 权限或 sudo 运行此脚本。"
    exit 1
  fi
}

detect_docker_service() {
  local candidates=(
    "pkg-ContainerManager-dockerd.service" # 群晖 DSM 7.2+ Container Manager
    "pkg-Docker-dockerd.service"           # 群晖旧版 Docker 套件
    "docker.service"                       # 飞牛 fnOS / Debian / Ubuntu / CentOS
  )

  for svc in "${candidates[@]}"; do
    if systemctl list-unit-files "$svc" --no-legend 2>/dev/null | grep -q "$svc"; then
      printf '%s' "$svc"
      return 0
    fi
    if [[ -f "/etc/systemd/system/$svc" || -f "/lib/systemd/system/$svc" || -f "/usr/lib/systemd/system/$svc" ]]; then
      printf '%s' "$svc"
      return 0
    fi
  done

  return 1
}

show_status() {
  local svc="$1"
  local dropin_file="/etc/systemd/system/${svc}.d/http-proxy.conf"

  log_info "检测到 Docker systemd 服务单元: $svc"
  if [[ -f "$dropin_file" ]]; then
    log_info "当前 Drop-in 配置文件 ($dropin_file):"
    cat "$dropin_file"
  else
    log_info "未找到代理配置文件: $dropin_file"
  fi

  if command -v docker >/dev/null 2>&1; then
    log_info "Docker 当前生效代理环境变量:"
    docker info 2>/dev/null | grep -iE 'HTTP Proxy|HTTPS Proxy|No Proxy' || log_info "未检测到已生效的 Docker 代理。"
  fi
}

apply_proxy() {
  local svc="$1"
  local dropin_dir="/etc/systemd/system/${svc}.d"
  local dropin_file="${dropin_dir}/http-proxy.conf"

  if [[ -z "$PROXY_URL" ]]; then
    log_error "请通过 --proxy 指定代理地址，例如: --proxy http://192.168.1.10:7890"
    exit 1
  fi

  local content
  content="[Service]
Environment=\"HTTP_PROXY=${PROXY_URL}\"
Environment=\"HTTPS_PROXY=${PROXY_URL}\"
Environment=\"NO_PROXY=${NO_PROXY_LIST}\"
"

  if [[ "$DRY_RUN" -eq 1 ]]; then
    log_info "[Dry-Run] 目标服务: $svc"
    log_info "[Dry-Run] 将写入 $dropin_file:"
    printf '%s' "$content"
    return 0
  fi

  mkdir -p "$dropin_dir"
  printf '%s' "$content" > "$dropin_file"
  log_info "已写入配置: $dropin_file"

  log_info "重载 systemd 并重启 ${svc}..."
  systemctl daemon-reload
  systemctl restart "$svc"
  log_info "配置完成！可通过 'docker info | grep -i proxy' 验证结果。"
}

unset_proxy() {
  local svc="$1"
  local dropin_file="/etc/systemd/system/${svc}.d/http-proxy.conf"

  if [[ ! -f "$dropin_file" ]]; then
    log_warn "未发现代理配置文件 ($dropin_file)，无需清理。"
    return 0
  fi

  if [[ "$DRY_RUN" -eq 1 ]]; then
    log_info "[Dry-Run] 将删除 $dropin_file 并重启 $svc"
    return 0
  fi

  rm -f "$dropin_file"
  rmdir "/etc/systemd/system/${svc}.d" 2>/dev/null || true
  systemctl daemon-reload
  systemctl restart "$svc"
  log_info "已移除 Docker 代理配置并重启 ${svc}。"
}

main() {
  parse_args "$@"
  require_root

  if ! command -v systemctl >/dev/null 2>&1; then
    log_error "当前系统未检测到 systemctl，无法管理 systemd 服务。"
    exit 1
  fi

  local docker_svc
  if ! docker_svc="$(detect_docker_service)"; then
    log_error "未检测到 Docker systemd 服务（已检查 Container Manager、Docker 套件及 docker.service）。"
    exit 1
  fi

  case "$ACTION" in
    status) show_status "$docker_svc" ;;
    apply)  apply_proxy "$docker_svc" ;;
    unset)  unset_proxy "$docker_svc" ;;
  esac
}

main "$@"

