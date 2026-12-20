#!/usr/bin/env bash
# Realm v7 manager for Debian 12/13 with systemd.
set -Eeuo pipefail
umask 077

APP_NAME=realm
BIN_PATH=/usr/local/bin/realm
BIN_DIR=/usr/local/bin
CONF_DIR=/etc/realm
CONF_FILE=/etc/realm/config.toml
SERVICE_FILE=/etc/systemd/system/realm.service
LOCK_FILE=/run/lock/realm-v7.lock
GITHUB_PROXY_PREFIX=https://gh-proxy.com/
RELEASE_API=https://api.github.com/repos/zhboner/realm/releases/latest
RELEASE_API_PROXY=${GITHUB_PROXY_PREFIX}${RELEASE_API}
TMP_DIR=
STAGE_DIR=
TMP_BASE=

DIRECT_CURL_OPTS=(--fail --location --show-error --silent --retry 0
  --connect-timeout 30 --max-time 30
  --proto '=https' --proto-redir '=https' --tlsv1.2)
PROXY_CURL_OPTS=(--fail --location --show-error --silent --retry 2 --retry-delay 1
  --retry-connrefused --connect-timeout 10 --max-time 120
  --proto '=https' --proto-redir '=https' --tlsv1.2)

log() { printf '[i] %s\n' "$*" >&2; }
warn() { printf '[!] %s\n' "$*" >&2; }
err() { printf '[x] %s\n' "$*" >&2; }

cleanup() {
  if [[ -n $STAGE_DIR && $STAGE_DIR == "$BIN_DIR"/.realm-v7-stage.* ]]; then
    rm -rf -- "$STAGE_DIR"
  fi
  if [[ -n $TMP_DIR && -n $TMP_BASE && $TMP_DIR == "$TMP_BASE"/realm-v7.* ]]; then
    rm -rf -- "$TMP_DIR"
  fi
  TMP_DIR=
  STAGE_DIR=
}

on_exit() {
  local status=$?
  trap - EXIT INT TERM HUP
  cleanup || true
  exit "$status"
}

helper() {
  "${PYTHON:-/usr/bin/python3}" - "$@" <<'PY'
import ipaddress
import json
import os
from pathlib import Path
import re
import shutil
import socket
import sys
import tarfile


def address(value, listen=False):
    if not isinstance(value, str):
        raise ValueError("地址必须是字符串")
    value = value.strip()
    if re.fullmatch(r"[0-9]{1,5}", value):
        value = ("0.0.0.0:" if listen else "127.0.0.1:") + value
    match = re.fullmatch(r"\[([^\]]+)\]:([0-9]{1,5})", value)
    if match:
        host, port = match.groups()
        if "%" in host:
            raise ValueError("IPv6 zone ID 暂不支持")
        ip = ipaddress.IPv6Address(host)
        host = "[{}]".format(ip)
    else:
        match = re.fullmatch(r"([^:\s]+):([0-9]{1,5})", value)
        if not match:
            raise ValueError("地址格式应为 IPv4:端口、[IPv6]:端口或域名:端口")
        host, port = match.groups()
        try:
            host = str(ipaddress.IPv4Address(host))
        except ipaddress.AddressValueError:
            if listen:
                raise ValueError("监听地址请使用 IPv4 或 [IPv6]")
            host = host.encode("idna").decode("ascii").lower()
            labels = host.rstrip(".").split(".")
            if len(host) > 253 or any(
                not re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", label)
                for label in labels
            ):
                raise ValueError("域名格式无效")
    port = int(port)
    if not 1 <= port <= 65535:
        raise ValueError("端口必须在 1-65535 之间")
    return "{}:{}".format(host, port)


def check_listen_bind(value):
    normalized = address(value, True)
    match = re.fullmatch(r"\[([^\]]+)\]:([0-9]+)", normalized)
    if match:
        host = match.group(1)
        family = socket.AF_INET6
    else:
        host = normalized.rsplit(":", 1)[0]
        family = socket.AF_INET
    listener = socket.socket(family, socket.SOCK_STREAM)
    try:
        bind_address = (host, 0, 0, 0) if family == socket.AF_INET6 else (host, 0)
        listener.bind(bind_address)
    except OSError as exc:
        raise ValueError(
            "监听地址 {} 不能在本机绑定。公网地址通常不在网卡上，请只输入端口以监听 0.0.0.0:端口。".format(normalized)
        ) from exc
    finally:
        listener.close()


def stable_release(path):
    data = json.loads(Path(path).read_text(encoding="utf-8"))
    tag = data.get("tag_name", "")
    if data.get("draft") or data.get("prerelease") or not re.fullmatch(r"v?[0-9]+\.[0-9]+\.[0-9]+", tag):
        raise ValueError("官方发行信息不是有效的稳定版本")
    print(tag)


def release_asset(path, name):
    data = json.loads(Path(path).read_text(encoding="utf-8"))
    matches = [item for item in data.get("assets", []) if item.get("name") == name]
    if not matches:
        sys.exit(3)
    if len(matches) != 1:
        raise ValueError("官方发行包名称重复")
    item = matches[0]
    digest = item.get("digest", "")
    url = item.get("browser_download_url", "")
    expected = "https://github.com/zhboner/realm/releases/download/{}/{}".format(
        data["tag_name"], name
    )
    if not re.fullmatch(r"sha256:[0-9a-fA-F]{64}", digest) or url != expected:
        raise ValueError("官方发行包缺少有效 SHA-256 或下载地址异常")
    print(digest[7:].lower() + "|" + url)


def extract_archive(path, destination):
    with tarfile.open(path, "r:gz") as archive:
        members = archive.getmembers()
        if any(member.name.startswith("/") or ".." in member.name.split("/") for member in members):
            raise ValueError("发行包包含不安全路径")
        matches = [member for member in members if member.name in ("realm", "./realm")]
        if len(matches) != 1 or not matches[0].isfile() or not 0 < matches[0].size <= 256 * 1024 * 1024:
            raise ValueError("发行包内没有唯一且有效的 realm 普通文件")
        with archive.extractfile(matches[0]) as source, open(destination, "wb") as output:
            shutil.copyfileobj(source, output)
    os.chmod(destination, 0o755)


def selected(text, count):
    text = re.sub(r"\s+", "", text)
    if not re.fullmatch(r"[0-9]+(?:-[0-9]+)?(?:,[0-9]+(?:-[0-9]+)?)*", text):
        raise ValueError("索引格式无效，请输入 1,3,5-7 这样的索引或区间")
    result = set()
    for part in text.split(","):
        bounds = [int(item) for item in part.split("-")]
        low, high = min(bounds), max(bounds)
        if low < 1 or high > count:
            raise ValueError("索引超出范围，有效范围为 1-{}".format(count))
        result.update(range(low - 1, high))
    return sorted(result)


def load_config(path):
    import tomlkit
    from tomlkit.items import AoT, Array

    doc = tomlkit.parse(Path(path).read_text(encoding="utf-8"))
    items = doc.get("endpoints")
    if items is None or isinstance(items, Array) and not items:
        items = []
    elif not isinstance(items, AoT):
        raise ValueError("endpoints 必须使用 [[endpoints]] 配置")
    return tomlkit, doc, items


def protocols(doc, endpoint):
    global_network = doc.get("network", {})
    endpoint_network = endpoint.get("network", {})
    if not hasattr(global_network, "get") or not hasattr(endpoint_network, "get"):
        raise ValueError("network 必须是 TOML 表")
    tcp = not endpoint_network.get("no_tcp", global_network.get("no_tcp", False))
    udp = endpoint_network.get("use_udp", global_network.get("use_udp", False))
    return [name for name, enabled in (("TCP", tcp), ("UDP", udp)) if enabled]


def validate(doc, items):
    global_network = doc.get("network", {})
    if not hasattr(global_network, "get"):
        raise ValueError("network 必须是 TOML 表")
    for key in ("no_tcp", "use_udp", "ipv6_only"):
        if key in global_network and not isinstance(global_network[key], bool):
            raise ValueError("network.{} 必须是布尔值".format(key))
    seen = set()
    for endpoint in items:
        if not hasattr(endpoint, "get"):
            raise ValueError("endpoints 中的每项必须是 TOML 表")
        listen = address(endpoint.get("listen"), True)
        address(endpoint.get("remote"))
        if listen in seen:
            raise ValueError("存在重复的监听地址：" + listen)
        seen.add(listen)
        network = endpoint.get("network", {})
        if not hasattr(network, "get"):
            raise ValueError("endpoint.network 必须是 TOML 表")
        for key in ("no_tcp", "use_udp", "ipv6_only"):
            if key in network and not isinstance(network[key], bool):
                raise ValueError("endpoint.network.{} 必须是布尔值".format(key))


def normalize_unbindable_ipv4_listeners(doc, items):
    changed = 0
    for endpoint in items:
        current = address(endpoint.get("listen"), True)
        if current.startswith("["):
            continue
        host, port = current.rsplit(":", 1)
        if host == "0.0.0.0":
            continue
        try:
            check_listen_bind(current)
        except ValueError:
            replacement = "0.0.0.0:" + port
            check_listen_bind(replacement)
            old_item = endpoint.get("listen")
            comment = getattr(getattr(old_item, "trivia", None), "comment", "")
            endpoint["listen"] = replacement
            if comment:
                endpoint["listen"].comment(re.sub(r"^#\s*", "", comment))
            changed += 1

    if changed:
        validate(doc, items)
        for index, first in enumerate(items):
            first_host, first_port = address(first.get("listen"), True).rsplit(":", 1)
            first_protocols = set(protocols(doc, first))
            for second in items[index + 1:]:
                second_host, second_port = address(second.get("listen"), True).rsplit(":", 1)
                if first_port != second_port or not first_protocols.intersection(protocols(doc, second)):
                    continue
                if first_host == "0.0.0.0" or second_host == "0.0.0.0" or first_host == second_host:
                    raise ValueError(
                        "修复监听地址后节点端口冲突：{} 与 {}。请先调整其中一个监听端口。".format(
                            first.get("listen"), second.get("listen")
                        )
                    )
    return changed


def config_command(args):
    import tomlkit
    from tomlkit.items import AoT

    command, source = args[0], args[1]
    _, doc, items = load_config(source)
    validate(doc, items)
    if command == "validate":
        return
    if command == "normalize-listeners":
        changed = normalize_unbindable_ipv4_listeners(doc, items)
        if changed:
            Path(source).write_text(tomlkit.dumps(doc), encoding="utf-8")
        print(changed)
        return
    if command == "count":
        print(len(items))
        return
    if command == "list":
        if not items:
            print("（暂无转发节点）")
        for index, endpoint in enumerate(items, 1):
            listen_item = endpoint.get("listen", "?")
            remark = getattr(getattr(listen_item, "trivia", None), "comment", "")
            remark = re.sub(r"^#\s*remark:\s*", "", remark)
            enabled = "+".join(protocols(doc, endpoint)) or "已禁用"
            print("{}) {}  {} -> {}{}".format(
                index, enabled, listen_item, endpoint.get("remote", "?"),
                " | " + remark if remark else ""
            ))
        return
    if command == "add":
        target, listen, remote, protocol, remark = args[2:]
        listen = address(listen, True)
        remote = address(remote)
        if any(address(endpoint.get("listen"), True) == listen for endpoint in items):
            raise ValueError("已有相同的监听地址：" + listen)
        if any(ord(char) < 32 or ord(char) == 127 for char in remark):
            raise ValueError("备注不能包含控制字符")
        values = {
            "tcp": {"no_tcp": False, "use_udp": False},
            "udp": {"no_tcp": True, "use_udp": True},
            "both": {"no_tcp": False, "use_udp": True},
        }
        if protocol not in values:
            raise ValueError("协议必须是 tcp、udp 或 both")
        if "endpoints" not in doc or not isinstance(doc["endpoints"], AoT):
            doc["endpoints"] = tomlkit.aot()
        endpoint = tomlkit.table()
        endpoint.add("listen", listen)
        if remark:
            endpoint["listen"].comment("remark: " + remark)
        endpoint.add("remote", remote)
        network = tomlkit.inline_table()
        network.update(values[protocol])
        endpoint.add("network", network)
        doc["endpoints"].append(endpoint)
        validate(doc, doc["endpoints"])
        Path(target).write_text(tomlkit.dumps(doc), encoding="utf-8")
        return
    if command == "delete":
        target, indices_text = args[2:]
        indexes = selected(indices_text, len(items))
        for index in reversed(indexes):
            del doc["endpoints"][index]
        if not doc["endpoints"]:
            del doc["endpoints"]
        Path(target).write_text(tomlkit.dumps(doc), encoding="utf-8")
        return
    raise ValueError("未知配置命令：" + command)


def main():
    command, *args = sys.argv[1:]
    if command == "release":
        stable_release(args[0])
    elif command == "asset":
        release_asset(args[0], args[1])
    elif command == "extract":
        extract_archive(args[0], args[1])
    elif command == "address":
        print(address(args[1], args[0] == "listen"))
    elif command == "bind-check":
        check_listen_bind(args[0])
    else:
        config_command([command] + args)


try:
    main()
except Exception as exc:
    print("[x] " + str(exc), file=sys.stderr)
    sys.exit(1)
PY
}

system_check() {
  [[ $(uname -s) == Linux ]] || { err '仅支持 Linux。'; return 1; }
  [[ -r /etc/os-release ]] || { err '无法识别当前发行版。'; return 1; }
  # shellcheck disable=SC1091
  . /etc/os-release
  [[ ${ID:-} == debian && ${VERSION_ID:-} =~ ^(12|13)([.]|$) ]] || {
    err "仅支持 Debian 12/13，当前为 ${PRETTY_NAME:-未知系统}。"; return 1;
  }
  [[ -d /run/systemd/system ]] || { err '当前系统未由 systemd 管理。'; return 1; }
}

ensure_dependencies() {
  local mode=${1:-install} name
  local required=(python3)
  local packages=(python3)
  if [[ $mode == install ]]; then
    required+=(curl sha256sum mktemp chmod mkdir rm mv cp date timeout uname flock systemctl)
    packages+=(curl coreutils util-linux systemd)
  fi
  local missing=()
  for name in "${required[@]}"; do
    command -v "$name" >/dev/null 2>&1 || missing+=("$name")
  done
  if ! command -v python3 >/dev/null 2>&1 || ! python3 -c 'import tomlkit' >/dev/null 2>&1; then
    if [[ $EUID != 0 ]] || ! command -v apt-get >/dev/null 2>&1; then
      err "缺少依赖 ${missing[*]:-python3-tomlkit}，请以 root 运行并允许脚本安装 Debian 依赖。"
      return 1
    fi
    packages+=(python3-tomlkit)
    log "安装 Debian 依赖：${packages[*]}。"
    apt-get update || return 1
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${packages[@]}" || return 1
  elif ((${#missing[@]})); then
    if [[ $EUID != 0 ]] || ! command -v apt-get >/dev/null 2>&1; then
      err "缺少命令：${missing[*]}。请以 root 安装 Debian 依赖。"
      return 1
    fi
    log "安装 Debian 依赖：${packages[*]}。"
    apt-get update || return 1
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${packages[@]}" || return 1
  fi
  for name in "${required[@]}"; do
    command -v "$name" >/dev/null 2>&1 || { err "依赖安装后仍缺少命令：$name"; return 1; }
  done
  python3 -c 'import tomlkit' >/dev/null 2>&1 || {
    err 'python3-tomlkit 安装后仍无法导入。'; return 1;
  }
  PYTHON=$(command -v python3)
}

prepare_workspace() {
  local tmp_base=${TMPDIR:-/tmp}
  cleanup
  tmp_base=${tmp_base%/}
  TMP_BASE=$tmp_base
  TMP_DIR=$(mktemp -d "$TMP_BASE/realm-v7.XXXXXX") || return 1
  if [[ ${1:-check} == install ]]; then
    mkdir -p "$BIN_DIR" || return 1
    STAGE_DIR=$(mktemp -d "$BIN_DIR/.realm-v7-stage.XXXXXX") || return 1
    STAGED_BIN=$STAGE_DIR/realm
  else
    STAGED_BIN=$TMP_DIR/realm
  fi
}

asset_candidates() {
  local arch
  case "$(uname -m)" in
    x86_64|amd64) arch=x86_64 ;;
    aarch64|arm64) arch=aarch64 ;;
    *) err "当前官方发行包未配置支持此架构：$(uname -m)"; return 1 ;;
  esac
  printf 'realm-%s-unknown-linux-%s.tar.gz\n' "$arch" musl "$arch" gnu-glibc2.28 "$arch" gnu
}

download_archive() {
  local proxy_url="${GITHUB_PROXY_PREFIX}${LATEST_ASSET_URL}"
  log "直连 GitHub：$LATEST_ASSET_URL（单次最多 30 秒）"
  if curl "${DIRECT_CURL_OPTS[@]}" -o "$TMP_DIR/realm.tar.gz" "$LATEST_ASSET_URL"; then
    if printf '%s  %s\n' "$LATEST_SHA256" "$TMP_DIR/realm.tar.gz" | sha256sum -c - >/dev/null 2>&1; then
      log '官方 SHA-256 校验通过。'
      return 0
    fi
    warn 'GitHub 直连下载内容的 SHA-256 不匹配，切换 gh-proxy.com 中转。'
  else
    warn 'GitHub 直连下载失败，切换 gh-proxy.com 中转。'
  fi

  log "通过 gh-proxy.com：$proxy_url"
  if curl "${PROXY_CURL_OPTS[@]}" -o "$TMP_DIR/realm.tar.gz" "$proxy_url" && \
    printf '%s  %s\n' "$LATEST_SHA256" "$TMP_DIR/realm.tar.gz" | sha256sum -c - >/dev/null 2>&1; then
    log '官方 SHA-256 校验通过。'
    return 0
  fi
  err 'GitHub 直连和 gh-proxy.com 中转均无法下载通过校验的官方发行包。'
  return 1
}

fetch_github_file() {
  local output=$1 direct_url=$2 proxy_url=$3
  shift 3
  log "直连 GitHub：$direct_url（单次最多 30 秒）"
  if curl "${DIRECT_CURL_OPTS[@]}" "$@" -o "$output" "$direct_url"; then
    return 0
  fi
  warn 'GitHub 直连失败，切换 gh-proxy.com 中转。'
  log "通过 gh-proxy.com：$proxy_url"
  curl "${PROXY_CURL_OPTS[@]}" "$@" -o "$output" "$proxy_url"
}

fetch_binary() {
  local candidates asset record status output expected
  candidates=$(asset_candidates) || return 1
  log '获取 Realm 最新稳定版信息。'
  fetch_github_file "$TMP_DIR/release.json" "$RELEASE_API" "$RELEASE_API_PROXY" \
    -H 'Accept: application/vnd.github+json' || {
    err 'GitHub 直连和 gh-proxy.com 中转均无法获取官方发行信息。'; return 1;
  }
  LATEST_TAG=$(helper release "$TMP_DIR/release.json") || return 1
  log "官方最新稳定版：$LATEST_TAG；系统架构：$(uname -m)。"
  while IFS= read -r asset; do
    if record=$(helper asset "$TMP_DIR/release.json" "$asset"); then
      IFS='|' read -r LATEST_SHA256 LATEST_ASSET_URL <<<"$record"
    else
      status=$?
      [[ $status == 3 ]] && warn "当前发行没有 $asset，尝试其他构建。"
      continue
    fi
    if ! download_archive; then
      continue
    fi
    if ! helper extract "$TMP_DIR/realm.tar.gz" "$STAGED_BIN"; then
      continue
    fi
    if output=$(timeout 15 env -u REALM_CONF "$STAGED_BIN" --version 2>&1); then
      expected=${LATEST_TAG#v}
      if [[ $output =~ ^[Rr]ealm[[:space:]]+([^[:space:]]+) ]] && [[ ${BASH_REMATCH[1]} == "$expected" ]]; then
        log "二进制验证通过：$output"
        return 0
      fi
      warn "版本输出与官方发行标签不符：$output"
    else
      status=$?
      warn "此构建无法在当前系统运行（退出码 $status）：$output"
    fi
  done <<<"$candidates"
  err '没有找到适用于当前系统且通过校验的官方构建。'
  return 1
}

current_version() {
  local output
  if [[ ! -x $BIN_PATH ]]; then
    printf '%s\n' '未安装'
  elif output=$(timeout 10 env -u REALM_CONF "$BIN_PATH" --version 2>&1); then
    printf '%s\n' "${output%%$'\n'*}"
  else
    printf '%s\n' '无法运行'
  fi
}

check_managed_paths() {
  local path
  for path in "$BIN_PATH" "$CONF_FILE" "$SERVICE_FILE"; do
    if [[ -L $path || ( -e $path && ! -f $path ) ]]; then
      err "受管理路径不是普通文件，请先检查：$path"
      return 1
    fi
  done
}

atomic_copy() {
  local source=$1 target=$2 mode=$3 temporary
  temporary=$(mktemp "${target}.new.XXXXXX") || return 1
  if ! cp -- "$source" "$temporary" || ! chmod "$mode" "$temporary" || ! mv -f -- "$temporary" "$target"; then
    rm -f -- "$temporary"
    return 1
  fi
}

backup_config() {
  local backup
  [[ -f $CONF_FILE ]] || return 0
  backup="${CONF_FILE}.bak.$(date +%Y%m%d-%H%M%S).$$"
  cp -p -- "$CONF_FILE" "$backup" || return 1
  log "旧配置已备份：$backup"
}

make_default_config() {
  cat >"$1" <<'EOF'
endpoints = []

[log]
level = "warn"
output = "stdout"

[network]
no_tcp = false
use_udp = false
EOF
}

write_service() {
  local target=$1
  cat >"$target" <<EOF
[Unit]
Description=Realm relay service
Wants=network-online.target
After=network-online.target nss-lookup.target

[Service]
Type=simple
ExecStart=${BIN_PATH} --config ${CONF_FILE}
UnsetEnvironment=REALM_CONF
Restart=on-failure
RestartSec=3
TimeoutStopSec=15
LimitNOFILE=1048576
UMask=0027

[Install]
WantedBy=multi-user.target
EOF
}

wait_service_active() {
  local attempt state
  for ((attempt = 0; attempt < 5; attempt++)); do
    state=$(systemctl is-active "$APP_NAME" 2>/dev/null) || true
    [[ $state == active ]] && return 0
    sleep 1
  done
  err 'Realm 服务启动后未保持运行。请查看 journalctl -u realm -n 50 --no-pager。'
  return 1
}

activate_service() {
  local count
  count=$(helper count "$CONF_FILE") || return 1
  systemctl daemon-reload || return 1
  systemctl enable "$APP_NAME" >/dev/null || return 1
  if [[ $count == 0 ]]; then
    systemctl stop "$APP_NAME" >/dev/null 2>&1 || true
    log '服务已设为开机启用，当前没有节点，等待添加首个节点后启动。'
    return 0
  fi
  systemctl reset-failed "$APP_NAME" >/dev/null 2>&1 || true
  systemctl restart "$APP_NAME" || return 1
  wait_service_active
}

acquire_lock() {
  mkdir -p /run/lock || return 1
  exec 9>"$LOCK_FILE"
  flock -n 9 || { err '另一个 realm_v7.sh 正在运行。'; return 1; }
}

install_or_upgrade() {
  local reset=$1 candidate count repaired=0
  system_check || return 1
  ensure_dependencies install || return 1
  acquire_lock || return 1
  check_managed_paths || return 1
  prepare_workspace install || return 1
  fetch_binary || return 1
  mkdir -p "$CONF_DIR" || return 1
  candidate=$TMP_DIR/config.toml
  if [[ $reset == yes ]]; then
    make_default_config "$candidate" || return 1
  elif [[ -f $CONF_FILE ]]; then
    cp -p -- "$CONF_FILE" "$candidate" || return 1
  else
    make_default_config "$candidate" || return 1
  fi
  if [[ $reset != yes && -f $CONF_FILE ]]; then
    repaired=$(helper normalize-listeners "$candidate") || return 1
    if [[ $repaired != 0 ]]; then
      warn "已将 $repaired 个无法在本机绑定的 IPv4 监听地址改为 0.0.0.0，并会先备份旧配置。"
    fi
  fi
  helper validate "$candidate" || return 1
  count=$(helper count "$candidate") || return 1
  write_service "$TMP_DIR/realm.service" || return 1

  if [[ $reset == yes || $repaired != 0 ]]; then
    backup_config || return 1
  fi
  atomic_copy "$STAGED_BIN" "$BIN_PATH" 0755 || { err '安装 Realm 二进制失败。'; return 1; }
  if [[ $reset == yes || $repaired != 0 || ! -f $CONF_FILE ]]; then
    atomic_copy "$candidate" "$CONF_FILE" 0600 || { err '写入 Realm 配置失败。'; return 1; }
  fi
  atomic_copy "$TMP_DIR/realm.service" "$SERVICE_FILE" 0644 || { err '写入 systemd 服务文件失败。'; return 1; }
  activate_service || return 1
  log "安装或升级完成：$(current_version)"
  if [[ $count == 0 ]]; then
    log '状态：等待添加转发节点。'
  fi
}

ensure_config() {
  system_check || return 1
  ensure_dependencies config || return 1
  check_managed_paths || return 1
  mkdir -p "$CONF_DIR" || return 1
  if [[ ! -e $CONF_FILE ]]; then
    prepare_workspace || return 1
    make_default_config "$TMP_DIR/config.toml" || return 1
    atomic_copy "$TMP_DIR/config.toml" "$CONF_FILE" 0600 || return 1
  fi
  helper validate "$CONF_FILE"
}

commit_config() {
  local candidate=$1 count backup= repaired=0
  repaired=$(helper normalize-listeners "$candidate") || return 1
  if [[ $repaired != 0 ]]; then
    warn "已将 $repaired 个无法在本机绑定的 IPv4 监听地址改为 0.0.0.0，并会先备份旧配置。"
  fi
  helper validate "$candidate" || return 1
  if [[ -f $CONF_FILE ]]; then
    backup="${CONF_FILE}.rollback.$$"
    cp -p -- "$CONF_FILE" "$backup" || return 1
  fi
  if ! atomic_copy "$candidate" "$CONF_FILE" 0600; then
    [[ -z $backup ]] || rm -f -- "$backup"
    return 1
  fi
  if [[ -x $BIN_PATH && -f $SERVICE_FILE ]]; then
    if ! activate_service; then
      if [[ -n $backup ]]; then
        atomic_copy "$backup" "$CONF_FILE" 0600 || err "旧配置恢复失败，请检查：$backup"
        rm -f -- "$backup"
      else
        rm -f -- "$CONF_FILE"
      fi
      systemctl daemon-reload >/dev/null 2>&1 || true
      systemctl restart "$APP_NAME" >/dev/null 2>&1 || true
      return 1
    fi
  else
    log '配置已保存，安装 Realm 后生效。'
  fi
  [[ -z $backup ]] || rm -f -- "$backup"
}

confirm() {
  local answer
  read -r -p "$1 (y/N): " answer || return 1
  [[ ${answer,,} == y || ${answer,,} == yes ]]
}

add_endpoint_interactive() {
  local listen remote protocol remark protocol_name candidate
  ensure_config || return 1
  prepare_workspace || return 1
  candidate=$TMP_DIR/config.toml
  while true; do
    read -r -p '监听端口或地址（只输入端口会监听 0.0.0.0，如 3569、0.0.0.0:3569、[::]:3569）: ' listen || return 1
    if listen=$(helper address listen "$listen") && helper bind-check "$listen"; then break; fi
  done
  while true; do
    read -r -p '后端地址（只输入端口表示 127.0.0.1:端口，也可输入 127.0.0.1:8080、example.com:443、[::1]:8080）: ' remote || return 1
    if remote=$(helper address remote "$remote"); then break; fi
  done
  while true; do
    read -r -p '协议 1) TCP  2) UDP  3) TCP+UDP（默认 1）: ' protocol || return 1
    case "${protocol:-1}" in
      1) protocol=tcp; protocol_name=TCP; break ;;
      2) protocol=udp; protocol_name=UDP; break ;;
      3) protocol=both; protocol_name='TCP+UDP'; break ;;
      *) warn '请选择 1、2 或 3。' ;;
    esac
  done
  read -r -p '备注（可留空）: ' remark || return 1
  helper add "$CONF_FILE" "$candidate" "$listen" "$remote" "$protocol" "$remark" || return 1
  commit_config "$candidate" || return 1
  log "已添加节点：$listen -> $remote（$protocol_name）"
}

delete_endpoints_interactive() {
  local count selection candidate
  ensure_config || return 1
  count=$(helper count "$CONF_FILE") || return 1
  [[ $count != 0 ]] || { log '当前没有可删除的节点。'; return 0; }
  helper list "$CONF_FILE" || return 1
  read -r -p '删除索引（支持逗号和区间，如 1,3,5-7）: ' selection || return 1
  prepare_workspace || return 1
  candidate=$TMP_DIR/config.toml
  helper delete "$CONF_FILE" "$candidate" "$selection" || return 1
  confirm "确认删除节点 $selection？" || { log '已取消。'; return 0; }
  commit_config "$candidate" || return 1
  log "已删除节点：$selection"
}

uninstall_realm() {
  local archive=${1:-no} destination
  system_check || return 1
  check_managed_paths || return 1
  if [[ -f $SERVICE_FILE ]]; then
    systemctl stop "$APP_NAME" || return 1
    systemctl disable "$APP_NAME" >/dev/null || return 1
    rm -f -- "$SERVICE_FILE" || return 1
    systemctl daemon-reload || return 1
    systemctl reset-failed "$APP_NAME" >/dev/null 2>&1 || true
  fi
  rm -f -- "$BIN_PATH" || return 1
  if [[ $archive == yes && -d $CONF_DIR ]]; then
    destination="${CONF_DIR}.bak.$(date +%Y%m%d-%H%M%S).$$"
    mv -- "$CONF_DIR" "$destination" || return 1
    log "配置目录已归档：$destination"
  else
    log "配置保留在：$CONF_DIR"
  fi
  log 'Realm 已卸载。'
}

show_status() {
  local active enabled count
  printf '二进制：%s\n版本：%s\n配置：%s\n' "$BIN_PATH" "$(current_version)" "$CONF_FILE"
  if [[ ! -f $SERVICE_FILE ]]; then
    printf '服务状态：未安装\n开机启动：未安装\n'
    log 'Realm 尚未安装。请在菜单中选择 1 或 2。'
  else
    active=$(systemctl is-active "$APP_NAME" 2>/dev/null) || active=${active:-inactive}
    enabled=$(systemctl is-enabled "$APP_NAME" 2>/dev/null) || enabled=${enabled:-unknown}
    printf '服务进程：%s\n开机启动：%s\n' "$active" "$enabled"
  fi
  if [[ -f $CONF_FILE ]]; then
    if count=$(helper count "$CONF_FILE"); then
      helper list "$CONF_FILE" || return 1
      if [[ $count == 0 && -f $SERVICE_FILE ]]; then
        if [[ $enabled == enabled || $enabled == enabled-runtime ]]; then
          log '等待添加转发节点。服务已设为开机启用，节点添加后会启动 Realm。'
        else
          log "等待添加转发节点。服务当前开机状态为 $enabled，添加节点后会启动 Realm。"
        fi
      fi
    else
      err '配置无法读取，请检查 TOML 格式和 python3-tomlkit。'
      return 1
    fi
  else
    log '尚无 Realm 配置。'
  fi
}

usage() {
  cat <<EOF
Realm 管理 v7（Debian 12/13 + systemd）
用法：bash $0 [选项]
  无参数             打开交互菜单
  --fresh-install    全新安装，备份旧配置并清空节点
  --install          安装或升级，保留当前配置和节点
  --status           查看版本、服务和节点
  --uninstall        卸载程序并保留配置
  --uninstall --purge 卸载程序并归档配置目录
  --help             显示帮助

环境变量：
  TMPDIR=/path/to/tmp  指定临时目录

网络：
  GitHub 请求先直连，单次最多等待 30 秒，失败后自动切换 gh-proxy.com
EOF
}

main_menu() {
  local option uninstall_option
  while true; do
    printf '\n%s\n' '==== Realm 管理 v7 ====' \
      '1) 全新安装并清空节点（备份旧配置）' \
      '2) 安装或升级并保留节点' \
      '3) 卸载' '4) 查看状态与节点' \
      '5) 添加转发节点（TCP / UDP / TCP+UDP）' \
      '6) 删除 / 批量删除转发节点' 'q) 退出'
    read -r -p '请选择：' option || return 0
    case "$option" in
      1)
        if confirm '将备份现有配置并创建空节点配置，继续吗？'; then
          install_or_upgrade yes || warn '全新安装未完成，请查看上方错误。'
        fi ;;
      2)
        install_or_upgrade no || warn '安装或升级未完成，请查看上方错误。' ;;
      3)
        read -r -p '卸载 1) 保留配置  2) 归档配置（默认 1）：' uninstall_option || return 0
        case "${uninstall_option:-1}" in
          1) acquire_lock && uninstall_realm no || warn '卸载未完成。' ;;
          2) acquire_lock && uninstall_realm yes || warn '卸载未完成。' ;;
          *) warn '选择无效，已取消。' ;;
        esac ;;
      4) show_status || warn '读取状态失败。' ;;
      5) acquire_lock && add_endpoint_interactive || warn '添加节点未完成。' ;;
      6) acquire_lock && delete_endpoints_interactive || warn '删除节点未完成。' ;;
      q|Q) return 0 ;;
      *) warn '选择无效。' ;;
    esac
    cleanup || true
    TMP_DIR=
    STAGE_DIR=
  done
}

main() {
  local mode=menu reset=no
  case "${1:-}" in
    '') [[ $# == 0 ]] || return 2 ;;
    --help|-h) [[ $# == 1 ]] || return 2; usage; return 0 ;;
    --status) [[ $# == 1 ]] || { err '--status 不接受其他参数。'; return 2; }; mode=status ;;
    --install) [[ $# == 1 ]] || { err '--install 不接受其他参数。'; return 2; }; mode=install ;;
    --fresh-install) [[ $# == 1 ]] || { err '--fresh-install 不接受其他参数。'; return 2; }; mode=install; reset=yes ;;
    --uninstall)
      [[ $# == 1 || ( $# == 2 && $2 == --purge ) ]] || { err '卸载参数无效。'; return 2; }
      mode=uninstall ;;
    *) err "未知选项：$1"; usage; return 2 ;;
  esac
  trap on_exit EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP
  if [[ $mode == status ]]; then
    show_status
    return
  fi
  [[ $EUID == 0 ]] || { err '请使用 root 运行此操作。'; return 1; }
  case "$mode" in
    menu) main_menu ;;
    install)
      install_or_upgrade "$reset" ;;
    uninstall)
      acquire_lock && uninstall_realm "$( [[ $# == 2 ]] && printf yes || printf no )" ;;
  esac
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi
