#!/usr/bin/env bash
# TLS 节点大厂 SNI 分流管理脚本
set -Eeuo pipefail

APP="tls-sni"
LEGACY_APP="anytls-sni"
BASE_DIR="/etc/${APP}"
STATE_FILE="${BASE_DIR}/state.env"
NGINX_CONF="${BASE_DIR}/nginx.conf"
NGINX_REJECT_SOCKET="/run/${APP}-reject.sock"
FW_HELPER="/usr/local/sbin/${APP}-fw"
SERVICE_FILE="/etc/systemd/system/${APP}.service"
QUIC_APP="${APP}-quic"
QUIC_FILTER_BIN="/usr/local/bin/${QUIC_APP}"
QUIC_FILTER_SERVICE_FILE="/etc/systemd/system/${QUIC_APP}.service"
QUIC_FILTER_SOURCE_DIR="/usr/local/src/${QUIC_APP}"
GO_VERSION="1.26.5"
GO_TOOLCHAIN_ROOT="/opt/${APP}-go/${GO_VERSION}"
GO_TMP_DIR=""
CACHE_DIR="/var/cache/${APP}"
LOG_DIR="/var/log/${APP}"
LOGROTATE_FILE="/etc/logrotate.d/${APP}"
GO_BIN=""
XBOARD_SERVICE="xboard-node.service"
XBOARD_COMMIT="0a29338e1f102a462363ce3527417029f89bab28"
XBOARD_ARCHIVE_SHA256="fe7ca4d44e0a30d01b74d01ce9e0025d5656bb0fd63dbe1634d5710404c59f90"
SINGBOX_COMMIT="2e665cb7e295949ba7c5536f9b7754f94ab78cee"
SINGBOX_ARCHIVE_SHA256="dbd9776319bba3bab9543c384b1558ecac43d590650d6ef179a85bd0d45282d5"
XBOARD_SOURCE_DIR="/usr/local/src/${APP}-xboard-node"
SINGBOX_SOURCE_DIR="/usr/local/src/${APP}-sing-box"
XBOARD_BACKUP_BIN="${BASE_DIR}/xboard-node.original"
XBOARD_PATCH_STATE="${BASE_DIR}/xboard-patch.env"
XBOARD_DROPIN_DIR="/etc/systemd/system/${XBOARD_SERVICE}.d"
XBOARD_DROPIN_FILE="${XBOARD_DROPIN_DIR}/${APP}.conf"
XBOARD_HY2_MARKER_PREFIX="/run/${APP}-xboard-hy2"
SINGBOX_SERVICE="sing-box.service"
SINGBOX_CONFIG_FILE="/etc/sing-box/config.json"
STANDALONE_SINGBOX_VERSION="1.13.15"
STANDALONE_SINGBOX_ARCHIVE_SHA256="b43456c0cb2d4d7b81664010b2149a35ed6e3f6c245d78bcc7caf27c46eca816"
STANDALONE_SINGBOX_SOURCE_DIR="/usr/local/src/${APP}-standalone-sing-box"
SING_QUIC_SOURCE_DIR="/usr/local/src/${APP}-sing-quic"
QUIC_GO_SOURCE_DIR="/usr/local/src/${APP}-quic-go"
HY2_PATCH_REVISION=2
HY2_PREBUILT=0
STANDALONE_SINGBOX_BACKUP_BIN="${BASE_DIR}/sing-box.original"
STANDALONE_SINGBOX_PATCH_STATE="${BASE_DIR}/sing-box-patch.env"
STANDALONE_SINGBOX_DROPIN_DIR="/etc/systemd/system/${SINGBOX_SERVICE}.d"
STANDALONE_SINGBOX_DROPIN_FILE="${STANDALONE_SINGBOX_DROPIN_DIR}/${APP}.conf"
LEGACY_BASE_DIR="/etc/${LEGACY_APP}"
LEGACY_STATE_FILE="${LEGACY_BASE_DIR}/state.env"
LEGACY_FW_HELPER="/usr/local/sbin/${LEGACY_APP}-fw"
LEGACY_SERVICE_FILE="/etc/systemd/system/${LEGACY_APP}.service"

info() {
  printf '[信息] %s\n' "$*"
}

ok() {
  printf '[成功] %s\n' "$*"
}

warn() {
  printf '[注意] %s\n' "$*" >&2
}

die() {
  printf '[错误] %s\n' "$*" >&2
  exit 1
}

require_root() {
  [[ ${EUID:-$(id -u)} -eq 0 ]] || die "请使用 root 用户运行此脚本。"
  [[ $(uname -s) == "Linux" ]] || die "此脚本只能在 Linux 服务器上运行。"
  command -v systemctl >/dev/null 2>&1 || die "系统必须使用 systemd。"
}

valid_port() {
  [[ ${1:-} =~ ^[0-9]+$ ]] && (( $1 >= 1 && $1 <= 65535 ))
}

valid_hostname() {
  [[ ${1:-} =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] && [[ $1 == *.* ]]
}

tcp_port_is_listening() {
  command -v ss >/dev/null 2>&1 || return 1
  ss -H -ltn "sport = :$1" 2>/dev/null | grep . >/dev/null
}

udp_port_is_listening() {
  command -v ss >/dev/null 2>&1 || return 1
  ss -H -lnu "sport = :$1" 2>/dev/null | grep . >/dev/null
}

service_owns_udp_port() {
  local service=$1 port=$2 pid
  pid=$(systemctl show --property MainPID --value "$service" 2>/dev/null || true)
  [[ $pid =~ ^[1-9][0-9]*$ ]] || return 1
  ss -H -lunp "sport = :${port}" 2>/dev/null | grep -E "pid=${pid}," >/dev/null
}

xboard_hy2_marker_file() {
  printf '%s-%s.ready\n' "$XBOARD_HY2_MARKER_PREFIX" "$1"
}

xboard_hysteria2_is_confirmed() {
  local port=$1 expected_sni=${2:-} marker marker_port marker_sni
  marker=$(xboard_hy2_marker_file "$port")
  service_owns_udp_port "$XBOARD_SERVICE" "$port" || return 1
  [[ -r $marker ]] || return 1
  read -r marker_port marker_sni <"$marker" || return 1
  [[ $marker_port == "$port" ]] || return 1
  valid_hostname "$marker_sni" || return 1
  [[ -z $expected_sni || $marker_sni == "$expected_sni" ]]
}

singbox_has_hysteria2_port() {
  local port=$1
  command -v jq >/dev/null 2>&1 || return 1
  [[ -r $SINGBOX_CONFIG_FILE ]] || return 1
  jq -e --argjson port "$port" \
    'any(.inbounds[]?; .type == "hysteria2" and .listen_port == $port)' \
    "$SINGBOX_CONFIG_FILE" >/dev/null 2>&1
}

standalone_singbox_version_supported() {
  local bin first_line version
  bin=$(find_standalone_singbox_binary 2>/dev/null) || return 1
  first_line=$("$bin" version 2>/dev/null) || return 1
  first_line=${first_line%%$'\n'*}
  version=${first_line#sing-box version }
  [[ $version == "$STANDALONE_SINGBOX_VERSION" ||
    $version == "tls-sni-${STANDALONE_SINGBOX_VERSION}" ]]
}

standalone_singbox_hysteria2_is_confirmed() {
  local port=$1
  service_owns_udp_port "$SINGBOX_SERVICE" "$port" &&
    singbox_has_hysteria2_port "$port" &&
    standalone_singbox_version_supported
}

standalone_singbox_sni_guard_is_configured() {
  local port=$1 expected_sni=$2
  [[ -r $STANDALONE_SINGBOX_DROPIN_FILE ]] || return 1
  grep -Fxq "Environment=SING_BOX_HYSTERIA2_SNI_GUARD=${expected_sni}" \
    "$STANDALONE_SINGBOX_DROPIN_FILE" &&
    grep -Fxq "Environment=SING_BOX_HYSTERIA2_SNI_GUARD_PORT=${port}" \
      "$STANDALONE_SINGBOX_DROPIN_FILE"
}

detect_udp_backend() {
  local port=$1
  if service_owns_udp_port "$XBOARD_SERVICE" "$port"; then
    printf 'xboard\n'
    return 0
  fi
  if standalone_singbox_hysteria2_is_confirmed "$port"; then
    printf 'singbox\n'
    return 0
  fi
  return 1
}

udp_backend_service() {
  case "${UDP_BACKEND:-none}" in
    xboard) printf '%s\n' "$XBOARD_SERVICE" ;;
    singbox) printf '%s\n' "$SINGBOX_SERVICE" ;;
    *) return 1 ;;
  esac
}

port_is_listening() {
  tcp_port_is_listening "$1"
}

port_is_in_use() {
  tcp_port_is_listening "$1" || udp_port_is_listening "$1"
}

find_free_udp_port() {
  local candidate=$1
  if (( candidate > 65535 )); then
    candidate=39001
  fi
  while (( candidate <= 65535 )); do
    if ! port_is_in_use "$candidate"; then
      printf '%s\n' "$candidate"
      return 0
    fi
    candidate=$((candidate + 1))
  done
  return 1
}

load_state() {
  NODE_PORT=""
  PROXY_PORT=""
  FAKE_SNI=""
  UDP_MODE="none"
  UDP_BACKEND="none"
  XBOARD_BIN_PATH=""
  SINGBOX_BIN_PATH=""
  if [[ -r $STATE_FILE ]]; then
    # 状态文件只允许 root 写入，并且值在写入前已经校验。
    # shellcheck disable=SC1090
    source "$STATE_FILE"
  elif [[ -r $LEGACY_STATE_FILE ]]; then
    # 读取旧版配置作为重新安装时的默认值。
    # shellcheck disable=SC1090
    source "$LEGACY_STATE_FILE"
  fi
  case "${UDP_MODE:-none}" in
    plain|salamander) UDP_MODE="kernel" ;;
  esac
  case "${UDP_BACKEND:-none}" in
    xboard|singbox) ;;
    *) UDP_BACKEND="none" ;;
  esac
  if [[ $UDP_MODE == kernel && $UDP_BACKEND == none ]]; then
    if [[ -r $XBOARD_PATCH_STATE || -f $XBOARD_DROPIN_FILE ]]; then
      UDP_BACKEND=xboard
    elif [[ -r $STANDALONE_SINGBOX_PATCH_STATE || -f $STANDALONE_SINGBOX_DROPIN_FILE ]]; then
      UDP_BACKEND=singbox
    fi
  fi
}

go_version_ok() {
  local go_cmd=${1:-go} version minor
  command -v "$go_cmd" >/dev/null 2>&1 || [[ -x $go_cmd ]] || return 1
  version=$("$go_cmd" version 2>/dev/null) || return 1
  [[ $version =~ go1\.([0-9]+) ]] || return 1
  minor=${BASH_REMATCH[1]}
  (( minor >= 26 ))
}

cleanup_go_tmp() {
  if [[ -n ${GO_TMP_DIR:-} ]]; then
    rm -rf -- "$GO_TMP_DIR"
    GO_TMP_DIR=""
  fi
}

ensure_go() {
  [[ $UDP_MODE != none ]] || return 0
  if go_version_ok go; then
    GO_BIN=$(command -v go)
    return 0
  fi
  if [[ -x ${GO_TOOLCHAIN_ROOT}/bin/go ]] && go_version_ok "${GO_TOOLCHAIN_ROOT}/bin/go"; then
    GO_BIN="${GO_TOOLCHAIN_ROOT}/bin/go"
    return 0
  fi

  local arch archive checksum filename download_url downloaded=0 network_mode
  local -a network_args
  case "$(uname -m)" in
    x86_64|amd64) arch=amd64; checksum=5c2c3b16caefa1d968a94c1daca04a7ca301a496d9b086e17ad77bb81393f053 ;;
    aarch64|arm64) arch=arm64; checksum=fe4789e92b1f33358680864bbe8704289e7bb5fc207d80623c308935bd696d49 ;;
    *) die "HY2 内核 SNI 模式仅支持 amd64 和 arm64。" ;;
  esac
  command -v curl >/dev/null 2>&1 || die "缺少 curl，无法下载 Go 工具链。"
  command -v sha256sum >/dev/null 2>&1 || die "缺少 sha256sum，无法校验 Go 工具链。"
  command -v tar >/dev/null 2>&1 || die "缺少 tar，无法解压 Go 工具链。"
  mkdir -p "$(dirname "$GO_TOOLCHAIN_ROOT")"
  GO_TMP_DIR=$(mktemp -d "$(dirname "$GO_TOOLCHAIN_ROOT")/.go.XXXXXX")
  trap cleanup_go_tmp EXIT
  archive="$GO_TMP_DIR/go${GO_VERSION}.linux-${arch}.tar.gz"
  filename="go${GO_VERSION}.linux-${arch}.tar.gz"
  info "正在安装 Go ${GO_VERSION}（用于本机编译 HY2 后端）..."
  for network_mode in ipv4 default; do
    network_args=()
    if [[ $network_mode == ipv4 ]]; then
      info "优先通过 IPv4 下载 Go 工具链..."
      network_args=(-4)
    fi
    for download_url in \
      "https://dl.google.com/go/${filename}" \
      "https://go.dev/dl/${filename}" \
      "https://golang.google.cn/dl/${filename}"; do
      if curl -q "${network_args[@]}" -fL --retry 1 --connect-timeout 15 \
        --max-time 180 -o "$archive" "$download_url"; then
        if printf '%s  %s\n' "$checksum" "$archive" | sha256sum -c --status; then
          downloaded=1
          break 2
        fi
        warn "Go 工具链 SHA-256 校验失败，正在尝试下一个镜像。"
      else
        info "Go 下载地址不可用，正在尝试下一个镜像..."
      fi
    done
    [[ $network_mode == ipv4 ]] && info "IPv4 下载失败，正在尝试默认网络..."
  done
  (( downloaded == 1 )) || die "未能下载通过校验的 Go ${GO_VERSION} 工具链。"
  tar -C "$GO_TMP_DIR" -xzf "$archive" || die "Go 工具链解压失败。"
  go_version_ok "$GO_TMP_DIR/go/bin/go" || die "Go 工具链未能通过版本检查。"
  rm -rf "$GO_TOOLCHAIN_ROOT"
  mv "$GO_TMP_DIR/go" "$GO_TOOLCHAIN_ROOT"
  cleanup_go_tmp
  trap - EXIT
  GO_BIN="${GO_TOOLCHAIN_ROOT}/bin/go"
  go_version_ok "$GO_BIN" || die "Go 工具链安装后版本检查失败。"
}

legacy_install_exists() {
  [[ -f $LEGACY_SERVICE_FILE || -d $LEGACY_BASE_DIR || -x $LEGACY_FW_HELPER ]]
}

cleanup_legacy_install() {
  legacy_install_exists || return 0

  if [[ -x $LEGACY_FW_HELPER ]]; then
    "$LEGACY_FW_HELPER" stop >/dev/null 2>&1 || true
  fi
  systemctl disable --now "$LEGACY_APP" >/dev/null 2>&1 || true
  rm -f "$LEGACY_SERVICE_FILE" "$LEGACY_FW_HELPER"
  rm -f "/var/log/${LEGACY_APP}.log" "/run/${LEGACY_APP}.pid"
  rm -rf "$LEGACY_BASE_DIR"
  systemctl daemon-reload
  info "已清理旧版 ${LEGACY_APP} 配置。"
}

cleanup_quic_filter() {
  systemctl disable --now "$QUIC_APP" >/dev/null 2>&1 || true
  rm -f "$QUIC_FILTER_SERVICE_FILE" "$QUIC_FILTER_BIN"
  rm -rf "$QUIC_FILTER_SOURCE_DIR"
  systemctl daemon-reload
}

confirm() {
  local answer
  read -r -p "${1:-确认继续吗？} [y/N]: " answer
  [[ $answer == "y" || $answer == "Y" ]]
}

pause_menu() {
  printf '\n'
  read -r -p "按回车键返回菜单..." _
}

find_stream_module() {
  local candidate
  for candidate in \
    /usr/lib/nginx/modules/ngx_stream_module.so \
    /usr/lib64/nginx/modules/ngx_stream_module.so \
    /usr/share/nginx/modules/ngx_stream_module.so; do
    if [[ -f $candidate ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done

  if command -v nginx >/dev/null 2>&1 &&
    nginx -V 2>&1 | grep -Eq -- '(^|[[:space:]])--with-stream([[:space:]]|$)'; then
    return 0
  fi
  return 1
}

install_dependencies() {
  local nginx_was_active=0 packages_needed=0

  command -v nginx >/dev/null 2>&1 || packages_needed=1
  command -v iptables >/dev/null 2>&1 || packages_needed=1
  command -v ss >/dev/null 2>&1 || packages_needed=1
  command -v logrotate >/dev/null 2>&1 || packages_needed=1
  find_stream_module >/dev/null 2>&1 || packages_needed=1
  if [[ $UDP_MODE != none ]]; then
    command -v curl >/dev/null 2>&1 || packages_needed=1
    command -v sha256sum >/dev/null 2>&1 || packages_needed=1
    command -v tar >/dev/null 2>&1 || packages_needed=1
  fi

  if (( packages_needed == 0 )); then
    info "所需组件已经安装。"
    return 0
  fi

  systemctl is-active --quiet nginx 2>/dev/null && nginx_was_active=1
  info "正在安装 Nginx Stream 和网络组件..."

  if command -v apt-get >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y nginx libnginx-mod-stream iptables iproute2 logrotate curl ca-certificates tar coreutils
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y nginx nginx-mod-stream iptables iproute logrotate curl ca-certificates tar coreutils
  elif command -v yum >/dev/null 2>&1; then
    yum install -y nginx nginx-mod-stream iptables iproute logrotate curl ca-certificates tar coreutils
  else
    die "仅支持 apt、dnf 或 yum 软件包管理器。"
  fi

  # 使用独立的 Stream 实例，不让新安装的系统 Nginx 占用 80 端口，
  # 从而避免影响节点后端的 HTTP-01 证书续期。
  if (( nginx_was_active == 0 )); then
    systemctl disable --now nginx >/dev/null 2>&1 || true
  fi

  command -v nginx >/dev/null 2>&1 || die "Nginx 安装失败。"
  command -v iptables >/dev/null 2>&1 || die "iptables 安装失败。"
  command -v ss >/dev/null 2>&1 || die "iproute2 安装失败。"
  command -v logrotate >/dev/null 2>&1 || die "logrotate 安装失败。"
  if [[ $UDP_MODE != none ]]; then
    command -v curl >/dev/null 2>&1 || die "缺少 curl，无法下载 HY2 后端。"
    command -v sha256sum >/dev/null 2>&1 || die "缺少 sha256sum，无法校验 HY2 后端。"
    command -v tar >/dev/null 2>&1 || die "缺少 tar，无法解压 HY2 后端。"
  fi
  find_stream_module >/dev/null 2>&1 || die "没有找到 Nginx Stream 模块。"
}

ensure_hy2_command() {
  local dependency=$1
  command -v "$dependency" >/dev/null 2>&1 && return 0
  info "正在安装 HY2 所需组件 ${dependency}..."
  if command -v apt-get >/dev/null 2>&1; then
    apt-get update || die "无法更新软件包索引。"
    DEBIAN_FRONTEND=noninteractive apt-get install -y "$dependency" || die "${dependency} 安装失败。"
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y "$dependency" || die "${dependency} 安装失败。"
  elif command -v yum >/dev/null 2>&1; then
    yum install -y "$dependency" || die "${dependency} 安装失败。"
  fi
  command -v "$dependency" >/dev/null 2>&1 || die "缺少 HY2 所需组件 ${dependency}。"
}

write_state() {
  umask 077
  mkdir -p "$BASE_DIR"
  cat >"$STATE_FILE" <<EOF
NODE_PORT=$NODE_PORT
PROXY_PORT=$PROXY_PORT
FAKE_SNI=$FAKE_SNI
UDP_MODE=$UDP_MODE
UDP_BACKEND=${UDP_BACKEND:-none}
XBOARD_BIN_PATH=${XBOARD_BIN_PATH:-}
SINGBOX_BIN_PATH=${SINGBOX_BIN_PATH:-}
EOF
  chmod 0600 "$STATE_FILE"
}

find_xboard_binary() {
  local candidate pid
  if [[ -n ${XBOARD_BIN_PATH:-} && -x $XBOARD_BIN_PATH ]]; then
    printf '%s\n' "$XBOARD_BIN_PATH"
    return 0
  fi
  pid=$(systemctl show --property MainPID --value "$XBOARD_SERVICE" 2>/dev/null || true)
  if [[ $pid =~ ^[1-9][0-9]*$ ]]; then
    candidate=$(readlink -f "/proc/${pid}/exe" 2>/dev/null || true)
    if [[ -n $candidate && -x $candidate ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  fi
  for candidate in \
    /usr/local/bin/xboard-node \
    /usr/bin/xboard-node \
    /usr/local/xboard-node/xboard-node \
    /opt/xboard-node/xboard-node; do
    if [[ -x $candidate ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  candidate=$(command -v xboard-node 2>/dev/null || true)
  if [[ -n $candidate && -x $candidate ]]; then
    printf '%s\n' "$candidate"
    return 0
  fi
  return 1
}

sha256_file() {
  sha256sum "$1" | awk '{print $1}'
}

hy2_backend_patch_is_current() {
  local state pid service expected_hash actual_hash
  case $UDP_BACKEND in
    xboard) state=$XBOARD_PATCH_STATE ;;
    singbox) state=$STANDALONE_SINGBOX_PATCH_STATE ;;
    *) return 1 ;;
  esac
  [[ -r $state ]] || return 1
  grep -Fxq "HY2_PATCH_REVISION=$HY2_PATCH_REVISION" "$state" || return 1
  wait_for_configured_udp_backend || return 1
  service=$(udp_backend_service) || return 1
  pid=$(systemctl show --property MainPID --value "$service") || return 1
  [[ $pid =~ ^[1-9][0-9]*$ ]] || return 1
  expected_hash=$(awk -F= '$1 == "PATCHED_SHA256" { print $2; exit }' "$state") || return 1
  [[ $expected_hash =~ ^[a-f0-9]{64}$ ]] || return 1
  actual_hash=$(sha256_file "/proc/${pid}/exe") || return 1
  [[ $actual_hash == "$expected_hash" ]]
}

download_source_archive() {
  local name=$1 url=$2 checksum=$3 destination=$4 archive=$5
  info "正在下载固定版本的 ${name} 源码..."
  curl -fL --retry 3 --connect-timeout 15 -o "$archive" "$url"
  printf '%s  %s\n' "$checksum" "$archive" | sha256sum -c - >/dev/null ||
    die "${name} 源码校验失败。"
  rm -rf "$destination"
  mkdir -p "$destination"
  tar -xzf "$archive" -C "$destination" --strip-components=1
}

write_xboard_source_patches() {
  local patch_dir=$1
  cat >"${patch_dir}/sing-box-sni-guard.patch" <<'PATCH'
--- a/option/tls.go
+++ b/option/tls.go
@@ -12,6 +12,7 @@
 type InboundTLSOptions struct {
 	Enabled                          bool                                `json:"enabled,omitempty"`
 	ServerName                       string                              `json:"server_name,omitempty"`
+	StrictServerName                 bool                                `json:"strict_server_name,omitempty"`
 	Insecure                         bool                                `json:"insecure,omitempty"`
 	ALPN                             badoption.Listable[string]          `json:"alpn,omitempty"`
 	MinVersion                       string                              `json:"min_version,omitempty"`
--- a/common/tls/std_server.go
+++ b/common/tls/std_server.go
@@ -369,6 +369,16 @@
 		echKeyPath:            echKeyPath,
 	}
 	serverConfig.config.GetConfigForClient = func(info *tls.ClientHelloInfo) (*tls.Config, error) {
+		if options.StrictServerName {
+			expectedServerName := strings.TrimSuffix(strings.ToLower(strings.TrimSpace(options.ServerName)), ".")
+			clientServerName := strings.TrimSuffix(strings.ToLower(strings.TrimSpace(info.ServerName)), ".")
+			if expectedServerName == "" {
+				return nil, E.New("tls: strict_server_name requires server_name")
+			}
+			if clientServerName != expectedServerName {
+				return nil, E.New("tls: rejected client SNI")
+			}
+		}
 		serverConfig.access.Lock()
 		defer serverConfig.access.Unlock()
 		return serverConfig.config, nil
--- /dev/null
+++ b/common/tls/strict_server_name_test.go
@@ -0,0 +1,36 @@
+package tls
+
+import (
+	"context"
+	stdTLS "crypto/tls"
+	"testing"
+
+	boxLog "github.com/sagernet/sing-box/log"
+	"github.com/sagernet/sing-box/option"
+)
+
+func TestStrictServerName(t *testing.T) {
+	serverConfig, err := NewSTDServer(context.Background(), boxLog.NewNOPFactory().Logger(), option.InboundTLSOptions{
+		Enabled:          true,
+		ServerName:       "www.itunes.com",
+		StrictServerName: true,
+		Insecure:         true,
+	})
+	if err != nil {
+		t.Fatal(err)
+	}
+	stdConfig, err := serverConfig.STDConfig()
+	if err != nil {
+		t.Fatal(err)
+	}
+	for _, serverName := range []string{"www.itunes.com", "WWW.ITUNES.COM."} {
+		if _, err = stdConfig.GetConfigForClient(&stdTLS.ClientHelloInfo{ServerName: serverName}); err != nil {
+			t.Fatalf("expected %q to pass: %v", serverName, err)
+		}
+	}
+	for _, serverName := range []string{"", "mtth.mm1998.com"} {
+		if _, err = stdConfig.GetConfigForClient(&stdTLS.ClientHelloInfo{ServerName: serverName}); err == nil {
+			t.Fatalf("expected %q to be rejected", serverName)
+		}
+	}
+}
PATCH

  cat >"${patch_dir}/xboard-node-sni-guard.patch" <<'PATCH'
--- a/internal/kernel/singbox/config.go
+++ b/internal/kernel/singbox/config.go
@@ -4,6 +4,7 @@
 	"encoding/base64"
 	"fmt"
 	"net"
+	"os"
 	"path/filepath"
 	"strconv"
 	"strings"
@@ -430,6 +431,7 @@
 }
 
 func buildInbound(nc *model.NodeSpec, users []model.UserSpec, tc kernel.TLSCert) M {
+	clearHysteria2SNIGuardMarker(nc)
 	base := M{
 		"tag":         nc.Protocol + "-in",
 		"listen":      "::",
@@ -678,6 +680,16 @@
 	if tls == nil {
 		nlog.Core().Warn("hysteria requires TLS certificate files on disk; configure cert_mode (self, file, http, dns, or content). Sing-box will not start this inbound without tls.")
 		return base
+	}
+	if guardedServerName, markerPath, guarded := hysteria2SNIGuard(nc); guarded {
+		tls["server_name"] = guardedServerName
+		tls["strict_server_name"] = true
+		if markerPath != "" {
+			content := fmt.Sprintf("%d %s\n", nc.ServerPort, guardedServerName)
+			if err := os.WriteFile(markerPath, []byte(content), 0o600); err != nil {
+				nlog.Core().Warn("cannot write hysteria2 SNI guard marker", "error", err)
+			}
+		}
 	}
 	// Hysteria/Hysteria2 uses QUIC and requires ALPN; default to h3 if not set.
 	if _, ok := tls["alpn"]; !ok {
@@ -685,8 +697,36 @@
 	}
 	base["tls"] = tls
 	return base
+}
+
+func hysteria2SNIGuard(nc *model.NodeSpec) (string, string, bool) {
+	if nc == nil || nc.Protocol != "hysteria" || nc.Version != 2 {
+		return "", "", false
+	}
+	serverName := strings.TrimSpace(os.Getenv("XBOARD_HYSTERIA2_SNI_GUARD"))
+	portText := strings.TrimSpace(os.Getenv("XBOARD_HYSTERIA2_SNI_GUARD_PORT"))
+	port, err := strconv.Atoi(portText)
+	if serverName == "" || err != nil || port != nc.ServerPort {
+		return "", "", false
+	}
+	markerPath := strings.TrimSpace(os.Getenv("XBOARD_HYSTERIA2_SNI_GUARD_MARKER"))
+	return serverName, markerPath, true
 }
 
+func clearHysteria2SNIGuardMarker(nc *model.NodeSpec) {
+	if nc == nil {
+		return
+	}
+	port, err := strconv.Atoi(strings.TrimSpace(os.Getenv("XBOARD_HYSTERIA2_SNI_GUARD_PORT")))
+	if err != nil || port != nc.ServerPort {
+		return
+	}
+	markerPath := strings.TrimSpace(os.Getenv("XBOARD_HYSTERIA2_SNI_GUARD_MARKER"))
+	if markerPath != "" {
+		_ = os.Remove(markerPath)
+	}
+}
+
 func buildTUIC(base M, nc *model.NodeSpec, users []model.UserSpec, tc kernel.TLSCert) M {
 	base["type"] = "tuic"
 
--- a/internal/kernel/singbox/config_test.go
+++ b/internal/kernel/singbox/config_test.go
@@ -2,6 +2,8 @@
 
 import (
 	"encoding/json"
+	"os"
+	"path/filepath"
 	"reflect"
 	"testing"
 
@@ -336,6 +338,44 @@
 	assertMapValue(t, tls, "enabled", true)
 }
 
+func TestBuildInbound_Hysteria2_WithSNIGuard(t *testing.T) {
+	markerPath := filepath.Join(t.TempDir(), "hysteria2.ready")
+	t.Setenv("XBOARD_HYSTERIA2_SNI_GUARD", "www.itunes.com")
+	t.Setenv("XBOARD_HYSTERIA2_SNI_GUARD_PORT", "444")
+	t.Setenv("XBOARD_HYSTERIA2_SNI_GUARD_MARKER", markerPath)
+	nc := &panel.NodeConfig{
+		Protocol:   "hysteria",
+		ServerPort: 444,
+		Version:    2,
+	}
+	inbound := buildInbound(testNodeSpec(nc), testUsers, kernel.TLSCert{CertPEM: []byte("CERT"), KeyPEM: []byte("KEY")})
+	tls := inbound["tls"].(M)
+	assertMapValue(t, tls, "server_name", "www.itunes.com")
+	assertMapValue(t, tls, "strict_server_name", true)
+	marker, err := os.ReadFile(markerPath)
+	if err != nil {
+		t.Fatal(err)
+	}
+	if string(marker) != "444 www.itunes.com\n" {
+		t.Fatalf("unexpected SNI guard marker: %q", marker)
+	}
+
+	// A different protocol on the same UDP port must clear the marker.
+	tuic := &panel.NodeConfig{Protocol: "tuic", ServerPort: 444}
+	buildInbound(testNodeSpec(tuic), testUsers, kernel.TLSCert{CertPEM: []byte("CERT"), KeyPEM: []byte("KEY")})
+	if _, err = os.Stat(markerPath); !os.IsNotExist(err) {
+		t.Fatalf("SNI guard marker was not cleared for TUIC: %v", err)
+	}
+
+	// Hysteria v1 on the selected port must not receive the strict SNI guard.
+	hy1 := &panel.NodeConfig{Protocol: "hysteria", ServerPort: 444, Version: 1}
+	inbound = buildInbound(testNodeSpec(hy1), testUsers, kernel.TLSCert{CertPEM: []byte("CERT"), KeyPEM: []byte("KEY")})
+	tls = inbound["tls"].(M)
+	if _, exists := tls["strict_server_name"]; exists {
+		t.Fatal("SNI guard leaked to Hysteria v1")
+	}
+}
+
 func TestBuildInbound_Hysteria2_WithObfs(t *testing.T) {
 	nc := &panel.NodeConfig{
 		Protocol:     "hysteria",
PATCH
  chmod 0600 "${patch_dir}"/*.patch
}

build_patched_xboard() {
  local tmp_dir xboard_archive singbox_archive output
  local GOPROXY=${GOPROXY:-}
  if [[ -z $GOPROXY ]]; then
    GOPROXY='https://proxy.golang.org|https://goproxy.cn|direct'
  fi
  export GOPROXY
  systemctl cat "$XBOARD_SERVICE" >/dev/null 2>&1 ||
    die "没有找到 ${XBOARD_SERVICE}，请先安装并对接 xboard-node。"

  tmp_dir=$(mktemp -d)
  xboard_archive="${tmp_dir}/xboard-node.tar.gz"
  singbox_archive="${tmp_dir}/sing-box.tar.gz"
  write_xboard_source_patches "$tmp_dir"

  download_source_archive \
    "xboard-node" \
    "https://github.com/cedar2025/Xboard-Node/archive/${XBOARD_COMMIT}.tar.gz" \
    "$XBOARD_ARCHIVE_SHA256" \
    "$XBOARD_SOURCE_DIR" \
    "$xboard_archive"
  download_source_archive \
    "sing-box" \
    "https://github.com/cedar2025/sing-box/archive/${SINGBOX_COMMIT}.tar.gz" \
    "$SINGBOX_ARCHIVE_SHA256" \
    "$SINGBOX_SOURCE_DIR" \
    "$singbox_archive"

  patch --batch --forward -d "$SINGBOX_SOURCE_DIR" -p1 <"${tmp_dir}/sing-box-sni-guard.patch"
  patch --batch --forward -d "$XBOARD_SOURCE_DIR" -p1 <"${tmp_dir}/xboard-node-sni-guard.patch"
  prepare_quic_traffic_patches "$SINGBOX_SOURCE_DIR"

  mkdir -p "$CACHE_DIR/mod" "$CACHE_DIR/build"
  (
    cd "$SINGBOX_SOURCE_DIR"
    CGO_ENABLED=0 GOTOOLCHAIN=local \
      GOMODCACHE="$CACHE_DIR/mod" GOCACHE="$CACHE_DIR/build" \
      "$GO_BIN" test ./common/tls
  )
  (
    cd "$XBOARD_SOURCE_DIR"
    GOTOOLCHAIN=local "$GO_BIN" mod edit \
      -replace="github.com/sagernet/sing-box=${SINGBOX_SOURCE_DIR}" \
      -replace="github.com/sagernet/sing-quic=${SING_QUIC_SOURCE_DIR}" \
      -replace="github.com/sagernet/quic-go=${QUIC_GO_SOURCE_DIR}"
    CGO_ENABLED=0 GOTOOLCHAIN=local \
      GOMODCACHE="$CACHE_DIR/mod" GOCACHE="$CACHE_DIR/build" \
      "$GO_BIN" test ./internal/kernel/singbox
    CGO_ENABLED=0 GOTOOLCHAIN=local \
      GOMODCACHE="$CACHE_DIR/mod" GOCACHE="$CACHE_DIR/build" \
      "$GO_BIN" build \
        -trimpath \
        -tags "with_quic with_utls with_wireguard with_acme with_clash_api" \
        -ldflags "-s -w -X main.version=tls-sni-${XBOARD_COMMIT:0:12}" \
        -o xboard-node.tls-sni ./cmd/xboard-node
  )
  output="${XBOARD_SOURCE_DIR}/xboard-node.tls-sni"
  [[ -x $output ]] || die "补丁版 xboard-node 构建失败。"
  "$GO_BIN" version -m "$output" >/dev/null 2>&1 || die "补丁版 xboard-node 校验失败。"
  rm -rf "$tmp_dir"
}

write_xboard_dropin() {
  local marker
  marker=$(xboard_hy2_marker_file "$NODE_PORT")
  mkdir -p "$XBOARD_DROPIN_DIR" || return 1
  cat >"$XBOARD_DROPIN_FILE" <<EOF || return 1
[Service]
Environment=XBOARD_HYSTERIA2_SNI_GUARD=${FAKE_SNI}
Environment=XBOARD_HYSTERIA2_SNI_GUARD_PORT=${NODE_PORT}
Environment=XBOARD_HYSTERIA2_SNI_GUARD_MARKER=${marker}
EOF
  chmod 0644 "$XBOARD_DROPIN_FILE"
}

wait_for_xboard_udp() {
  local attempt marker marker_value
  marker=$(xboard_hy2_marker_file "$NODE_PORT")
  for attempt in $(seq 1 30); do
    if systemctl is-active --quiet "$XBOARD_SERVICE" && service_owns_udp_port "$XBOARD_SERVICE" "$NODE_PORT"; then
      if [[ -r $marker ]]; then
        marker_value=$(<"$marker")
        [[ $marker_value == "$NODE_PORT $FAKE_SNI" ]] && return 0
      fi
      # The patched core writes the marker before binding the matching HY2
      # inbound. Owning the UDP port without it proves this is not that HY2.
      return 2
    fi
    systemctl is-failed --quiet "$XBOARD_SERVICE" && return 1
    sleep 1
  done
  return 1
}

install_patched_xboard() {
  local fallback_result=$1
  local built_bin current_bin current_sha previous_patched_sha=""
  local rollback_bin rollback_dropin patched_sha marker start_status=0 had_dropin=0
  current_bin=$(find_xboard_binary) ||
    die "没有找到 xboard-node 可执行文件。"
  [[ $current_bin != *[[:space:]]* ]] || die "xboard-node 路径包含空白字符，无法安全处理。"
  XBOARD_BIN_PATH=$current_bin

  built_bin="${XBOARD_SOURCE_DIR}/xboard-node.tls-sni"
  mkdir -p "$BASE_DIR" || die "无法创建 HY2 状态目录。"
  current_sha=$(sha256_file "$current_bin") || die "无法校验现有 xboard-node。"
  if [[ -r $XBOARD_PATCH_STATE ]]; then
    previous_patched_sha=$(awk -F= '$1 == "PATCHED_SHA256" { print $2; exit }' "$XBOARD_PATCH_STATE")
  fi
  if [[ ! -s $XBOARD_BACKUP_BIN ]]; then
    install -m 0755 "$current_bin" "$XBOARD_BACKUP_BIN" || die "无法备份 xboard-node。"
  elif [[ -n $previous_patched_sha && $current_sha != "$previous_patched_sha" ]]; then
    # 节点管理程序可能已在补丁安装后升级二进制，更新恢复基线。
    install -m 0755 "$current_bin" "$XBOARD_BACKUP_BIN" || die "无法备份 xboard-node。"
  fi

  rollback_bin=$(mktemp) || die "无法创建 HY2 回滚文件。"
  install -m 0755 "$current_bin" "$rollback_bin" || die "无法备份当前 HY2 后端。"
  rollback_dropin="${rollback_bin}.dropin"
  if [[ -f $XBOARD_DROPIN_FILE ]]; then
    cp -a "$XBOARD_DROPIN_FILE" "$rollback_dropin" || die "无法备份 xboard-node 服务配置。"
    had_dropin=1
  fi

  systemctl stop "$XBOARD_SERVICE" || die "无法停止 xboard-node，备份位于 ${rollback_bin}。"
  marker=$(xboard_hy2_marker_file "$NODE_PORT")

  if ! rm -f "$marker" || ! write_xboard_dropin || ! install -m 0755 "$built_bin" "$current_bin" ||
    ! systemctl daemon-reload || ! systemctl start "$XBOARD_SERVICE"; then
    start_status=1
  else
    wait_for_xboard_udp || start_status=$?
  fi
  if (( start_status != 0 )); then
    if (( start_status == 2 )); then
      warn "xboard-node 的 UDP ${NODE_PORT} 不是面板下发的 Hysteria2，正在恢复原版。"
    else
      warn "补丁版 xboard-node 启动失败，正在自动回滚。"
    fi
    systemctl stop "$XBOARD_SERVICE" || die "无法停止新版 xboard-node，备份位于 ${rollback_bin}。"
    install -m 0755 "$rollback_bin" "$current_bin" || die "还原 xboard-node 文件失败，备份位于 ${rollback_bin}。"
    rm -f "$marker" || die "无法清理 HY2 启动标记。"
    if (( had_dropin == 1 )); then
      install -m 0644 "$rollback_dropin" "$XBOARD_DROPIN_FILE" ||
        die "还原 xboard-node 服务配置失败，备份位于 ${rollback_bin}。"
    else
      rm -f "$XBOARD_DROPIN_FILE" || die "无法移除新版 xboard-node 服务配置。"
    fi
    systemctl reset-failed "$XBOARD_SERVICE" >/dev/null 2>&1 || true
    if ! systemctl daemon-reload || ! systemctl start "$XBOARD_SERVICE" || ! wait_for_udp_service "$XBOARD_SERVICE"; then
      die "已还原旧版 xboard-node 文件，但 UDP 监听恢复失败。备份位于 ${rollback_bin}。"
    fi
    rm -f "$rollback_bin" "$rollback_dropin"
    if (( HY2_PREBUILT )); then
      return 1
    fi
    if (( start_status == 2 )); then
      printf -v "$fallback_result" '%d' 1
      return
    fi
    die "补丁版 xboard-node 未能监听 UDP ${NODE_PORT}，原二进制已经恢复。"
  fi

  patched_sha=$(sha256_file "$current_bin") || die "无法校验已安装文件，备份位于 ${rollback_bin}。"
  umask 077
  cat >"$XBOARD_PATCH_STATE" <<EOF || die "无法写入 HY2 状态，备份位于 ${rollback_bin}。"
XBOARD_BIN_PATH=$current_bin
PATCHED_SHA256=$patched_sha
XBOARD_COMMIT=$XBOARD_COMMIT
SINGBOX_COMMIT=$SINGBOX_COMMIT
HY2_PATCH_REVISION=$HY2_PATCH_REVISION
EOF
  chmod 0600 "$XBOARD_PATCH_STATE" || die "无法设置 HY2 状态文件权限。"
  rm -f "$rollback_bin" "$rollback_dropin"
  ok "xboard-node 已替换为内核 SNI 校验版本。"
}

restore_xboard_node() {
  local current_sha="" marker_sha="" restore_bin=""
  if [[ -r $XBOARD_PATCH_STATE ]]; then
    # shellcheck disable=SC1090
    source "$XBOARD_PATCH_STATE"
    marker_sha=${PATCHED_SHA256:-}
    restore_bin=${XBOARD_BIN_PATH:-}
  fi
  if [[ -z $restore_bin ]]; then
    restore_bin=$(find_xboard_binary 2>/dev/null || true)
  fi

  rm -f "$XBOARD_DROPIN_FILE"
  rmdir "$XBOARD_DROPIN_DIR" >/dev/null 2>&1 || true
  systemctl daemon-reload

  if [[ -n $restore_bin && -x $restore_bin && -s $XBOARD_BACKUP_BIN ]]; then
    current_sha=$(sha256_file "$restore_bin")
    if [[ -z $marker_sha || $current_sha == "$marker_sha" ]]; then
      systemctl stop "$XBOARD_SERVICE" >/dev/null 2>&1 || true
      install -m 0755 "$XBOARD_BACKUP_BIN" "$restore_bin"
      systemctl start "$XBOARD_SERVICE" >/dev/null 2>&1 || true
      info "已恢复原版 xboard-node。"
    else
      warn "xboard-node 在安装补丁后又被修改，未覆盖当前二进制；仅移除了 SNI 环境配置。"
      systemctl restart "$XBOARD_SERVICE" >/dev/null 2>&1 || true
    fi
  fi
  rm -f "$XBOARD_PATCH_STATE" "$XBOARD_BACKUP_BIN"
  rm -f "${XBOARD_HY2_MARKER_PREFIX}-"*.ready
  rm -rf "$XBOARD_SOURCE_DIR" "$SINGBOX_SOURCE_DIR" "$SING_QUIC_SOURCE_DIR" "$QUIC_GO_SOURCE_DIR"
}

find_standalone_singbox_binary() {
  local candidate pid
  if [[ -n ${SINGBOX_BIN_PATH:-} && -x $SINGBOX_BIN_PATH ]]; then
    printf '%s\n' "$SINGBOX_BIN_PATH"
    return 0
  fi
  pid=$(systemctl show --property MainPID --value "$SINGBOX_SERVICE" 2>/dev/null || true)
  if [[ $pid =~ ^[1-9][0-9]*$ ]]; then
    candidate=$(readlink -f "/proc/${pid}/exe" 2>/dev/null || true)
    if [[ -n $candidate && -x $candidate ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  fi
  for candidate in /usr/local/bin/sing-box /usr/bin/sing-box; do
    if [[ -x $candidate ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  candidate=$(command -v sing-box 2>/dev/null || true)
  if [[ -n $candidate && -x $candidate ]]; then
    printf '%s\n' "$candidate"
    return 0
  fi
  return 1
}

write_standalone_singbox_patch() {
  local patch_file=$1
  cat >"$patch_file" <<'PATCH'
--- a/option/tls.go
+++ b/option/tls.go
@@ -12,6 +12,7 @@
 type InboundTLSOptions struct {
 	Enabled                          bool                                `json:"enabled,omitempty"`
 	ServerName                       string                              `json:"server_name,omitempty"`
+	StrictServerName                 bool                                `json:"strict_server_name,omitempty"`
 	Insecure                         bool                                `json:"insecure,omitempty"`
 	ALPN                             badoption.Listable[string]          `json:"alpn,omitempty"`
 	MinVersion                       string                              `json:"min_version,omitempty"`
--- a/common/tls/std_server.go
+++ b/common/tls/std_server.go
@@ -371,6 +371,16 @@
 		echKeyPath:            echKeyPath,
 	}
 	serverConfig.config.GetConfigForClient = func(info *tls.ClientHelloInfo) (*tls.Config, error) {
+		if options.StrictServerName {
+			expectedServerName := strings.TrimSuffix(strings.ToLower(strings.TrimSpace(options.ServerName)), ".")
+			clientServerName := strings.TrimSuffix(strings.ToLower(strings.TrimSpace(info.ServerName)), ".")
+			if expectedServerName == "" {
+				return nil, E.New("tls: strict_server_name requires server_name")
+			}
+			if clientServerName != expectedServerName {
+				return nil, E.New("tls: rejected client SNI")
+			}
+		}
 		serverConfig.access.Lock()
 		defer serverConfig.access.Unlock()
 		return serverConfig.config, nil
--- /dev/null
+++ b/common/tls/strict_server_name_test.go
@@ -0,0 +1,36 @@
+package tls
+
+import (
+	"context"
+	stdTLS "crypto/tls"
+	"testing"
+
+	boxLog "github.com/sagernet/sing-box/log"
+	"github.com/sagernet/sing-box/option"
+)
+
+func TestStrictServerName(t *testing.T) {
+	serverConfig, err := NewSTDServer(context.Background(), boxLog.NewNOPFactory().Logger(), option.InboundTLSOptions{
+		Enabled:          true,
+		ServerName:       "www.itunes.com",
+		StrictServerName: true,
+		Insecure:         true,
+	})
+	if err != nil {
+		t.Fatal(err)
+	}
+	stdConfig, err := serverConfig.STDConfig()
+	if err != nil {
+		t.Fatal(err)
+	}
+	for _, serverName := range []string{"www.itunes.com", "WWW.ITUNES.COM."} {
+		if _, err = stdConfig.GetConfigForClient(&stdTLS.ClientHelloInfo{ServerName: serverName}); err != nil {
+			t.Fatalf("expected %q to pass: %v", serverName, err)
+		}
+	}
+	for _, serverName := range []string{"", "mtth.mm1998.com"} {
+		if _, err = stdConfig.GetConfigForClient(&stdTLS.ClientHelloInfo{ServerName: serverName}); err == nil {
+			t.Fatalf("expected %q to be rejected", serverName)
+		}
+	}
+}
--- a/protocol/hysteria2/inbound.go
+++ b/protocol/hysteria2/inbound.go
@@ -6,6 +6,9 @@
 	"net/http"
 	"net/http/httputil"
 	"net/url"
+	"os"
+	"strconv"
+	"strings"
 	"time"
 
 	"github.com/sagernet/sing-box/adapter"
@@ -38,11 +41,26 @@
 	userNameList []string
 }
 
+func applySNIGuard(options *option.Hysteria2InboundOptions) {
+	serverName := strings.TrimSpace(os.Getenv("SING_BOX_HYSTERIA2_SNI_GUARD"))
+	portText := strings.TrimSpace(os.Getenv("SING_BOX_HYSTERIA2_SNI_GUARD_PORT"))
+	if serverName == "" || portText == "" || options.TLS == nil || !options.TLS.Enabled {
+		return
+	}
+	port, err := strconv.ParseUint(portText, 10, 16)
+	if err != nil || uint16(port) != options.ListenPort {
+		return
+	}
+	options.TLS.ServerName = serverName
+	options.TLS.StrictServerName = true
+}
+
 func NewInbound(ctx context.Context, router adapter.Router, logger log.ContextLogger, tag string, options option.Hysteria2InboundOptions) (adapter.Inbound, error) {
 	options.UDPFragmentDefault = true
 	if options.TLS == nil || !options.TLS.Enabled {
 		return nil, C.ErrTLSRequired
 	}
+	applySNIGuard(&options)
 	tlsConfig, err := tls.NewServer(ctx, logger, common.PtrValueOrDefault(options.TLS))
 	if err != nil {
 		return nil, err
--- /dev/null
+++ b/protocol/hysteria2/sni_guard_test.go
@@ -0,0 +1,33 @@
+package hysteria2
+
+import (
+	"testing"
+
+	"github.com/sagernet/sing-box/option"
+)
+
+func TestApplySNIGuard(t *testing.T) {
+	t.Setenv("SING_BOX_HYSTERIA2_SNI_GUARD", "www.itunes.com")
+	t.Setenv("SING_BOX_HYSTERIA2_SNI_GUARD_PORT", "8446")
+	matching := option.Hysteria2InboundOptions{
+		ListenOptions: option.ListenOptions{ListenPort: 8446},
+		InboundTLSOptionsContainer: option.InboundTLSOptionsContainer{TLS: &option.InboundTLSOptions{
+			Enabled: true,
+		}},
+	}
+	applySNIGuard(&matching)
+	if matching.TLS.ServerName != "www.itunes.com" || !matching.TLS.StrictServerName {
+		t.Fatal("matching Hysteria2 inbound did not receive the SNI guard")
+	}
+
+	nonMatching := option.Hysteria2InboundOptions{
+		ListenOptions: option.ListenOptions{ListenPort: 9443},
+		InboundTLSOptionsContainer: option.InboundTLSOptionsContainer{TLS: &option.InboundTLSOptions{
+			Enabled: true,
+		}},
+	}
+	applySNIGuard(&nonMatching)
+	if nonMatching.TLS.StrictServerName {
+		t.Fatal("SNI guard leaked to a different Hysteria2 port")
+	}
+}
PATCH
  chmod 0600 "$patch_file"
}

write_quic_traffic_patches() {
  local quic_patch=$1 sing_quic_patch=$2
  cat >"$quic_patch" <<'PATCH'
--- a/packet_packer.go
+++ b/packet_packer.go
@@ -5,7 +5,10 @@
 	"encoding/binary"
 	"errors"
 	"fmt"
+	"math"
 	"math/rand/v2"
+	"sync/atomic"
+	"time"
 
 	"github.com/sagernet/quic-go/internal/ackhandler"
 	"github.com/sagernet/quic-go/internal/handshake"
@@ -137,6 +140,14 @@
 	numNonAckElicitingAcks int
 
 	peekTimes int
+
+	adaptiveTrafficPadding atomic.Bool
+	trafficPaddingBudget   protocol.ByteCount
+	trafficPaddingCap      protocol.ByteCount
+	trafficBacklog         float64
+	lastTrafficPacket      monotime.Time
+	lastTrafficWasPending  bool
+	trafficRand            rand.Rand
 }
 
 const DatagramFrameMaxPeekTimes = 10
@@ -158,6 +169,10 @@
 ) *packetPacker {
 	var b [16]byte
 	_, _ = crand.Read(b[:])
+	var paddingSeed [16]byte
+	_, _ = crand.Read(paddingSeed[:])
+	trafficRand := rand.New(rand.NewPCG(binary.BigEndian.Uint64(paddingSeed[:8]), binary.BigEndian.Uint64(paddingSeed[8:])))
+	trafficPaddingCap := protocol.ByteCount(768 + trafficRand.IntN(433))
 
 	return &packetPacker{
 		cryptoSetup:         cryptoSetup,
@@ -171,6 +186,8 @@
 		framer:              framer,
 		acks:                acks,
 		rand:                *rand.New(rand.NewPCG(binary.BigEndian.Uint64(b[:8]), binary.BigEndian.Uint64(b[8:]))),
+		trafficRand:         *trafficRand,
+		trafficPaddingCap:   trafficPaddingCap,
 		pnManager:           packetNumberManager,
 	}
 }
@@ -341,6 +358,8 @@
 		initialPayload, handshakePayload, zeroRTTPayload, oneRTTPayload payload
 		oneRTTPacketNumber                                              protocol.PacketNumber
 		oneRTTPacketNumberLen                                           protocol.PacketNumberLen
+		oneRTTPadding                                                   protocol.ByteCount
+		oneRTTMaxSize                                                   protocol.ByteCount
 	)
 	// Try packing an Initial packet.
 	initialSealer, err := p.cryptoSetup.GetInitialSealer()
@@ -402,9 +421,14 @@
 			connID = p.getDestConnID()
 			oneRTTPacketNumber, oneRTTPacketNumberLen = p.pnManager.PeekPacketNumber(protocol.Encryption1RTT)
 			hdrLen := wire.ShortHeaderLen(connID, oneRTTPacketNumberLen)
-			oneRTTPayload = p.maybeGetShortHeaderPacket(oneRTTSealer, hdrLen, maxSize-size, onlyAck, now, v)
+			oneRTTMaxSize = maxSize - size
+			oneRTTPayload = p.maybeGetShortHeaderPacket(oneRTTSealer, hdrLen, oneRTTMaxSize, onlyAck, now, v)
 			if oneRTTPayload.length > 0 {
-				size += p.shortHeaderPacketLength(connID, oneRTTPacketNumberLen, oneRTTPayload) + protocol.ByteCount(oneRTTSealer.Overhead())
+				packetSize := p.shortHeaderPacketLength(connID, oneRTTPacketNumberLen, oneRTTPayload) + protocol.ByteCount(oneRTTSealer.Overhead())
+				if !onlyAck && p.adaptiveTrafficPadding.Load() {
+					oneRTTPadding = p.adaptivePadding(oneRTTPayload, packetSize, oneRTTMaxSize, p.hasPendingData(), now)
+				}
+				size += packetSize + oneRTTPadding
 			}
 		} else if p.perspective == protocol.PerspectiveClient && !onlyAck { // 0-RTT packets can't contain ACK frames
 			var err error
@@ -455,7 +479,7 @@
 		}
 		packet.longHdrPackets = append(packet.longHdrPackets, longHdrPacket)
 	} else if oneRTTPayload.length > 0 {
-		shp, err := p.appendShortHeaderPacket(buffer, connID, oneRTTPacketNumber, oneRTTPacketNumberLen, kp, oneRTTPayload, 0, maxSize, oneRTTSealer, false, v)
+		shp, err := p.appendShortHeaderPacket(buffer, connID, oneRTTPacketNumber, oneRTTPacketNumberLen, kp, oneRTTPayload, oneRTTPadding, oneRTTMaxSize, oneRTTSealer, false, v)
 		if err != nil {
 			buffer.Release()
 			return nil, err
@@ -498,8 +522,93 @@
 		return shortHeaderPacket{}, errNothingToPack
 	}
 	kp := sealer.KeyPhase()
-
-	return p.appendShortHeaderPacket(buf, connID, pn, pnLen, kp, pl, 0, maxPacketSize, sealer, false, v)
+	var padding protocol.ByteCount
+	if !onlyAck && p.adaptiveTrafficPadding.Load() {
+		packetSize := p.shortHeaderPacketLength(connID, pnLen, pl) + protocol.ByteCount(sealer.Overhead())
+		padding = p.adaptivePadding(pl, packetSize, maxPacketSize, p.hasPendingData(), now)
+	}
+	return p.appendShortHeaderPacket(buf, connID, pn, pnLen, kp, pl, padding, maxPacketSize, sealer, false, v)
+}
+
+func (p *packetPacker) enableAdaptiveTrafficPadding() {
+	p.adaptiveTrafficPadding.Store(true)
+}
+
+func (p *packetPacker) hasPendingData() bool {
+	return p.framer.HasData() ||
+		p.retransmissionQueue.HasData(protocol.Encryption1RTT) ||
+		(p.datagramQueue != nil && p.datagramQueue.Peek() != nil)
+}
+
+func (p *packetPacker) adaptivePadding(pl payload, packetSize, maxPacketSize protocol.ByteCount, pendingData bool, now monotime.Time) protocol.ByteCount {
+	if !p.adaptiveTrafficPadding.Load() || p.perspective != protocol.PerspectiveServer || pl.length == 0 {
+		return 0
+	}
+	hasApplicationData, newDataBytes := paddingApplicationData(pl)
+	if !hasApplicationData {
+		return 0
+	}
+
+	// An empty send queue is a conservative signal that this gap might
+	// be application idle. Leave past state alone when work was queued.
+	if !p.lastTrafficWasPending && !p.lastTrafficPacket.IsZero() && now.After(p.lastTrafficPacket) {
+		const idleHalfLife = time.Second
+		retained := math.Exp2(-float64(now.Sub(p.lastTrafficPacket)) / float64(idleHalfLife))
+		p.trafficBacklog *= retained
+		p.trafficPaddingBudget = protocol.ByteCount(math.Round(float64(p.trafficPaddingBudget) * retained))
+	}
+	p.lastTrafficPacket = now
+	p.lastTrafficWasPending = pendingData
+
+	// Smooth changes in the send queue over recent application packets.
+	const backlogWeight = 0.125
+	p.trafficBacklog *= 1 - backlogWeight
+	if pendingData {
+		p.trafficBacklog += backlogWeight
+	}
+	if newDataBytes == 0 || packetSize >= maxPacketSize {
+		return 0
+	}
+
+	// Only newly sent application bytes earn credit. Existing credit is
+	// used only when a packet contains some of those bytes.
+	paddingRate := 0.05 - 0.025*p.trafficBacklog
+	credit := min(newDataBytes/20, protocol.ByteCount(float64(newDataBytes)*paddingRate))
+	p.trafficPaddingBudget = min(p.trafficPaddingCap, p.trafficPaddingBudget+credit)
+	available := min(maxPacketSize-packetSize, p.trafficPaddingBudget)
+	if available <= 0 {
+		return 0
+	}
+
+	budgetFraction := float64(p.trafficPaddingBudget) / float64(p.trafficPaddingCap)
+	chance := (0.25 + 0.50*budgetFraction) * (1 - 0.40*p.trafficBacklog)
+	if p.trafficRand.Float64() >= chance {
+		return 0
+	}
+
+	firstDraw := p.trafficRand.Float64()
+	secondDraw := p.trafficRand.Float64()
+	average := (firstDraw + secondDraw) / 2
+	share := average + p.trafficBacklog*(min(firstDraw, secondDraw)-average)
+	padding := protocol.ByteCount(float64(available) * share)
+	p.trafficPaddingBudget -= padding
+	return padding
+}
+
+func paddingApplicationData(pl payload) (hasData bool, newDataBytes protocol.ByteCount) {
+	for _, frame := range pl.streamFrames {
+		if frame.Frame.DataLen() > 0 {
+			hasData = true
+			newDataBytes += frame.NewDataLen
+		}
+	}
+	for _, frame := range pl.frames {
+		if datagram, ok := frame.Frame.(*wire.DatagramFrame); ok && len(datagram.Data) > 0 {
+			hasData = true
+			newDataBytes += protocol.ByteCount(len(datagram.Data))
+		}
+	}
+	return hasData, newDataBytes
 }
 
 func (p *packetPacker) maybeGetCryptoPacket(
--- a/connection.go
+++ b/connection.go
@@ -228,6 +228,15 @@
 	qlogTrace qlogwriter.Trace
 	qlogger   qlogwriter.Recorder
 	logger    utils.Logger
+}
+
+// EnableAdaptiveTrafficPadding enables bounded QUIC padding for application
+// data sent by this connection. It is intended to be called after protocol
+// authentication succeeds.
+func (c *Conn) EnableAdaptiveTrafficPadding() {
+	if packer, ok := c.packer.(*packetPacker); ok {
+		packer.enableAdaptiveTrafficPadding()
+	}
 }
 
 var _ streamSender = &Conn{}
--- a/send_stream.go
+++ b/send_stream.go
@@ -222,7 +222,9 @@
 // maxBytes is the maximum length this frame (including frame header) will have.
 func (s *SendStream) popStreamFrame(maxBytes protocol.ByteCount, v protocol.Version) (_ ackhandler.StreamFrame, _ *wire.StreamDataBlockedFrame, hasMore bool) {
 	s.mutex.Lock()
+	previousOffset := s.writeOffset
 	f, blocked, hasMoreData := s.popNewOrRetransmittedStreamFrame(maxBytes, v)
+	newDataLen := s.writeOffset - previousOffset
 	if f != nil {
 		s.numOutstandingFrames++
 	}
@@ -232,8 +234,9 @@
 		return ackhandler.StreamFrame{}, blocked, hasMoreData
 	}
 	return ackhandler.StreamFrame{
-		Frame:   f,
-		Handler: (*sendStreamAckHandler)(s),
+		Frame:      f,
+		Handler:    (*sendStreamAckHandler)(s),
+		NewDataLen: newDataLen,
 	}, blocked, hasMoreData
 }
 
--- a/internal/ackhandler/frame.go
+++ b/internal/ackhandler/frame.go
@@ -1,6 +1,7 @@
 package ackhandler
 
 import (
+	"github.com/sagernet/quic-go/internal/protocol"
 	"github.com/sagernet/quic-go/internal/wire"
 )
 
@@ -16,6 +17,7 @@
 }
 
 type StreamFrame struct {
-	Frame   *wire.StreamFrame
-	Handler FrameHandler
+	Frame      *wire.StreamFrame
+	Handler    FrameHandler
+	NewDataLen protocol.ByteCount // STREAM data sent for the first time
 }
PATCH
  cat >"$sing_quic_patch" <<'PATCH'
--- a/hysteria2/service.go
+++ b/hysteria2/service.go
@@ -9,6 +9,7 @@
 	"os"
 	"runtime"
 	"sync"
+	"sync/atomic"
 	"time"
 
 	"github.com/sagernet/quic-go"
@@ -175,7 +176,8 @@
 	connAccess    sync.Mutex
 	connDone      chan struct{}
 	connErr       error
-	authenticated bool
+	authAccess    sync.Mutex
+	authenticated atomic.Bool
 	authUser      U
 	udpAccess     sync.RWMutex
 	udpConnMap    map[uint32]*udpPacketConn
@@ -183,7 +185,9 @@
 
 func (s *serverSession[U]) ServeHTTP(w http.ResponseWriter, r *http.Request) {
 	if r.Method == http.MethodPost && r.Host == protocol.URLHost && r.URL.Path == protocol.URLPath {
-		if s.authenticated {
+		s.authAccess.Lock()
+		defer s.authAccess.Unlock()
+		if s.authenticated.Load() {
 			protocol.AuthResponseToHeader(w.Header(), protocol.AuthResponse{
 				UDPEnabled: !s.udpDisabled,
 				Rx:         s.receiveBPS,
@@ -198,8 +202,6 @@
 			s.masqueradeHandler.ServeHTTP(w, r)
 			return
 		}
-		s.authUser = user
-		s.authenticated = true
 		var rxAuto bool
 		if s.receiveBPS > 0 && s.ignoreClientBandwidth && request.Rx == 0 {
 			s.logger.Debug("process connection from ", r.RemoteAddr, ": BBR disabled by server")
@@ -228,6 +230,9 @@
 			Rx:         s.receiveBPS,
 			RxAuto:     rxAuto,
 		})
+		s.authUser = user
+		s.quicConn.EnableAdaptiveTrafficPadding()
+		s.authenticated.Store(true)
 		w.WriteHeader(protocol.StatusAuthOK)
 		if s.ctx.Done() != nil {
 			go func() {
@@ -247,7 +252,7 @@
 }
 
 func (s *serverSession[U]) dispatchStream(frameType http3.FrameType, stream *quic.Stream, err error) (bool, error) {
-	if !s.authenticated || err != nil {
+	if !s.authenticated.Load() || err != nil {
 		return false, nil
 	}
 	if frameType != protocol.FrameTypeTCPRequest {
PATCH
}

prepare_quic_traffic_patches() {
  local singbox_source=$1 quic_patch sing_quic_patch
  local module_cache sing_quic_version quic_go_version
  quic_patch=$(mktemp)
  sing_quic_patch=$(mktemp)

  mkdir -p "$CACHE_DIR/mod"
  sing_quic_version=$(cd "$singbox_source" && GOTOOLCHAIN=local \
    GOMODCACHE="$CACHE_DIR/mod" "$GO_BIN" list -m -f '{{.Version}}' github.com/sagernet/sing-quic)
  quic_go_version=$(cd "$singbox_source" && GOTOOLCHAIN=local \
    GOMODCACHE="$CACHE_DIR/mod" "$GO_BIN" list -m -f '{{.Version}}' github.com/sagernet/quic-go)
  (
    cd "$singbox_source"
    GOTOOLCHAIN=local GOMODCACHE="$CACHE_DIR/mod" \
      "$GO_BIN" mod download \
        "github.com/sagernet/sing-quic@${sing_quic_version}" \
        "github.com/sagernet/quic-go@${quic_go_version}"
  )
  module_cache="$CACHE_DIR/mod/github.com/sagernet"
  rm -rf "$SING_QUIC_SOURCE_DIR" "$QUIC_GO_SOURCE_DIR"
  mkdir -p "$SING_QUIC_SOURCE_DIR" "$QUIC_GO_SOURCE_DIR"
  cp -a "${module_cache}/sing-quic@${sing_quic_version}/." "$SING_QUIC_SOURCE_DIR/"
  cp -a "${module_cache}/quic-go@${quic_go_version}/." "$QUIC_GO_SOURCE_DIR/"
  chmod -R u+w "$SING_QUIC_SOURCE_DIR" "$QUIC_GO_SOURCE_DIR"

  write_quic_traffic_patches "$quic_patch" "$sing_quic_patch"
  patch --batch --forward -d "$QUIC_GO_SOURCE_DIR" -p1 <"$quic_patch"
  patch --batch --forward -d "$SING_QUIC_SOURCE_DIR" -p1 <"$sing_quic_patch"
  rm -f "$quic_patch" "$sing_quic_patch"

  cat >"${QUIC_GO_SOURCE_DIR}/adaptive_padding_test.go" <<'EOF'
package quic

import (
	"context"
	"math/rand/v2"
	"testing"
	"time"

	"github.com/sagernet/quic-go/internal/ackhandler"
	"github.com/sagernet/quic-go/internal/flowcontrol"
	"github.com/sagernet/quic-go/internal/monotime"
	"github.com/sagernet/quic-go/internal/protocol"
	"github.com/sagernet/quic-go/internal/utils"
	"github.com/sagernet/quic-go/internal/wire"
)

func TestAdaptivePaddingIsServerOnlyAndBudgeted(t *testing.T) {
	newPacker := func(perspective protocol.Perspective, enabled bool) *packetPacker {
		packer := &packetPacker{
			perspective:       perspective,
			rand:              *rand.New(rand.NewPCG(1, 2)),
			trafficRand:       *rand.New(rand.NewPCG(3, 4)),
			trafficPaddingCap: 1200,
		}
		if enabled {
			packer.enableAdaptiveTrafficPadding()
		}
		return packer
	}

	data := payload{streamFrames: []ackhandler.StreamFrame{{Frame: &wire.StreamFrame{Data: make([]byte, 200)}, NewDataLen: 200}}, length: 200}
	server := newPacker(protocol.PerspectiveServer, true)
	var totalPadding protocol.ByteCount
	var paddedPackets int
	for range 100 {
		padding := server.adaptivePadding(data, 500, 1200, false, 0)
		if padding > 700 {
			t.Fatalf("padding %d exceeded available packet space", padding)
		}
		if padding > 0 {
			paddedPackets++
		}
		totalPadding += padding
	}
	if paddedPackets == 0 {
		t.Fatal("eligible server packets were never padded")
	}
	if totalPadding > 1000 {
		t.Fatalf("padding budget exceeded 5%% of application data: %d", totalPadding)
	}

	client := newPacker(protocol.PerspectiveClient, true)
	if padding := client.adaptivePadding(data, 500, 1200, false, 0); padding != 0 {
		t.Fatalf("client packet was padded by server policy: %d", padding)
	}

	disabled := newPacker(protocol.PerspectiveServer, false)
	if padding := disabled.adaptivePadding(data, 500, 1200, false, 0); padding != 0 {
		t.Fatalf("disabled policy padded packet: %d", padding)
	}

	ackOnly := newPacker(protocol.PerspectiveServer, true)
	if padding := ackOnly.adaptivePadding(payload{length: 20}, 100, 1200, false, 0); padding != 0 {
		t.Fatalf("ACK-only packet was padded: %d", padding)
	}

	controlOnly := newPacker(protocol.PerspectiveServer, true)
	controlPayload := payload{
		frames: []ackhandler.Frame{{Frame: &wire.PingFrame{}}},
		length: 1,
	}
	if padding := controlOnly.adaptivePadding(controlPayload, 100, 1200, false, 0); padding != 0 {
		t.Fatalf("control-only packet was padded: %d", padding)
	}

	largeApplicationData := newPacker(protocol.PerspectiveServer, true)
	largePayload := payload{streamFrames: []ackhandler.StreamFrame{{Frame: &wire.StreamFrame{Data: make([]byte, 701)}, NewDataLen: 701}}, length: 701}
	var largePadding protocol.ByteCount
	for range 100 {
		padding := largeApplicationData.adaptivePadding(largePayload, 800, 1200, false, 0)
		if padding > 400 {
			t.Fatalf("large packet padding %d exceeded available space", padding)
		}
		largePadding += padding
	}
	if largePadding == 0 {
		t.Fatal("eligible larger application packets were never padded")
	}
	if largePadding > 3505 {
		t.Fatalf("large packet padding exceeded 5%% of application data: %d", largePadding)
	}

	fullPacket := newPacker(protocol.PerspectiveServer, true)
	if padding := fullPacket.adaptivePadding(data, 1200, 1200, false, 0); padding != 0 {
		t.Fatalf("packet at maximum size was padded: %d", padding)
	}

	datagram := newPacker(protocol.PerspectiveServer, true)
	datagramPayload := payload{
		frames: []ackhandler.Frame{{Frame: &wire.DatagramFrame{Data: make([]byte, 200)}}},
		length: 200,
	}
	var datagramPadding protocol.ByteCount
	for range 100 {
		datagramPadding += datagram.adaptivePadding(datagramPayload, 500, 1200, false, 0)
	}
	if datagramPadding == 0 {
		t.Fatal("eligible server datagrams were never padded")
	}

	retransmission := newPacker(protocol.PerspectiveServer, true)
	retransmission.trafficPaddingBudget = 100
	retransmittedFrame := ackhandler.StreamFrame{Frame: &wire.StreamFrame{Data: make([]byte, 200)}}
	retransmittedStreamPayload := payload{streamFrames: []ackhandler.StreamFrame{retransmittedFrame}, length: 205}
	if padding := retransmission.adaptivePadding(retransmittedStreamPayload, 500, 1200, false, 0); padding != 0 || retransmission.trafficPaddingBudget != 100 {
		t.Fatalf("retransmission changed padding or budget: padding=%d budget=%d", padding, retransmission.trafficPaddingBudget)
	}

	mixed := newPacker(protocol.PerspectiveServer, true)
	mixedPayload := payload{streamFrames: append([]ackhandler.StreamFrame{retransmittedFrame}, data.streamFrames...), length: 410}
	for range 100 {
		padding := mixed.adaptivePadding(mixedPayload, 500, 1200, false, 0)
		// Restore spent credit so it can be checked independently of random draws.
		mixed.trafficPaddingBudget += padding
	}
	if mixed.trafficPaddingBudget != 1000 {
		t.Fatalf("mixed packets should earn credit on new bytes only: got %d", mixed.trafficPaddingBudget)
	}

	fin := payload{streamFrames: []ackhandler.StreamFrame{{Frame: &wire.StreamFrame{Fin: true}}}, length: 5}
	if padding := retransmission.adaptivePadding(fin, 100, 1200, false, 0); padding != 0 || retransmission.trafficPaddingBudget != 100 {
		t.Fatalf("empty FIN changed padding or budget: padding=%d budget=%d", padding, retransmission.trafficPaddingBudget)
	}

	backlogged := newPacker(protocol.PerspectiveServer, true)
	intermittent := newPacker(protocol.PerspectiveServer, true)
	var backloggedPadding protocol.ByteCount
	var intermittentPadding protocol.ByteCount
	for range 100 {
		backloggedPadding += backlogged.adaptivePadding(data, 500, 1200, true, 0)
		intermittentPadding += intermittent.adaptivePadding(data, 500, 1200, false, 0)
	}
	if intermittentPadding <= backloggedPadding {
		t.Fatalf("intermittent traffic should adapt to more padding than a backlog: intermittent=%d backlog=%d", intermittentPadding, backloggedPadding)
	}
	previousBacklog := backlogged.trafficBacklog
	backlogged.adaptivePadding(data, 500, 1200, false, 0)
	if backlogged.trafficBacklog <= 0 || backlogged.trafficBacklog >= previousBacklog {
		t.Fatalf("the backlog estimate should decay gradually: previous=%v current=%v", previousBacklog, backlogged.trafficBacklog)
	}
}

func TestAdaptivePaddingDecaysOnlyAfterQueueDrains(t *testing.T) {
	start := monotime.Now()
	data := payload{
		streamFrames: []ackhandler.StreamFrame{{Frame: &wire.StreamFrame{Data: make([]byte, 200)}, NewDataLen: 200}},
		length:       205,
	}
	newPacker := func() *packetPacker {
		p := &packetPacker{
			perspective:          protocol.PerspectiveServer,
			trafficPaddingBudget: 1000,
			trafficPaddingCap:    1200,
			trafficBacklog:       0.8,
			lastTrafficPacket:    start,
		}
		p.enableAdaptiveTrafficPadding()
		return p
	}

	// A full packet still updates workload state, without earning or using credit.
	for _, tc := range []struct {
		name        string
		pending     bool
		gap         time.Duration
		wantBudget  protocol.ByteCount
		wantBacklog float64
	}{
		{"short gap", false, time.Second, 500, 0.475},
		{"idle after drain", false, 3 * time.Second, 125, 0.2125},
		{"stall with work pending", true, 3 * time.Second, 1000, 0.825},
		{"same send batch", false, 0, 1000, 0.825},
	} {
		t.Run(tc.name, func(t *testing.T) {
			p := newPacker()
			p.lastTrafficWasPending = tc.pending
			padding := p.adaptivePadding(data, 1200, 1200, true, start.Add(tc.gap))
			if padding != 0 || p.trafficPaddingBudget != tc.wantBudget ||
				p.trafficBacklog < tc.wantBacklog-1e-9 || p.trafficBacklog > tc.wantBacklog+1e-9 {
				t.Fatalf("padding=%d budget=%d backlog=%g", padding, p.trafficPaddingBudget, p.trafficBacklog)
			}
		})
	}
}

type paddingTestStreamSender struct{ streamSender }

func (paddingTestStreamSender) onHasStreamData(protocol.StreamID, *SendStream) {}

func TestPaddingBudgetDistinguishesNewAndRetransmittedStreamData(t *testing.T) {
	rtt := &utils.RTTStats{}
	connFlow := flowcontrol.NewConnectionFlowController(4096, 4096, nil, rtt, utils.DefaultLogger)
	connFlow.UpdateSendWindow(4096)
	streamFlow := flowcontrol.NewStreamFlowController(0, connFlow, 2048, 2048, 2048, rtt, utils.DefaultLogger)
	stream := newSendStream(context.Background(), 0, paddingTestStreamSender{}, streamFlow, false)
	if _, err := stream.Write(make([]byte, 200)); err != nil {
		t.Fatal(err)
	}

	first, _, _ := stream.popStreamFrame(1000, protocol.Version1)
	if first.Frame == nil || first.NewDataLen != 200 {
		t.Fatalf("first frame did not earn credit for its 200 data bytes: %+v", first)
	}
	first.Handler.OnLost(first.Frame)

	var retransmitted protocol.ByteCount
	for retransmitted < 200 {
		frame, _, _ := stream.popStreamFrame(100, protocol.Version1)
		if frame.Frame == nil || frame.NewDataLen != 0 || frame.Frame.DataLen() == 0 {
			t.Fatalf("unexpected retransmission frame: %+v", frame)
		}
		retransmitted += frame.Frame.DataLen()
		frame.Handler.OnAcked(frame.Frame)
	}
	if retransmitted != 200 {
		t.Fatalf("retransmitted %d bytes, want 200", retransmitted)
	}
}
EOF

  (
    cd "$SING_QUIC_SOURCE_DIR"
    GOTOOLCHAIN=local "$GO_BIN" mod edit \
      -replace="github.com/sagernet/quic-go=${QUIC_GO_SOURCE_DIR}"
  )
  (
    cd "$singbox_source"
    GOTOOLCHAIN=local "$GO_BIN" mod edit \
      -replace="github.com/sagernet/sing-quic=${SING_QUIC_SOURCE_DIR}" \
      -replace="github.com/sagernet/quic-go=${QUIC_GO_SOURCE_DIR}"
  )
  (
    cd "$QUIC_GO_SOURCE_DIR"
    CGO_ENABLED=0 GOTOOLCHAIN=local \
      GOMODCACHE="$CACHE_DIR/mod" GOCACHE="$CACHE_DIR/build" \
      "$GO_BIN" test ./...
  )
  (
    cd "$SING_QUIC_SOURCE_DIR"
    CGO_ENABLED=0 GOTOOLCHAIN=local \
      GOMODCACHE="$CACHE_DIR/mod" GOCACHE="$CACHE_DIR/build" \
      "$GO_BIN" test ./hysteria2
  )
}

build_patched_standalone_singbox() {
  local current_bin=$1 tmp_dir archive output build_tags
  local GOPROXY=${GOPROXY:-}
  if [[ -z $GOPROXY ]]; then
    GOPROXY='https://proxy.golang.org|https://goproxy.cn|direct'
  fi
  export GOPROXY
  systemctl cat "$SINGBOX_SERVICE" >/dev/null 2>&1 ||
    die "没有找到 ${SINGBOX_SERVICE}。"

  tmp_dir=$(mktemp -d)
  archive="${tmp_dir}/sing-box.tar.gz"
  write_standalone_singbox_patch "${tmp_dir}/sing-box-sni-guard.patch"
  download_source_archive \
    "sing-box v${STANDALONE_SINGBOX_VERSION}" \
    "https://github.com/SagerNet/sing-box/archive/refs/tags/v${STANDALONE_SINGBOX_VERSION}.tar.gz" \
    "$STANDALONE_SINGBOX_ARCHIVE_SHA256" \
    "$STANDALONE_SINGBOX_SOURCE_DIR" \
    "$archive"
  patch --batch --forward -d "$STANDALONE_SINGBOX_SOURCE_DIR" -p1 \
    <"${tmp_dir}/sing-box-sni-guard.patch"
  prepare_quic_traffic_patches "$STANDALONE_SINGBOX_SOURCE_DIR"

  build_tags=$("$GO_BIN" version -m "$current_bin" 2>/dev/null |
    sed -n 's/^[[:space:]]*build[[:space:]]*-tags=//p' | head -n 1)
  if [[ -z $build_tags ]]; then
    build_tags=$(<"${STANDALONE_SINGBOX_SOURCE_DIR}/release/DEFAULT_BUILD_TAGS_OTHERS")
  fi

  mkdir -p "$CACHE_DIR/mod" "$CACHE_DIR/build"
  (
    cd "$STANDALONE_SINGBOX_SOURCE_DIR"
    CGO_ENABLED=0 GOTOOLCHAIN=local \
      GOMODCACHE="$CACHE_DIR/mod" GOCACHE="$CACHE_DIR/build" \
      "$GO_BIN" test ./common/tls ./protocol/hysteria2
    CGO_ENABLED=0 GOTOOLCHAIN=local \
      GOMODCACHE="$CACHE_DIR/mod" GOCACHE="$CACHE_DIR/build" \
      "$GO_BIN" build \
        -trimpath \
        -tags "$build_tags" \
        -ldflags "-X github.com/sagernet/sing-box/constant.Version=tls-sni-${STANDALONE_SINGBOX_VERSION} -X internal/godebug.defaultGODEBUG=multipathtcp=0 -checklinkname=0 -s -w -buildid=" \
        -o sing-box.tls-sni ./cmd/sing-box
  )
  output="${STANDALONE_SINGBOX_SOURCE_DIR}/sing-box.tls-sni"
  [[ -x $output ]] || die "补丁版 sing-box 构建失败。"
  "$GO_BIN" version -m "$output" >/dev/null 2>&1 || die "补丁版 sing-box 校验失败。"
  rm -rf "$tmp_dir"
}

write_standalone_singbox_dropin() {
  mkdir -p "$STANDALONE_SINGBOX_DROPIN_DIR" || return 1
  cat >"$STANDALONE_SINGBOX_DROPIN_FILE" <<EOF || return 1
[Service]
Environment=SING_BOX_HYSTERIA2_SNI_GUARD=${FAKE_SNI}
Environment=SING_BOX_HYSTERIA2_SNI_GUARD_PORT=${NODE_PORT}
EOF
  chmod 0644 "$STANDALONE_SINGBOX_DROPIN_FILE"
}

wait_for_udp_service() {
  local service=$1 attempt
  for attempt in $(seq 1 30); do
    if systemctl is-active --quiet "$service" && service_owns_udp_port "$service" "$NODE_PORT"; then
      return 0
    fi
    systemctl is-failed --quiet "$service" && return 1
    sleep 1
  done
  return 1
}

wait_for_configured_udp_backend() {
  case "${UDP_BACKEND:-none}" in
    xboard)
      wait_for_xboard_udp
      ;;
    singbox)
      singbox_has_hysteria2_port "$NODE_PORT" || return 2
      standalone_singbox_version_supported || return 2
      standalone_singbox_sni_guard_is_configured "$NODE_PORT" "$FAKE_SNI" || return 2
      wait_for_udp_service "$SINGBOX_SERVICE" || return 1
      standalone_singbox_hysteria2_is_confirmed "$NODE_PORT" || return 2
      ;;
    *)
      return 2
      ;;
  esac
}

install_patched_standalone_singbox() {
  local current_bin=$1 built_bin current_sha previous_patched_sha=""
  local rollback_bin rollback_dropin patched_sha had_dropin=0
  SINGBOX_BIN_PATH=$current_bin

  built_bin="${STANDALONE_SINGBOX_SOURCE_DIR}/sing-box.tls-sni"
  mkdir -p "$BASE_DIR" || die "无法创建 HY2 状态目录。"
  current_sha=$(sha256_file "$current_bin") || die "无法校验现有 sing-box。"
  if [[ -r $STANDALONE_SINGBOX_PATCH_STATE ]]; then
    previous_patched_sha=$(awk -F= '$1 == "PATCHED_SHA256" { print $2; exit }' "$STANDALONE_SINGBOX_PATCH_STATE")
  fi
  if [[ ! -s $STANDALONE_SINGBOX_BACKUP_BIN ]]; then
    install -m 0755 "$current_bin" "$STANDALONE_SINGBOX_BACKUP_BIN" || die "无法备份 sing-box。"
  elif [[ -n $previous_patched_sha && $current_sha != "$previous_patched_sha" ]]; then
    install -m 0755 "$current_bin" "$STANDALONE_SINGBOX_BACKUP_BIN" || die "无法备份 sing-box。"
  fi

  rollback_bin=$(mktemp) || die "无法创建 HY2 回滚文件。"
  install -m 0755 "$current_bin" "$rollback_bin" || die "无法备份当前 HY2 后端。"
  rollback_dropin="${rollback_bin}.dropin"
  if [[ -f $STANDALONE_SINGBOX_DROPIN_FILE ]]; then
    cp -a "$STANDALONE_SINGBOX_DROPIN_FILE" "$rollback_dropin" || die "无法备份 sing-box 服务配置。"
    had_dropin=1
  fi

  systemctl stop "$SINGBOX_SERVICE" || die "无法停止 sing-box，备份位于 ${rollback_bin}。"
  if ! write_standalone_singbox_dropin || ! install -m 0755 "$built_bin" "$current_bin" ||
    ! systemctl daemon-reload || ! systemctl start "$SINGBOX_SERVICE" ||
    ! wait_for_configured_udp_backend; then
    warn "补丁版 sing-box 启动失败，正在自动回滚。"
    systemctl stop "$SINGBOX_SERVICE" || die "无法停止新版 sing-box，备份位于 ${rollback_bin}。"
    install -m 0755 "$rollback_bin" "$current_bin" || die "还原 sing-box 文件失败，备份位于 ${rollback_bin}。"
    if (( had_dropin == 1 )); then
      install -m 0644 "$rollback_dropin" "$STANDALONE_SINGBOX_DROPIN_FILE" ||
        die "还原 sing-box 服务配置失败，备份位于 ${rollback_bin}。"
    else
      rm -f "$STANDALONE_SINGBOX_DROPIN_FILE" || die "无法移除新版 sing-box 服务配置。"
    fi
    systemctl reset-failed "$SINGBOX_SERVICE" >/dev/null 2>&1 || true
    if ! systemctl daemon-reload || ! systemctl start "$SINGBOX_SERVICE" || ! wait_for_udp_service "$SINGBOX_SERVICE"; then
      die "已还原旧版 sing-box 文件，但 UDP 监听恢复失败。备份位于 ${rollback_bin}。"
    fi
    rm -f "$rollback_bin" "$rollback_dropin"
    if (( HY2_PREBUILT )); then
      return 1
    fi
    die "补丁版 sing-box 未能监听 UDP ${NODE_PORT}，原二进制已经恢复。"
  fi

  patched_sha=$(sha256_file "$current_bin") || die "无法校验已安装文件，备份位于 ${rollback_bin}。"
  umask 077
  cat >"$STANDALONE_SINGBOX_PATCH_STATE" <<EOF || die "无法写入 HY2 状态，备份位于 ${rollback_bin}。"
SINGBOX_BIN_PATH=$current_bin
PATCHED_SHA256=$patched_sha
SINGBOX_VERSION=$STANDALONE_SINGBOX_VERSION
HY2_PATCH_REVISION=$HY2_PATCH_REVISION
EOF
  chmod 0600 "$STANDALONE_SINGBOX_PATCH_STATE" || die "无法设置 HY2 状态文件权限。"
  rm -f "$rollback_bin" "$rollback_dropin"
  ok "sing-box 已替换为 HY2 内核 SNI 校验版本。"
}

restore_standalone_singbox() {
  local current_sha="" marker_sha="" restore_bin=""
  if [[ -r $STANDALONE_SINGBOX_PATCH_STATE ]]; then
    # shellcheck disable=SC1090
    source "$STANDALONE_SINGBOX_PATCH_STATE"
    marker_sha=${PATCHED_SHA256:-}
    restore_bin=${SINGBOX_BIN_PATH:-}
  fi
  if [[ -z $restore_bin ]]; then
    restore_bin=$(find_standalone_singbox_binary 2>/dev/null || true)
  fi

  rm -f "$STANDALONE_SINGBOX_DROPIN_FILE"
  rmdir "$STANDALONE_SINGBOX_DROPIN_DIR" >/dev/null 2>&1 || true
  systemctl daemon-reload

  if [[ -n $restore_bin && -x $restore_bin && -s $STANDALONE_SINGBOX_BACKUP_BIN ]]; then
    current_sha=$(sha256_file "$restore_bin")
    if [[ -z $marker_sha || $current_sha == "$marker_sha" ]]; then
      systemctl stop "$SINGBOX_SERVICE" >/dev/null 2>&1 || true
      install -m 0755 "$STANDALONE_SINGBOX_BACKUP_BIN" "$restore_bin"
      systemctl start "$SINGBOX_SERVICE" >/dev/null 2>&1 || true
      info "已恢复原版 sing-box。"
    else
      warn "sing-box 在安装补丁后又被修改，未覆盖当前二进制；仅移除了 SNI 环境配置。"
      systemctl restart "$SINGBOX_SERVICE" >/dev/null 2>&1 || true
    fi
  fi
  rm -f "$STANDALONE_SINGBOX_PATCH_STATE" "$STANDALONE_SINGBOX_BACKUP_BIN"
  rm -rf "$STANDALONE_SINGBOX_SOURCE_DIR" "$SING_QUIC_SOURCE_DIR" "$QUIC_GO_SOURCE_DIR"
}

write_nginx_config() {
  local module_path=$1
  local output_file=${2:-$NGINX_CONF}
  local load_module=""
  local ipv6_listen=""
  local ipv6_udp_listen=""
  local udp_server=""

  if [[ -n $module_path ]]; then
    load_module="load_module ${module_path};"
  fi
  if [[ -s /proc/net/if_inet6 ]]; then
    ipv6_listen="        listen [::]:${PROXY_PORT} ipv6only=on reuseport;"
    ipv6_udp_listen="        listen [::]:${PROXY_PORT} udp ipv6only=on reuseport;"
  fi
  if [[ $UDP_MODE != none ]]; then
    udp_server=$(cat <<EOF
    server {
        listen 0.0.0.0:${PROXY_PORT} udp reuseport;
${ipv6_udp_listen}

        access_log ${LOG_DIR}/udp-access.log udp_route;
        proxy_pass hy2_backend;
        proxy_timeout 1h;
    }
EOF
)
  fi

  mkdir -p "$(dirname "$output_file")"
  cat >"$output_file" <<EOF
${load_module}
worker_processes auto;
worker_rlimit_nofile 1048576;
pid /run/${APP}.pid;
error_log ${LOG_DIR}/error.log warn;

events {
    worker_connections 8192;
}

stream {
    map \$ssl_preread_server_name \$selected_backend {
        "${FAKE_SNI}" tls_backend;
        default       reject_backend;
    }

    log_format sni_route '\$time_iso8601 client=\$remote_addr:\$remote_port sni="\$ssl_preread_server_name" route=\$selected_backend status=\$status sent=\$bytes_sent received=\$bytes_received time=\$session_time';
    log_format udp_route '\$time_iso8601 client=\$remote_addr:\$remote_port protocol=udp route=hy2_backend status=\$status sent=\$bytes_sent received=\$bytes_received time=\$session_time';

    upstream tls_backend {
        server 127.0.0.1:${NODE_PORT};
    }

    upstream reject_backend {
        server unix:${NGINX_REJECT_SOCKET};
    }

    upstream hy2_backend {
        server 127.0.0.1:${NODE_PORT};
    }

    server {
        listen unix:${NGINX_REJECT_SOCKET};
        return "";
    }

    server {
        listen 0.0.0.0:${PROXY_PORT} reuseport;
${ipv6_listen}

        access_log ${LOG_DIR}/access.log sni_route;
        ssl_preread on;
        preread_timeout 15s;
        proxy_pass \$selected_backend;
        proxy_connect_timeout 5s;
        proxy_timeout 1h;
        tcp_nodelay on;
    }

${udp_server}
}
EOF
}

write_logrotate_config() {
  mkdir -p "$LOG_DIR"
  chmod 0755 "$LOG_DIR"
  cat >"$LOGROTATE_FILE" <<EOF
${LOG_DIR}/*.log {
    daily
    rotate 0
    missingok
    notifempty
    copytruncate
    su root root
}
EOF
}

write_firewall_helper() {
  cat >"$FW_HELPER" <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail

APP="tls-sni"
STATE_FILE="/etc/${APP}/state.env"
[[ -r $STATE_FILE ]] || exit 0
# shellcheck disable=SC1090
source "$STATE_FILE"

manage_family() {
  local action=$1
  local ipt=$2
  if ! command -v "$ipt" >/dev/null 2>&1; then
    [[ $action == stop ]] && return 0
    echo "缺少 $ipt，无法保护后端端口。" >&2
    return 1
  fi
  if ! "$ipt" -L INPUT -n >/dev/null 2>&1 ||
    ! "$ipt" -t raw -L PREROUTING -n >/dev/null 2>&1; then
    [[ $action == stop ]] && return 0
    echo "$ipt 无法管理 INPUT 或 raw/PREROUTING 规则。" >&2
    return 1
  fi

  local -a front_accept_rule=(
    -p tcp --dport "$PROXY_PORT"
    -m comment --comment "${APP}-front-accept"
    -j ACCEPT
  )
  local -a backend_drop_rule=(
    ! -i lo
    -p tcp --dport "$NODE_PORT"
    -m comment --comment "${APP}-backend-drop"
    -j DROP
  )
  local -a front_udp_accept_rule=(
    -p udp --dport "$PROXY_PORT"
    -m comment --comment "${APP}-front-udp-accept"
    -j ACCEPT
  )
  local -a backend_udp_drop_rule=(
    ! -i lo
    -p udp --dport "$NODE_PORT"
    -m comment --comment "${APP}-backend-udp-drop"
    -j DROP
  )

  if [[ $action == start ]]; then
    "$ipt" -t raw -C PREROUTING "${backend_drop_rule[@]}" >/dev/null 2>&1 ||
      "$ipt" -t raw -I PREROUTING 1 "${backend_drop_rule[@]}"
    "$ipt" -C INPUT "${front_accept_rule[@]}" >/dev/null 2>&1 ||
      "$ipt" -I INPUT 1 "${front_accept_rule[@]}"
    if [[ ${UDP_MODE:-none} != none ]]; then
      "$ipt" -t raw -C PREROUTING "${backend_udp_drop_rule[@]}" >/dev/null 2>&1 ||
        "$ipt" -t raw -I PREROUTING 1 "${backend_udp_drop_rule[@]}"
      "$ipt" -C INPUT "${front_udp_accept_rule[@]}" >/dev/null 2>&1 ||
        "$ipt" -I INPUT 1 "${front_udp_accept_rule[@]}"
    fi
  else
    while "$ipt" -C INPUT "${front_accept_rule[@]}" >/dev/null 2>&1; do
      "$ipt" -D INPUT "${front_accept_rule[@]}"
    done
    while "$ipt" -t raw -C PREROUTING "${backend_drop_rule[@]}" >/dev/null 2>&1; do
      "$ipt" -t raw -D PREROUTING "${backend_drop_rule[@]}"
    done
    while "$ipt" -C INPUT "${front_udp_accept_rule[@]}" >/dev/null 2>&1; do
      "$ipt" -D INPUT "${front_udp_accept_rule[@]}"
    done
    while "$ipt" -t raw -C PREROUTING "${backend_udp_drop_rule[@]}" >/dev/null 2>&1; do
      "$ipt" -t raw -D PREROUTING "${backend_udp_drop_rule[@]}"
    done
  fi
}

case "${1:-}" in
  start)
    manage_family start iptables
    if [[ -s /proc/net/if_inet6 ]]; then
      manage_family start ip6tables
    fi
    ;;
  stop)
    manage_family stop iptables
    manage_family stop ip6tables || true
    ;;
  *)
    echo "用法: $0 {start|stop}" >&2
    exit 2
    ;;
esac
EOF
  chmod 0755 "$FW_HELPER"
}

write_service() {
  local nginx_bin udp_service=""
  nginx_bin=$(command -v nginx) || return 1
  local node_dependency=""
  if [[ $UDP_MODE != none ]]; then
    udp_service=$(udp_backend_service) || {
      warn "UDP 后端服务状态无效。"
      return 1
    }
    node_dependency="After=${udp_service}"
    node_dependency+=$'\nWants='"${udp_service}"
  fi

  cat >"$SERVICE_FILE" <<EOF
[Unit]
Description=TLS 节点 SNI 分流服务
After=network-online.target firewalld.service nftables.service
Wants=network-online.target
${node_dependency}

[Service]
Type=simple
ExecStartPre=/bin/rm -f ${NGINX_REJECT_SOCKET}
ExecStartPre=${nginx_bin} -t -c ${NGINX_CONF} -p ${BASE_DIR}/
ExecStartPre=${FW_HELPER} start
ExecStart=${nginx_bin} -c ${NGINX_CONF} -p ${BASE_DIR}/ -g "daemon off;"
ExecReload=/bin/kill -HUP \$MAINPID
ExecStopPost=/bin/rm -f ${NGINX_REJECT_SOCKET}
Restart=on-failure
RestartSec=2s
LimitNOFILE=1048576
StandardOutput=null
StandardError=null

[Install]
WantedBy=multi-user.target
EOF
}

wait_for_nginx_frontend() {
  local require_reject_socket=$1 attempt pid
  for ((attempt = 0; attempt < 20; attempt++)); do
    pid=$(systemctl show --property MainPID --value "$APP" 2>/dev/null || true)
    if systemctl is-active --quiet "$APP" &&
      [[ $pid =~ ^[1-9][0-9]*$ ]] &&
      ss -H -ltnp "sport = :${PROXY_PORT}" 2>/dev/null | grep -E "pid=${pid}," >/dev/null &&
      { [[ $UDP_MODE == none ]] ||
        ss -H -lunp "sport = :${PROXY_PORT}" 2>/dev/null | grep -E "pid=${pid}," >/dev/null; } &&
      { [[ $require_reject_socket == no ]] ||
        ss -H -lxnp 2>/dev/null | grep -F " $NGINX_REJECT_SOCKET " |
          grep -E "pid=${pid}," >/dev/null; }; then
      return 0
    fi
    sleep 0.5
  done
  return 1
}

upgrade_nginx_default_route() {
  local preflight_conf=$1 backup_dir
  backup_dir=$(mktemp -d "${BASE_DIR}/.nginx-backup.XXXXXX")
  cp -p "$NGINX_CONF" "$backup_dir/nginx.conf"
  cp -p "$SERVICE_FILE" "$backup_dir/service"

  if systemctl stop "$APP" &&
    install -m 0644 "$preflight_conf" "$NGINX_CONF" &&
    write_service && systemctl daemon-reload &&
    systemctl start "$APP" && wait_for_nginx_frontend yes; then
    rm -f "$preflight_conf" "$backup_dir/nginx.conf" "$backup_dir/service"
    rmdir "$backup_dir"
    ok "已更新 Nginx 的未匹配 SNI 处理。"
    return
  fi

  warn "新版 Nginx 入口未能启动，正在恢复原配置。"
  if systemctl stop "$APP" &&
    cp -p "$backup_dir/nginx.conf" "$NGINX_CONF" &&
    cp -p "$backup_dir/service" "$SERVICE_FILE" &&
    systemctl daemon-reload &&
    systemctl start "$APP" && wait_for_nginx_frontend no; then
    rm -f "$preflight_conf" "$backup_dir/nginx.conf" "$backup_dir/service"
    rmdir "$backup_dir"
    die "新版 Nginx 入口未生效，原配置和监听已恢复。"
  fi
  die "Nginx 入口自动恢复失败，原配置备份位于 ${backup_dir}。"
}

download_prebuilt_hy2() (
  local backend=$1 output=$2 arch binary version url checksum tmp_dir reported
  local current_tags package_tags tag pid
  case "$(uname -m)" in
    x86_64|amd64) arch=amd64 ;;
    aarch64|arm64) arch=arm64 ;;
    *) return 1 ;;
  esac
  case "$HY2_PATCH_REVISION/$backend/$arch" in
    2/xboard/amd64)
      url=https://file.ooc.pw/f/mWhG/tls-sni-hy2-r2-xboard-node-linux-amd64.tar.gz
      checksum=04e386a894bf531915dfacc3bcb3c31a338925550932084c048ed762dde36ed4
      ;;
    2/xboard/arm64)
      url=https://file.ooc.pw/f/v9Sm/tls-sni-hy2-r2-xboard-node-linux-arm64.tar.gz
      checksum=7ee575910980729b1bbf8ec640a8ff588aa61be352333aa111c25a502e5b0e00
      ;;
    2/singbox/amd64)
      url=https://file.ooc.pw/f/zmtP/tls-sni-hy2-r2-sing-box-linux-amd64.tar.gz
      checksum=b760d3232fa951d4da5eab35d0dc5668a9b3d1db09bc15fa0a1d70cf451ddca5
      ;;
    2/singbox/arm64)
      url=https://file.ooc.pw/f/AeIL/tls-sni-hy2-r2-sing-box-linux-arm64.tar.gz
      checksum=681027e192daf9b76ab61c55156d9cef0fdda95ecea1c939527806c46879ec32
      ;;
    *) return 1 ;;
  esac
  case $backend in
    xboard) binary=xboard-node; version="tls-sni-${XBOARD_COMMIT:0:12}" ;;
    singbox) binary=sing-box; version="tls-sni-${STANDALONE_SINGBOX_VERSION}" ;;
  esac

  mkdir -p "$(dirname "$output")" || return 1
  tmp_dir=$(mktemp -d "$(dirname "$output")/.prebuilt.XXXXXX") || return 1
  trap 'rm -rf -- "$tmp_dir"' EXIT
  info "正在下载 ${binary} 的 Linux/${arch} 预编译包..."
  curl -q -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 10 \
    --max-time 90 --max-filesize 33554432 --retry 1 --retry-max-time 90 \
    --output "$tmp_dir/package.tar.gz" "$url" || return 1
  printf '%s  %s\n' "$checksum" "$tmp_dir/package.tar.gz" |
    sha256sum --check --status || {
      warn "HY2 预编译包 SHA-256 校验失败。"
      return 1
    }
  tar -xOzf "$tmp_dir/package.tar.gz" "$binary" >"$tmp_dir/candidate" || return 1
  chmod 0755 "$tmp_dir/candidate" || return 1

  if [[ $backend == singbox ]]; then
    reported=$("$tmp_dir/candidate" version) || return 1
    [[ ${reported%%$'\n'*} == "sing-box version $version" ]] || return 1
    [[ $reported == *" linux/$arch"$'\n'* ]] || return 1
    package_tags=$(sed -n 's/^Tags: //p' <<<"$reported") || return 1
    reported=$("$SINGBOX_BIN_PATH" version) || return 1
    current_tags=$(sed -n 's/^Tags: //p' <<<"$reported") || return 1
    if [[ -n $current_tags ]]; then
      local -a tags
      IFS=, read -ra tags <<<"${current_tags// /,}" || return 1
      for tag in "${tags[@]}"; do
        [[ -z $tag || ,$package_tags, == *",$tag,"* ]] && continue
        warn "预编译 sing-box 缺少现有构建标签 ${tag}。"
        return 1
      done
    fi
    pid=$(systemctl show --property MainPID --value "$SINGBOX_SERVICE") || return 1
    if ! [[ $pid =~ ^[1-9][0-9]*$ ]] || ! cd -- "/proc/${pid}/cwd"; then
      warn "无法读取运行中的 sing-box 工作目录。"
      return 1
    fi
    if ! SING_BOX_HYSTERIA2_SNI_GUARD="$FAKE_SNI" \
      SING_BOX_HYSTERIA2_SNI_GUARD_PORT="$NODE_PORT" \
      "$tmp_dir/candidate" check --disable-color -c "$SINGBOX_CONFIG_FILE"; then
      warn "预编译 sing-box 未通过当前配置检查。"
      return 1
    fi
  else
    reported=$("$tmp_dir/candidate" -v) || return 1
    [[ $reported == "xboard-node $version ("* ]] || return 1
  fi
  mv -fT -- "$tmp_dir/candidate" "$output" || return 1
  ok "${binary} 预编译包已通过校验。"
)

compile_configured_hy2_backend() {
  local GOFLAGS="${GOFLAGS:+$GOFLAGS }-p=1" GOMAXPROCS=1
  export GOFLAGS GOMAXPROCS
  HY2_PREBUILT=0
  info "正在本机编译 HY2 后端，使用单并发以降低资源占用。"
  ensure_hy2_command patch
  ensure_go
  case $UDP_BACKEND in
    xboard) build_patched_xboard ;;
    singbox) build_patched_standalone_singbox "$SINGBOX_BIN_PATH" ;;
  esac
}

build_configured_hy2_backend() {
  local output
  HY2_PREBUILT=0
  case $UDP_BACKEND in
    xboard)
      output="${XBOARD_SOURCE_DIR}/xboard-node.tls-sni"
      ;;
    singbox)
      SINGBOX_BIN_PATH=$(find_standalone_singbox_binary) || die "没有找到 sing-box 可执行文件。"
      [[ $SINGBOX_BIN_PATH != *[[:space:]]* ]] || die "sing-box 路径包含空白字符，无法安全处理。"
      output="${STANDALONE_SINGBOX_SOURCE_DIR}/sing-box.tls-sni"
      ;;
    *) return 0 ;;
  esac
  if download_prebuilt_hy2 "$UDP_BACKEND" "$output"; then
    HY2_PREBUILT=1
    return 0
  fi
  warn "HY2 预编译包不可用，自动切换到本机源码编译。"
  compile_configured_hy2_backend
}

install_configured_hy2_backend() {
  local fallback_result=$1
  while true; do
    case $UDP_BACKEND in
      xboard) install_patched_xboard "$fallback_result" && return 0 ;;
      singbox) install_patched_standalone_singbox "$SINGBOX_BIN_PATH" && return 0 ;;
      *) return 0 ;;
    esac
    if (( HY2_PREBUILT == 0 )); then
      die "HY2 后端安装失败。"
    fi
    warn "预编译版启动失败，旧版 UDP 监听已恢复，自动切换到本机源码编译。"
    compile_configured_hy2_backend
  done
}

read_sni_value() {
  local old_sni=${1:-}
  local choice custom_sni

  while true; do
    printf '\n请选择大厂 SNI：\n'
    printf '  1) www.epicgames.com  (Epic 游戏商城)\n'
    printf '  2) www.nvidia.com     (NVIDIA 官网)\n'
    printf '  3) www.amd.com        (AMD 官网)\n'
    printf '  4) www.speedtest.net  (全球测速网)\n'
    printf '  5) www.itunes.com     (Apple iTunes)\n'
    printf '  6) 自定义域名\n'
    if [[ -n $old_sni ]]; then
      printf '  直接回车：保持当前值 %s\n' "$old_sni"
    else
      printf '  直接回车：默认选择 www.epicgames.com\n'
    fi
    read -r -p "请选择 [1-6]: " choice

    if [[ -z $choice && -n $old_sni ]]; then
      FAKE_SNI=$old_sni
    else
      case "${choice:-1}" in
        1) FAKE_SNI="www.epicgames.com" ;;
        2) FAKE_SNI="www.nvidia.com" ;;
        3) FAKE_SNI="www.amd.com" ;;
        4) FAKE_SNI="www.speedtest.net" ;;
        5) FAKE_SNI="www.itunes.com" ;;
        6)
          read -r -p "请输入自定义 SNI 域名: " custom_sni
          FAKE_SNI=$custom_sni
          ;;
        *)
          warn "请输入 1 到 6。"
          continue
          ;;
      esac
    fi

    FAKE_SNI=${FAKE_SNI,,}
    if valid_hostname "$FAKE_SNI"; then
      return
    fi
    warn "SNI 格式不正确，请重新选择或输入。"
  done
}

detect_install_udp_mode() {
  if ! command -v jq >/dev/null 2>&1 &&
    ! service_owns_udp_port "$XBOARD_SERVICE" "$NODE_PORT" &&
    service_owns_udp_port "$SINGBOX_SERVICE" "$NODE_PORT"; then
    ensure_hy2_command jq
  fi
  UDP_BACKEND=$(detect_udp_backend "$NODE_PORT" 2>/dev/null || true)
  case "$UDP_BACKEND" in
    xboard)
      UDP_MODE=kernel
      if xboard_hysteria2_is_confirmed "$NODE_PORT"; then
        info "已确认 xboard-node Hysteria2 UDP 后端：${NODE_PORT}。"
      else
        info "检测到 xboard-node 正在监听 UDP ${NODE_PORT}；安装时将根据实际节点配置确认是否为 Hysteria2。"
      fi
      ;;
    singbox)
      UDP_MODE=kernel
      info "检测到官方 sing-box Hysteria2 UDP 后端：${NODE_PORT}。"
      ;;
    *)
      UDP_MODE=none
      UDP_BACKEND=none
      if service_owns_udp_port "$SINGBOX_SERVICE" "$NODE_PORT" &&
        singbox_has_hysteria2_port "$NODE_PORT" &&
        ! standalone_singbox_version_supported; then
        warn "检测到 sing-box HY2，但其版本不是受支持的 ${STANDALONE_SINGBOX_VERSION}，不会替换二进制，已自动回退为仅 TCP。"
      elif udp_port_is_listening "$NODE_PORT"; then
        warn "UDP ${NODE_PORT} 不是受支持的 xboard-node/sing-box HY2，已自动回退为仅 TCP。"
      else
        info "未检测到受支持的 HY2 UDP 后端，将按纯 TCP 模式配置。"
      fi
      ;;
  esac
}

read_install_values() {
  local old_node_port old_proxy_port old_sni input suggested_proxy_port

  load_state
  old_node_port=$NODE_PORT
  old_proxy_port=$PROXY_PORT
  old_sni=$FAKE_SNI

  printf '\n请填写后端端口、选择大厂 SNI 并设置 Nginx 公网端口。\n\n'

  while true; do
    if [[ -n $old_node_port ]]; then
      read -r -p "请输入 TLS 节点端口 [$old_node_port]: " input
      NODE_PORT=${input:-$old_node_port}
    else
      read -r -p "请输入 TLS 节点端口: " NODE_PORT
    fi
    valid_port "$NODE_PORT" && break
    warn "端口必须是 1 到 65535 之间的数字。"
  done

  detect_install_udp_mode

  read_sni_value "$old_sni"

  if valid_port "$old_proxy_port" && [[ $old_proxy_port -ne $NODE_PORT ]]; then
    suggested_proxy_port=$old_proxy_port
  else
    suggested_proxy_port=$((NODE_PORT + 1))
    if (( suggested_proxy_port > 65535 )); then
      suggested_proxy_port=39001
    fi
  fi

  while true; do
    read -r -p "请输入 Nginx 公网端口 [$suggested_proxy_port]: " input
    PROXY_PORT=${input:-$suggested_proxy_port}
    if ! valid_port "$PROXY_PORT"; then
      warn "端口必须是 1 到 65535 之间的数字。"
      continue
    fi
    if [[ $PROXY_PORT -eq $NODE_PORT ]]; then
      warn "Nginx 公网端口不能与节点后端端口相同。"
      continue
    fi
    if port_is_in_use "$PROXY_PORT" && [[ $PROXY_PORT != "$old_proxy_port" ]]; then
      warn "端口 $PROXY_PORT 已被其他服务占用。"
      continue
    fi
    break
  done
}

install_or_reconfigure() {
  local module_path preflight_conf xboard_fell_back=0
  local old_node_port old_proxy_port old_sni old_udp_mode old_udp_backend

  load_state
  old_node_port=$NODE_PORT
  old_proxy_port=$PROXY_PORT
  old_sni=$FAKE_SNI
  old_udp_mode=$UDP_MODE
  old_udp_backend=$UDP_BACKEND
  read_install_values

  printf '\n准备应用以下配置：\n'
  printf '  节点后端端口：%s（仅供本机 Nginx 回连）\n' "$NODE_PORT"
  printf '  Nginx 公网端口：%s（用户连接此端口）\n' "$PROXY_PORT"
  printf '  大厂 SNI：%s\n' "$FAKE_SNI"
  case "${UDP_BACKEND:-none}" in
    xboard)
      if xboard_hysteria2_is_confirmed "$NODE_PORT" "$FAKE_SNI"; then
        printf '  UDP/HY2：已确认 xboard-node Hysteria2（兼容 Salamander）\n'
      else
        printf '  UDP/HY2：xboard-node UDP 候选，安装时确认协议；非 HY2 自动回退 TCP\n'
      fi
      ;;
    singbox) printf '  UDP/HY2：已确认官方 sing-box Hysteria2（兼容 Salamander）\n' ;;
    *) printf '  UDP/HY2：未识别，自动使用纯 TCP\n' ;;
  esac
  printf '  节点后端配置及密码：保持不变\n'
  printf '  HTTP 申请证书及 80 端口：不修改\n\n'
  confirm "确认安装或重新配置吗？" || {
    info "操作已取消。"
    return
  }

  install_dependencies

  if [[ $UDP_MODE == none ]] && ! tcp_port_is_listening "$NODE_PORT"; then
    die "TCP 端口 $NODE_PORT 没有服务监听。请先确认 TCP 节点已正常运行。"
  fi
  if [[ $UDP_MODE != none ]] &&
    ! tcp_port_is_listening "$NODE_PORT" && ! udp_port_is_listening "$NODE_PORT"; then
    die "TCP/UDP 端口 $NODE_PORT 都没有服务监听。请先确认节点已正常运行。"
  fi
  if [[ $UDP_MODE != none ]] && ! udp_port_is_listening "$NODE_PORT"; then
    die "UDP 端口 $NODE_PORT 没有服务监听。请先确认 HY2 节点已正常运行。"
  fi

  module_path=$(find_stream_module) || die "没有找到 Nginx Stream 模块。"
  mkdir -p "$BASE_DIR"
  mkdir -p "$LOG_DIR"
  chmod 0755 "$LOG_DIR"
  preflight_conf=$(mktemp)
  write_nginx_config "$module_path" "$preflight_conf"
  if ! nginx -t -c "$preflight_conf" -p "$BASE_DIR/"; then
    rm -f "$preflight_conf"
    die "Nginx 配置校验失败，现有分流和节点后端均未修改。"
  fi

  # 参数相同时分别升级入口和 HY2 后端，避免重建防火墙和其他入口配置。
  if [[ $NODE_PORT == "$old_node_port" && $PROXY_PORT == "$old_proxy_port" &&
    $FAKE_SNI == "$old_sni" && $UDP_MODE == "$old_udp_mode" &&
    $UDP_BACKEND == "$old_udp_backend" && -f $STATE_FILE && -f $SERVICE_FILE &&
    -x $FW_HELPER && -f $NGINX_CONF ]] &&
    systemctl is-active --quiet "$APP"; then
    if grep -Eq '^[[:space:]]*default[[:space:]]+(cover_backend|reject_backend);' "$NGINX_CONF"; then
      if cmp -s "$preflight_conf" "$NGINX_CONF" &&
        grep -Fxq "ExecStartPre=/bin/rm -f ${NGINX_REJECT_SOCKET}" "$SERVICE_FILE" &&
        grep -Fxq "ExecStopPost=/bin/rm -f ${NGINX_REJECT_SOCKET}" "$SERVICE_FILE" &&
        wait_for_nginx_frontend yes; then
        rm -f "$preflight_conf"
        info "Nginx 未匹配 SNI 入口已经按当前方案运行。"
      else
        upgrade_nginx_default_route "$preflight_conf"
      fi
      if [[ $UDP_MODE != none ]] && ! hy2_backend_patch_is_current; then
        build_configured_hy2_backend
        install_configured_hy2_backend xboard_fell_back
        (( xboard_fell_back == 0 )) || die "更新后未确认 HY2，已恢复此前的 xboard-node。"
      fi
      return
    fi
  fi

  # 先准备并启动 HY2 后端，保留旧入口供下载、编译和回滚期间使用。
  build_configured_hy2_backend
  install_configured_hy2_backend xboard_fell_back

  # 先撤销旧转发，保证重新配置时不会残留规则或占用内部端口。
  cleanup_legacy_install
  if systemctl is-active --quiet "$APP" 2>/dev/null; then
    systemctl stop "$APP"
  fi
  if [[ -x $FW_HELPER ]]; then
    "$FW_HELPER" stop >/dev/null 2>&1 || true
  fi
  cleanup_quic_filter
  rm -f "$BASE_DIR/salamander.key"
  rm -f "/var/log/${APP}.log" "/run/${APP}.pid"

  if port_is_in_use "$PROXY_PORT"; then
    rm -f "$preflight_conf"
    die "Nginx 公网端口 $PROXY_PORT 仍被其他服务占用，请重新运行并选择其他端口。"
  fi

  case "${UDP_BACKEND:-none}" in
    xboard)
      restore_standalone_singbox
      SINGBOX_BIN_PATH=""
      if (( xboard_fell_back )); then
        UDP_MODE=none
        UDP_BACKEND=none
        XBOARD_BIN_PATH=""
        warn "已确认 xboard-node 的 UDP ${NODE_PORT} 不是 Hysteria2，已恢复原版并回退为纯 TCP。"
        if ! tcp_port_is_listening "$NODE_PORT"; then
          rm -f "$preflight_conf"
          die "该端口也没有 TCP 服务，无法继续配置；节点后端未被修改。"
        fi
        rm -f "$preflight_conf"
        preflight_conf=$(mktemp)
        write_nginx_config "$module_path" "$preflight_conf"
        if ! nginx -t -c "$preflight_conf" -p "$BASE_DIR/"; then
          rm -f "$preflight_conf"
          die "回退 TCP 后的 Nginx 配置校验失败。"
        fi
      fi
      ;;
    singbox)
      restore_xboard_node
      XBOARD_BIN_PATH=""
      ;;
    *)
      restore_xboard_node
      restore_standalone_singbox
      XBOARD_BIN_PATH=""
      SINGBOX_BIN_PATH=""
      ;;
  esac

  mkdir -p "$BASE_DIR"
  install -m 0644 "$preflight_conf" "$NGINX_CONF"
  rm -f "$preflight_conf"
  write_logrotate_config
  write_firewall_helper
  write_service
  write_state
  systemctl daemon-reload
  systemctl enable --now "$APP"
  wait_for_nginx_frontend yes || die "入口未正常监听，请运行 systemctl status ${APP} 检查状态。"

  printf '\n'
  ok "安装/配置完成。"
  printf '  节点后端端口：%s（公网已封锁）\n' "$NODE_PORT"
  printf '  用户连接端口：%s\n' "$PROXY_PORT"
  printf '  客户端 SNI：%s\n' "$FAKE_SNI"
  case "${UDP_BACKEND:-none}" in
    xboard) printf '  UDP/HY2：xboard-node 内核 SNI 校验已启用\n' ;;
    singbox) printf '  UDP/HY2：官方 sing-box 内核 SNI 校验已启用\n' ;;
  esac
  printf '\n客户端或面板订阅需要修改：\n'
  printf '  1. SNI 改为 %s\n' "$FAKE_SNI"
  printf '  2. 端口改为 %s\n' "$PROXY_PORT"
  printf '  3. 开启“跳过证书验证 / insecure”\n'
  printf '  4. 节点地址和密码保持原样\n'
  printf '\n'
  warn "若客户端支持证书公钥固定，建议固定公钥，不要只依赖 insecure。"
  [[ $UDP_MODE == none ]] || warn "Salamander 配置继续由 HY2 后端管理，本脚本不会读取或修改。"
  if [[ $UDP_MODE == none ]]; then
    warn "请确认云厂商安全组已经放行 TCP ${PROXY_PORT}，主机防火墙无法代替云安全组。"
  else
    warn "请确认云厂商安全组已经放行 TCP 和 UDP ${PROXY_PORT}。"
  fi
}

show_status() {
  local udp_service="" udp_label=""
  load_state
  printf '\n========== 当前状态 ==========\n'
  if [[ -z $NODE_PORT ]]; then
    printf '状态：尚未安装\n'
    return
  fi

  printf 'TLS 后端端口：%s（禁止公网直连）\n' "$NODE_PORT"
  printf 'Nginx 公网端口：%s（用户连接端口）\n' "$PROXY_PORT"
  printf '大厂 SNI：%s\n' "$FAKE_SNI"
  case "${UDP_BACKEND:-none}" in
    xboard)
      if xboard_hysteria2_is_confirmed "$NODE_PORT" "$FAKE_SNI"; then
        printf 'UDP/HY2：已确认 xboard-node Hysteria2 内核 SNI 校验\n'
      else
        printf 'UDP/HY2：异常，xboard-node 当前未确认是 Hysteria2\n'
      fi
      ;;
    singbox)
      if standalone_singbox_hysteria2_is_confirmed "$NODE_PORT"; then
        printf 'UDP/HY2：已确认官方 sing-box Hysteria2 内核 SNI 校验\n'
      else
        printf 'UDP/HY2：异常，sing-box 当前未确认是 Hysteria2\n'
      fi
      ;;
    *) printf 'UDP/HY2：未启用（纯 TCP）\n' ;;
  esac

  if systemctl is-active --quiet "$APP" 2>/dev/null; then
    printf '分流服务：运行中\n'
  elif systemctl is-active --quiet "$LEGACY_APP" 2>/dev/null; then
    printf '分流服务：旧版正在运行，请选择“安装 / 重新配置”完成迁移\n'
  else
    printf '分流服务：未运行\n'
  fi

  if tcp_port_is_listening "$NODE_PORT"; then
    printf 'TCP 后端监听：正常\n'
  elif [[ ${UDP_MODE:-none} != none ]]; then
    printf 'TCP 后端监听：未启用（仅使用 HY2 时正常）\n'
  else
    printf 'TCP 后端监听：异常，端口未监听\n'
  fi

  if [[ ${UDP_MODE:-none} != none ]]; then
    if udp_port_is_listening "$NODE_PORT"; then
      printf 'HY2 后端 UDP 监听：正常\n'
    else
      printf 'HY2 后端 UDP 监听：异常，端口未监听\n'
    fi
    if udp_port_is_listening "$PROXY_PORT"; then
      printf 'QUIC 公网 UDP 监听：正常\n'
    else
      printf 'QUIC 公网 UDP 监听：异常，端口未监听\n'
    fi
    udp_service=$(udp_backend_service 2>/dev/null || true)
    case "${UDP_BACKEND:-none}" in
      xboard) udp_label="xboard-node" ;;
      singbox) udp_label="sing-box" ;;
      *) udp_label="HY2 后端" ;;
    esac
    if [[ -n $udp_service ]] && systemctl is-active --quiet "$udp_service" 2>/dev/null; then
      printf '%s：运行中\n' "$udp_label"
    else
      printf '%s：未运行\n' "$udp_label"
    fi
    case "${UDP_BACKEND:-none}" in
      xboard)
        if [[ -f $XBOARD_DROPIN_FILE && -r $XBOARD_PATCH_STATE ]] &&
          xboard_hysteria2_is_confirmed "$NODE_PORT" "$FAKE_SNI"; then
          printf 'HY2 内核 SNI 补丁：已安装\n'
        else
          printf 'HY2 内核 SNI 补丁：未完整安装或协议未确认\n'
        fi
        ;;
      singbox)
        if [[ -f $STANDALONE_SINGBOX_DROPIN_FILE && -r $STANDALONE_SINGBOX_PATCH_STATE ]] &&
          standalone_singbox_hysteria2_is_confirmed "$NODE_PORT" &&
          standalone_singbox_sni_guard_is_configured "$NODE_PORT" "$FAKE_SNI"; then
          printf 'HY2 内核 SNI 补丁：已安装\n'
        else
          printf 'HY2 内核 SNI 补丁：未完整安装或协议未确认\n'
        fi
        ;;
    esac
  fi

  if port_is_listening "$PROXY_PORT"; then
    printf 'Nginx 公网监听：正常\n'
  else
    printf 'Nginx 公网监听：异常，端口未监听\n'
  fi

  if iptables -S INPUT 2>/dev/null | grep -q "${APP}-front-accept"; then
    printf 'IPv4 Nginx端口：已开放\n'
  else
    printf 'IPv4 Nginx端口：未开放\n'
  fi
  if iptables -t raw -S PREROUTING 2>/dev/null | grep -q "${APP}-backend-drop"; then
    printf 'IPv4 后端端口：已封锁公网访问\n'
  else
    printf 'IPv4 后端端口：未封锁\n'
  fi
  if [[ ${UDP_MODE:-none} != none ]]; then
    if iptables -S INPUT 2>/dev/null | grep -q "${APP}-front-udp-accept"; then
      printf 'IPv4 Nginx UDP端口：已开放\n'
    else
      printf 'IPv4 Nginx UDP端口：未开放\n'
    fi
    if iptables -t raw -S PREROUTING 2>/dev/null | grep -q "${APP}-backend-udp-drop"; then
      printf 'IPv4 后端 UDP端口：已封锁公网访问\n'
    else
      printf 'IPv4 后端 UDP端口：未封锁\n'
    fi
  fi
  if [[ -s /proc/net/if_inet6 ]]; then
    if ip6tables -S INPUT 2>/dev/null | grep -q "${APP}-front-accept" &&
      ip6tables -t raw -S PREROUTING 2>/dev/null | grep -q "${APP}-backend-drop"; then
      if [[ ${UDP_MODE:-none} == none ]] ||
        (ip6tables -S INPUT 2>/dev/null | grep -q "${APP}-front-udp-accept" &&
          ip6tables -t raw -S PREROUTING 2>/dev/null | grep -q "${APP}-backend-udp-drop"); then
        printf 'IPv6 入口及后端保护：已启用\n'
      else
        printf 'IPv6 入口及后端保护：未完整启用\n'
      fi
    else
      printf 'IPv6 入口及后端保护：未完整启用\n'
    fi
  fi
}

start_service() {
  local udp_service="" udp_status=0
  load_state
  [[ -f $SERVICE_FILE ]] || die "尚未安装，请先选择“安装 / 重新配置”。"
  if [[ ${UDP_MODE:-none} != none ]]; then
    udp_service=$(udp_backend_service) || die "没有记录有效的 HY2 后端服务。"
    if [[ ${UDP_BACKEND:-none} == xboard ]] && ! systemctl is-active --quiet "$udp_service"; then
      rm -f "$(xboard_hy2_marker_file "$NODE_PORT")"
    fi
    systemctl start "$udp_service" || die "HY2 后端启动失败。"
    wait_for_configured_udp_backend || udp_status=$?
    if (( udp_status != 0 )); then
      systemctl stop "$APP" >/dev/null 2>&1 || true
      if (( udp_status == 2 )); then
        die "目标 UDP ${NODE_PORT} 当前未确认是 Hysteria2，分流服务未启动。"
      fi
      die "HY2 后端启动后未正常监听 UDP ${NODE_PORT}，分流服务未启动。"
    fi
  fi
  systemctl start "$APP"
  ok "服务已启动。"
}

stop_service() {
  load_state
  [[ -f $SERVICE_FILE ]] || die "尚未安装。"
  systemctl stop "$APP"
  ok "服务已停止；原后端端口继续保持封锁，卸载后才恢复直连。"
}

restart_service() {
  local udp_service="" udp_status=0
  load_state
  [[ -f $SERVICE_FILE ]] || die "尚未安装，请先选择“安装 / 重新配置”。"
  if [[ ${UDP_MODE:-none} != none ]]; then
    udp_service=$(udp_backend_service) || die "没有记录有效的 HY2 后端服务。"
    systemctl stop "$APP" >/dev/null 2>&1 || true
    if [[ ${UDP_BACKEND:-none} == xboard ]]; then
      rm -f "$(xboard_hy2_marker_file "$NODE_PORT")"
    fi
    systemctl restart "$udp_service" || die "HY2 后端重启失败；分流服务保持停止。"
    wait_for_configured_udp_backend || udp_status=$?
    if (( udp_status != 0 )); then
      if (( udp_status == 2 )); then
        die "目标 UDP ${NODE_PORT} 重启后未确认是 Hysteria2；分流服务保持停止。"
      fi
      die "HY2 后端重启后未正常监听 UDP ${NODE_PORT}；分流服务保持停止。"
    fi
  fi
  systemctl restart "$APP"
  ok "服务已重启。"
}

show_logs() {
  local udp_service="" udp_label=""
  load_state
  printf '\n========== 服务状态 ==========\n'
  systemctl --no-pager --full status "$APP" 2>/dev/null || true
  if [[ ${UDP_MODE:-none} != none ]]; then
    udp_service=$(udp_backend_service 2>/dev/null || true)
    case "${UDP_BACKEND:-none}" in
      xboard) udp_label="xboard-node" ;;
      singbox) udp_label="sing-box" ;;
      *) udp_label="HY2 后端" ;;
    esac
    printf '\n========== %s 内核 SNI 服务 ==========\n' "$udp_label"
    [[ -z $udp_service ]] || systemctl --no-pager --full status "$udp_service" 2>/dev/null || true
  fi

  printf '\n========== 最近 SNI 路由 ==========\n'
  if [[ -f ${LOG_DIR}/access.log ]]; then
    tail -n 100 "${LOG_DIR}/access.log"
  else
    printf '暂无访问日志。\n'
  fi

  if [[ ${UDP_MODE:-none} != none ]]; then
    printf '\n========== 最近 HY2 UDP 转发 ==========\n'
    if [[ -f ${LOG_DIR}/udp-access.log ]]; then
      tail -n 100 "${LOG_DIR}/udp-access.log"
    else
      printf '暂无 QUIC 访问日志。\n'
    fi
    printf '\n========== 最近 %s 日志 ==========\n' "$udp_label"
    [[ -z $udp_service ]] || journalctl -u "$udp_service" -n 100 --no-pager -l 2>/dev/null || true
  fi
  printf '\n========== 最近错误 ==========\n'
  if [[ -f ${LOG_DIR}/error.log ]]; then
    tail -n 100 "${LOG_DIR}/error.log"
  else
    printf '暂无错误日志。\n'
  fi
}

remove_app() {
  load_state
  if [[ ! -f $SERVICE_FILE && ! -d $BASE_DIR ]] && ! legacy_install_exists; then
    info "当前没有安装。"
    return
  fi

  confirm "确认卸载 SNI 分流吗？卸载后 TLS 节点将恢复直接连接。" || {
    info "操作已取消。"
    return
  }

  cleanup_legacy_install
  cleanup_quic_filter
  if [[ -x $FW_HELPER ]]; then
    "$FW_HELPER" stop || true
  fi
  systemctl disable --now "$APP" >/dev/null 2>&1 || true
  restore_xboard_node
  restore_standalone_singbox
  rm -f "$SERVICE_FILE" "$FW_HELPER"
  rm -f "/var/log/${APP}.log" "/run/${APP}.pid"
  rm -f "$LOGROTATE_FILE"
  rm -rf "$LOG_DIR"
  [[ ! -d $CACHE_DIR ]] || chmod -R u+w "$CACHE_DIR" 2>/dev/null || true
  rm -rf "$CACHE_DIR"
  rm -rf "$BASE_DIR"
  rm -rf "$GO_TOOLCHAIN_ROOT"
  rmdir "$(dirname "$GO_TOOLCHAIN_ROOT")" >/dev/null 2>&1 || true
  systemctl daemon-reload
  ok "已卸载，Nginx 和系统已有依赖予以保留，原节点端口已恢复直连。"
}

show_menu() {
  while true; do
    printf '\n'
    printf '========================================\n'
    printf '       TLS 节点大厂 SNI 分流管理\n'
    printf '========================================\n'
    printf '  1. 安装 / 重新配置\n'
    printf '  2. 查看运行状态\n'
    printf '  3. 启动服务\n'
    printf '  4. 停止服务\n'
    printf '  5. 重启服务\n'
    printf '  6. 查看日志\n'
    printf '  7. 卸载分流\n'
    printf '  0. 退出\n'
    printf '========================================\n'
    read -r -p "请选择 [0-7]: " choice

    case "$choice" in
      1) install_or_reconfigure; pause_menu ;;
      2) show_status; pause_menu ;;
      3) start_service; pause_menu ;;
      4) stop_service; pause_menu ;;
      5) restart_service; pause_menu ;;
      6) show_logs; pause_menu ;;
      7) remove_app; pause_menu ;;
      0) exit 0 ;;
      *) warn "请输入 0 到 7。" ;;
    esac
  done
}

require_root
case "${1:-menu}" in
  menu) show_menu ;;
  install|configure) install_or_reconfigure ;;
  status) show_status ;;
  start) start_service ;;
  stop) stop_service ;;
  restart) restart_service ;;
  logs) show_logs ;;
  remove|uninstall) remove_app ;;
  *) die "未知参数。直接运行脚本可进入中文菜单。" ;;
esac
