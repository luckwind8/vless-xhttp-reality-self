#!/usr/bin/env bash
# =============================================================================
#  vless-xhttp-reality-self 改装版安装器
#
#  上游：tao-t356/vless-xhttp-reality-self
#  本脚本 = 上游 bootstrap（下载 / SHA256 校验 / 原子事务安装，原样保留）
#          + 菜单退出后的自动加固层
#
#  自动加固内容（全部幂等，可反复执行）：
#    1) REALITY 伪装 SNI 换成大众站点   —— 抗主动探测，探测方看到真实站点证书
#    2) 订阅服务 HTTP Basic 认证        —— 防订阅地址泄漏导致全节点外泄
#    3) HY2 端口跳跃写入订阅            —— 抗单点封端口
#    4) SSH 密钥加固（可选，默认关闭）  —— 改端口 + 禁密码，带 5 分钟自动回滚
#
#  用法：
#    bash install.sh                 安装 + 交互菜单 + 自动加固
#    bash install.sh --harden-only   只对已装环境重放加固（不重新下载二进制）
#    bash install.sh --no-hardening  纯上游行为（只装二进制 + 进菜单）
#    bash install.sh --help
#
#  可用环境变量覆盖：
#    REALITY_SNI=www.microsoft.com    伪装目标站点，必须服务器可达且证书有效
#    SUB_AUTH=1                       订阅认证开关 1/0
#    SUB_AUTH_USER / SUB_AUTH_PASS    自定义订阅凭据（留空则自动生成并持久化）
#    HY2_HOP=1                        端口跳跃开关 1/0
#    SSH_HARDEN=0                     1=改端口+禁密码，必须同时提供 SSH_PUBKEY
#    SSH_PORT=22222                   加固后的 SSH 端口
#    SSH_PUBKEY="ssh-ed25519 AAAA..." 需要授权的公钥
# =============================================================================
set -Eeuo pipefail

APP_NAME="vless-xhttp-reality-self"
PUBLIC_REPO="${PUBLIC_REPO:-tao-t356/vless-xhttp-reality-self}"
RELEASE_REPO="${RELEASE_REPO:-tao-t356/vless-xhttp-reality-self}"
RELEASE_VERSION="${RELEASE_VERSION:-${VERSION:-latest}}"
ASSET_BASE_WAS_SET="${ASSET_BASE+x}"
ASSET_BASE="${ASSET_BASE:-https://raw.githubusercontent.com/${PUBLIC_REPO}/main/dist}"
INSTALL_DIR="${INSTALL_DIR:-/usr/local/bin}"
INSTALL_ROOT="${INSTALL_ROOT:-/usr/local/lib/${APP_NAME}}"
LOCK_FILE="${LOCK_FILE:-/run/lock/${APP_NAME}-bootstrap.lock}"
AUTH_HEADER_FILE=""
BOOTSTRAP_TMP=""
PENDING_INSTALL_DIR=""
INSTALL_TRANSACTION_ACTIVE=0
VERSION_CHANGE_KIND=""
VERSION_FINAL_DIR=""
VERSION_BACKUP_DIR=""
ENTRY_CURRENT_LINK=""
ENTRY_CURRENT_PENDING=""
ENTRY_CURRENT_BACKUP=""
ENTRY_CURRENT_HAD_OLD=0
ENTRY_CURRENT_CHANGED=0
ENTRY_NAMES=("$APP_NAME" "${APP_NAME}-egress-pool")
OBSOLETE_ENTRY_NAMES=("${APP_NAME}-install-ip" facker668)
ENTRY_HAD_OLD=()
ENTRY_CHANGED=()
ENTRY_PENDING=()
ENTRY_BACKUP=()

red() { printf '\033[0;31m%s\033[0m\n' "$*" >&2; }
green() { printf '\033[0;32m%s\033[0m\n' "$*"; }
yellow() { printf '\033[1;33m%s\033[0m\n' "$*"; }

cleanup_bootstrap() {
  local status=$? rollback_failed=0
  trap - EXIT INT TERM HUP
  set +e
  if [[ "${INSTALL_TRANSACTION_ACTIVE:-0}" == "1" ]]; then
    rollback_entrypoint_transaction || rollback_failed=1
    rollback_version_change || rollback_failed=1
  fi
  if [[ "$rollback_failed" == "0" ]]; then
    cleanup_entrypoint_artifacts
  else
    red "安装事务回滚不完整；事务备份文件已保留，请人工检查。"
    status=1
  fi
  if [[ -n "${PENDING_INSTALL_DIR:-}" ]]; then
    rm -rf -- "$PENDING_INSTALL_DIR"
    PENDING_INSTALL_DIR=""
  fi
  if [[ -n "${BOOTSTRAP_TMP:-}" ]]; then
    rm -rf -- "$BOOTSTRAP_TMP"
    BOOTSTRAP_TMP=""
  fi
  exit "$status"
}

require_root() {
  if [[ "$(id -u)" != "0" ]]; then
    red "请以 root 运行：sudo bash install.sh"
    exit 1
  fi
}

detect_arch() {
  local machine
  machine="$(uname -m)"
  case "$machine" in
    x86_64|amd64) printf 'amd64' ;;
    aarch64|arm64|armv7l|armv7)
      red "公开二进制资产当前仅支持 linux/amd64；检测到架构: ${machine}"
      exit 1
      ;;
    *) red "暂不支持当前 CPU 架构: ${machine}"; exit 1 ;;
  esac
}

asset_url() {
  local asset="$1"
  if [[ "$RELEASE_VERSION" == "latest" ]]; then
    if [[ -n "$ASSET_BASE_WAS_SET" || "$RELEASE_REPO" == "$PUBLIC_REPO" ]]; then
      printf '%s/%s' "${ASSET_BASE%/}" "$asset"
    else
      printf 'https://github.com/%s/releases/latest/download/%s' "$RELEASE_REPO" "$asset"
    fi
  else
    printf 'https://github.com/%s/releases/download/%s/%s' "$RELEASE_REPO" "$RELEASE_VERSION" "$asset"
  fi
}

validate_release_inputs() {
  if [[ ! "$PUBLIC_REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
    red "PUBLIC_REPO 格式错误，应为 owner/repo: ${PUBLIC_REPO}"
    exit 1
  fi
  if [[ ! "$RELEASE_REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
    red "RELEASE_REPO 格式错误，应为 owner/repo: ${RELEASE_REPO}"
    exit 1
  fi
  if [[ "$RELEASE_VERSION" != "latest" && ! "$RELEASE_VERSION" =~ ^[A-Za-z0-9._-]+$ ]]; then
    red "VERSION / RELEASE_VERSION 格式错误: ${RELEASE_VERSION}"
    exit 1
  fi
  if [[ "$RELEASE_VERSION" != "latest" && "$RELEASE_REPO" == "$PUBLIC_REPO" ]]; then
    red "默认公开仓库只从 main/dist 发布资产，不创建 GitHub Release。"
    red "固定版本安装必须显式指定另一个实际发布 Release 资产的 RELEASE_REPO。"
    exit 1
  fi
  if [[ ! "$ASSET_BASE" =~ ^https:// ]]; then
    red "ASSET_BASE 必须使用 HTTPS: ${ASSET_BASE}"
    exit 1
  fi
  [[ "$INSTALL_DIR" == /* && "$INSTALL_ROOT" == /* ]] || {
    red "INSTALL_DIR 与 INSTALL_ROOT 必须是绝对路径。"
    exit 1
  }
}

curl_download() {
  local url="$1" output="$2" effective_url="$1" cache_buster
  local headers=()
  if [[ -n "$AUTH_HEADER_FILE" && ( "$url" == https://github.com/* \
    || "$url" == https://api.github.com/* || "$url" == https://raw.githubusercontent.com/* ) ]]; then
    [[ -r "$AUTH_HEADER_FILE" ]] || { red "GitHub 认证 header 文件不可读"; return 1; }
    headers=(-H "@${AUTH_HEADER_FILE}")
  fi
  if [[ "$RELEASE_VERSION" == "latest" && "$url" == https://raw.githubusercontent.com/* ]]; then
    cache_buster="$(date +%s 2>/dev/null || printf '%s' "$$")-$$-${RANDOM:-0}"
    if [[ "$effective_url" == *\?* ]]; then
      effective_url="${effective_url}&vxrs_cache=${cache_buster}"
    else
      effective_url="${effective_url}?vxrs_cache=${cache_buster}"
    fi
  fi
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --connect-timeout 15 --retry 3 --retry-delay 2 --max-filesize 268435456 \
    "${headers[@]}" "$effective_url" -o "$output" || return $?
}

validate_archive_members() {
  local archive="$1" member mode size
  local names_file verbose_file required total_size=0
  local -a required_members=(
    bin/
    VERSION
    "bin/${APP_NAME}"
    "bin/${APP_NAME}-egress-pool"
  )
  local -A seen=()

  names_file="$(mktemp)"
  verbose_file="$(mktemp)"
  if ! tar -tzf "$archive" > "$names_file" \
    || ! LC_ALL=C tar -tvzf "$archive" > "$verbose_file"; then
    rm -f "$names_file" "$verbose_file"
    red "发布包不是有效的 gzip tar 归档"
    return 1
  fi

  while IFS= read -r member; do
    case "$member" in
      bin/|VERSION|LICENSE|"bin/${APP_NAME}"|"bin/${APP_NAME}-egress-pool")
        ;;
      *)
        red "发布包包含未授权路径: ${member}"
        rm -f "$names_file" "$verbose_file"
        return 1
        ;;
    esac
    if [[ -n "${seen[$member]+present}" ]]; then
      rm -f "$names_file" "$verbose_file"
      red "发布包包含重复路径: ${member}"
      return 1
    fi
    seen["$member"]=1
  done < "$names_file"

  for required in "${required_members[@]}"; do
    if [[ -z "${seen[$required]+present}" ]]; then
      rm -f "$names_file" "$verbose_file"
      red "发布包缺少必要路径: ${required}"
      return 1
    fi
  done

  while read -r mode _owner size _date _time member _rest; do
    case "$member" in
      bin/)
        [[ "$mode" == d* ]] || {
          rm -f "$names_file" "$verbose_file"
          red "发布包中的 bin/ 不是目录"
          return 1
        }
        ;;
      VERSION|LICENSE|"bin/${APP_NAME}"|"bin/${APP_NAME}-egress-pool")
        [[ "$mode" == -* && "$size" =~ ^[0-9]+$ ]] || {
          rm -f "$names_file" "$verbose_file"
          red "发布包包含非常规文件: ${member}"
          return 1
        }
        total_size=$((total_size + size))
        (( total_size <= 536870912 )) || {
          rm -f "$names_file" "$verbose_file"
          red "发布包解压后文件总量超过 512 MiB 限制"
          return 1
        }
        ;;
      *)
        rm -f "$names_file" "$verbose_file"
        red "无法验证发布包成员类型: ${member:-unknown}"
        return 1
        ;;
    esac
  done < "$verbose_file"

  rm -f "$names_file" "$verbose_file"
}

version_dir_matches() {
  local installed="$1" expected="$2" check_archive="${3:-1}" entry relative name
  [[ -d "$installed" && ! -L "$installed" ]] || return 1
  [[ -d "${installed}/bin" && ! -L "${installed}/bin" ]] || return 1

  for name in "${ENTRY_NAMES[@]}"; do
    [[ -f "${installed}/bin/${name}" && ! -L "${installed}/bin/${name}" \
      && -x "${installed}/bin/${name}" ]] || return 1
    cmp -s -- "${installed}/bin/${name}" "${expected}/bin/${name}" || return 1
  done
  [[ -f "${installed}/VERSION" && ! -L "${installed}/VERSION" ]] || return 1
  cmp -s -- "${installed}/VERSION" "${expected}/VERSION" || return 1
  if [[ "$check_archive" == "1" ]]; then
    [[ -f "${installed}/.archive-sha256" && ! -L "${installed}/.archive-sha256" ]] || return 1
    cmp -s -- "${installed}/.archive-sha256" "${expected}/.archive-sha256" || return 1
  fi
  if [[ -f "${expected}/LICENSE" ]]; then
    [[ -f "${installed}/LICENSE" && ! -L "${installed}/LICENSE" ]] || return 1
    cmp -s -- "${installed}/LICENSE" "${expected}/LICENSE" || return 1
  elif [[ -e "${installed}/LICENSE" || -L "${installed}/LICENSE" ]]; then
    return 1
  fi

  while IFS= read -r -d '' entry; do
    relative="${entry#${installed}/}"
    case "$relative" in
      bin)
        [[ -d "$entry" && ! -L "$entry" ]] || return 1
        ;;
      VERSION|LICENSE|.archive-sha256|"bin/${APP_NAME}"|"bin/${APP_NAME}-egress-pool")
        [[ -f "$entry" && ! -L "$entry" ]] || return 1
        ;;
      *)
        return 1
        ;;
    esac
  done < <(find "$installed" -mindepth 1 -print0)
}

cleanup_entrypoint_artifacts() {
  local index path
  [[ -z "${ENTRY_CURRENT_PENDING:-}" ]] || rm -f -- "$ENTRY_CURRENT_PENDING"
  if [[ -n "${ENTRY_CURRENT_BACKUP:-}" && ( -e "$ENTRY_CURRENT_BACKUP" || -L "$ENTRY_CURRENT_BACKUP" ) ]]; then
    rm -f -- "$ENTRY_CURRENT_BACKUP"
  fi
  for index in "${!ENTRY_NAMES[@]}"; do
    path="${ENTRY_PENDING[$index]:-}"
    [[ -z "$path" ]] || rm -f -- "$path"
    path="${ENTRY_BACKUP[$index]:-}"
    if [[ -n "$path" && ( -e "$path" || -L "$path" ) ]]; then
      rm -f -- "$path"
    fi
  done
}

prepare_entrypoint_transaction() {
  local final_dir="$1" index name dest pending backup
  ENTRY_CURRENT_LINK="${INSTALL_ROOT}/current"
  ENTRY_CURRENT_PENDING="${INSTALL_ROOT}/.current.new.$$"
  ENTRY_CURRENT_BACKUP="${INSTALL_ROOT}/.current.old.$$"
  ENTRY_CURRENT_HAD_OLD=0
  ENTRY_CURRENT_CHANGED=0
  ENTRY_HAD_OLD=()
  ENTRY_CHANGED=()
  ENTRY_PENDING=()
  ENTRY_BACKUP=()

  if [[ -e "$ENTRY_CURRENT_LINK" && ! -L "$ENTRY_CURRENT_LINK" ]]; then
    red "拒绝替换非符号链接路径: ${ENTRY_CURRENT_LINK}"
    return 1
  fi
  if [[ -L "$ENTRY_CURRENT_LINK" && ! -d "${ENTRY_CURRENT_LINK}/bin" ]]; then
    red "当前版本链接无效: ${ENTRY_CURRENT_LINK}"
    return 1
  fi
  if [[ -e "$ENTRY_CURRENT_PENDING" || -L "$ENTRY_CURRENT_PENDING" \
    || -e "$ENTRY_CURRENT_BACKUP" || -L "$ENTRY_CURRENT_BACKUP" ]]; then
    red "发现冲突的 current 事务文件。"
    return 1
  fi

  for index in "${!ENTRY_NAMES[@]}"; do
    name="${ENTRY_NAMES[$index]}"
    dest="${INSTALL_DIR}/${name}"
    pending="${INSTALL_DIR}/.${name}.new.$$"
    backup="${INSTALL_DIR}/.${name}.old.$$"
    ENTRY_PENDING[$index]="$pending"
    ENTRY_BACKUP[$index]="$backup"
    ENTRY_HAD_OLD[$index]=0
    ENTRY_CHANGED[$index]=0
    if [[ -d "$dest" && ! -L "$dest" ]]; then
      red "拒绝替换目录: ${dest}"
      cleanup_entrypoint_artifacts
      return 1
    fi
    if [[ -e "$pending" || -L "$pending" || -e "$backup" || -L "$backup" ]]; then
      red "发现冲突的安装事务文件: ${pending} / ${backup}"
      cleanup_entrypoint_artifacts
      return 1
    fi
  done

  if ! ln -s "$final_dir" "$ENTRY_CURRENT_PENDING"; then
    cleanup_entrypoint_artifacts
    return 1
  fi
  if [[ -L "$ENTRY_CURRENT_LINK" ]]; then
    if ! cp -a -- "$ENTRY_CURRENT_LINK" "$ENTRY_CURRENT_BACKUP"; then
      cleanup_entrypoint_artifacts
      return 1
    fi
    ENTRY_CURRENT_HAD_OLD=1
  fi

  for index in "${!ENTRY_NAMES[@]}"; do
    name="${ENTRY_NAMES[$index]}"
    dest="${INSTALL_DIR}/${name}"
    pending="${ENTRY_PENDING[$index]}"
    backup="${ENTRY_BACKUP[$index]}"
    if ! ln -s "${INSTALL_ROOT}/current/bin/${name}" "$pending"; then
      cleanup_entrypoint_artifacts
      return 1
    fi
    if [[ -e "$dest" || -L "$dest" ]]; then
      if ! cp -a -- "$dest" "$backup"; then
        cleanup_entrypoint_artifacts
        return 1
      fi
      ENTRY_HAD_OLD[$index]=1
    fi
  done
}

apply_entrypoint_transaction() {
  local index name dest
  if ! mv -Tf -- "$ENTRY_CURRENT_PENDING" "$ENTRY_CURRENT_LINK"; then
    return 1
  fi
  ENTRY_CURRENT_CHANGED=1
  for index in "${!ENTRY_NAMES[@]}"; do
    name="${ENTRY_NAMES[$index]}"
    dest="${INSTALL_DIR}/${name}"
    if ! mv -Tf -- "${ENTRY_PENDING[$index]}" "$dest"; then
      return 1
    fi
    ENTRY_CHANGED[$index]=1
  done
}

rollback_entrypoint_transaction() {
  local index name dest failed=0
  for ((index = ${#ENTRY_NAMES[@]} - 1; index >= 0; index--)); do
    if [[ "${ENTRY_CHANGED[$index]:-0}" == "1" \
      || ( -n "${ENTRY_PENDING[$index]:-}" \
        && ! -e "${ENTRY_PENDING[$index]}" && ! -L "${ENTRY_PENDING[$index]}" ) ]]; then
      name="${ENTRY_NAMES[$index]}"
      dest="${INSTALL_DIR}/${name}"
      rm -f -- "$dest" || failed=1
      if [[ "${ENTRY_HAD_OLD[$index]:-0}" == "1" ]]; then
        mv -Tf -- "${ENTRY_BACKUP[$index]}" "$dest" || failed=1
      fi
    fi
  done
  if [[ "${ENTRY_CURRENT_CHANGED:-0}" == "1" \
    || ( -n "${ENTRY_CURRENT_PENDING:-}" \
      && ! -e "$ENTRY_CURRENT_PENDING" && ! -L "$ENTRY_CURRENT_PENDING" ) ]]; then
    rm -f -- "$ENTRY_CURRENT_LINK" || failed=1
    if [[ "${ENTRY_CURRENT_HAD_OLD:-0}" == "1" ]]; then
      mv -Tf -- "$ENTRY_CURRENT_BACKUP" "$ENTRY_CURRENT_LINK" || failed=1
    fi
  fi
  (( failed == 0 ))
}

rollback_version_change() {
  local failed=0
  case "${VERSION_CHANGE_KIND:-}" in
    created)
      if [[ -z "${PENDING_INSTALL_DIR:-}" \
        || ( ! -e "$PENDING_INSTALL_DIR" && ! -L "$PENDING_INSTALL_DIR" ) ]]; then
        [[ ! -e "$VERSION_FINAL_DIR" && ! -L "$VERSION_FINAL_DIR" ]] \
          || rm -rf -- "$VERSION_FINAL_DIR" || failed=1
      fi
      ;;
    repaired)
      if [[ -e "$VERSION_BACKUP_DIR" || -L "$VERSION_BACKUP_DIR" ]]; then
        [[ ! -e "$VERSION_FINAL_DIR" && ! -L "$VERSION_FINAL_DIR" ]] \
          || rm -rf -- "$VERSION_FINAL_DIR" || failed=1
        mv -Tf -- "$VERSION_BACKUP_DIR" "$VERSION_FINAL_DIR" || failed=1
      fi
      ;;
  esac
  (( failed == 0 ))
}

main() {
  require_root
  validate_release_inputs

  local arch asset tmp archive checksum_url checksum_file expected actual requested_version
  local version final_dir new_dir tool_name github_token version_action version_backup
  local obsolete_path obsolete_target
  arch="$(detect_arch)"
  asset="${APP_NAME}_linux_${arch}.tar.gz"
  tmp="$(mktemp -d)"
  BOOTSTRAP_TMP="$tmp"
  trap cleanup_bootstrap EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP
  github_token="${GITHUB_TOKEN:-${GH_TOKEN:-}}"
  if [[ -n "$github_token" ]]; then
    if [[ "$github_token" == *$'\n'* || "$github_token" == *$'\r'* ]]; then
      red "GitHub Token 包含非法换行符"
      exit 1
    fi
    AUTH_HEADER_FILE="${tmp}/github.header"
    (umask 077; printf 'Authorization: Bearer %s\n' "$github_token" > "$AUTH_HEADER_FILE")
  fi
  github_token=""
  unset GITHUB_TOKEN GH_TOKEN TOKEN
  archive="${tmp}/${asset}"
  checksum_file="${archive}.sha256"

  command -v flock >/dev/null 2>&1 || { red "缺少 flock（util-linux）"; exit 1; }
  command -v cmp >/dev/null 2>&1 || { red "缺少 cmp（diffutils）"; exit 1; }
  mkdir -p "$(dirname "$LOCK_FILE")"
  exec 198>"$LOCK_FILE"
  flock -n 198 || { red "另一个安装/更新任务正在运行。"; exit 1; }

  yellow "正在下载 ${APP_NAME} 二进制包: ${RELEASE_VERSION} linux/${arch}"
  curl_download "$(asset_url "$asset")" "$archive"

  checksum_url="$(asset_url "${asset}.sha256")"
  curl_download "$checksum_url" "$checksum_file"
  read -r expected _ < "$checksum_file"
  expected="${expected,,}"
  [[ "$expected" =~ ^[0-9a-f]{64}$ ]] || { red "校验文件格式无效"; exit 1; }
  actual="$(sha256sum "$archive" | awk '{print tolower($1)}')"
  [[ "$actual" == "$expected" ]] || { red "发布包 SHA256 校验失败"; exit 1; }

  validate_archive_members "$archive"
  tar -xzf "$archive" --no-same-owner --no-same-permissions -C "$tmp"
  for tool_name in "${ENTRY_NAMES[@]}"; do
    [[ -f "${tmp}/bin/${tool_name}" && ! -L "${tmp}/bin/${tool_name}" ]] || {
      red "发布包缺少普通文件 bin/${tool_name}"
      exit 1
    }
    chmod 0755 "${tmp}/bin/${tool_name}"
  done
  version="$(tr -d '\r\n' < "${tmp}/VERSION")"
  [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+([._-][A-Za-z0-9.-]+)?$ ]] || {
    red "发布包 VERSION 无效: ${version}"
    exit 1
  }
  if [[ "$RELEASE_VERSION" != "latest" ]]; then
    requested_version="${RELEASE_VERSION#v}"
    [[ "$requested_version" == "$version" ]] || {
      red "请求版本 ${RELEASE_VERSION} 与发布包 VERSION ${version} 不一致"
      exit 1
    }
  fi

  install -d -m 0755 "$INSTALL_DIR" "$INSTALL_ROOT"
  new_dir="${INSTALL_ROOT}/.${version}.new.$$"
  final_dir="${INSTALL_ROOT}/${version}"
  [[ ! -e "$new_dir" && ! -L "$new_dir" ]] || { red "安装暂存目录已存在: ${new_dir}"; exit 1; }
  PENDING_INSTALL_DIR="$new_dir"
  install -d -m 0755 "${new_dir}/bin"
  for tool_name in "${ENTRY_NAMES[@]}"; do
    install -m 0755 "${tmp}/bin/${tool_name}" "${new_dir}/bin/${tool_name}"
  done
  install -m 0644 "${tmp}/VERSION" "${new_dir}/VERSION"
  [[ ! -f "${tmp}/LICENSE" ]] || install -m 0644 "${tmp}/LICENSE" "${new_dir}/LICENSE"
  printf '%s\n' "$actual" > "${new_dir}/.archive-sha256"
  chmod 0644 "${new_dir}/.archive-sha256"

  version_action=create
  version_backup="${INSTALL_ROOT}/.${version}.old.$$"
  if [[ -e "$final_dir" || -L "$final_dir" ]]; then
    if [[ ! -d "$final_dir" || -L "$final_dir" ]]; then
      red "版本目录 ${final_dir} 已存在但内容标识不同；拒绝覆盖不可变版本，请发布新版本号。"
      exit 1
    fi
    if [[ ! -e "${final_dir}/.archive-sha256" ]]; then
      if version_dir_matches "$final_dir" "$new_dir" 0; then
        version_action=repair
        yellow "检测到 ${final_dir} 是旧版无发布指纹目录，将补齐已验证发布包。"
      else
        red "版本目录 ${final_dir} 缺少发布指纹且内容不匹配；请发布新版本号。"
        exit 1
      fi
    elif [[ ! -f "${final_dir}/.archive-sha256" || -L "${final_dir}/.archive-sha256" \
      || "$(tr -d '\r\n' < "${final_dir}/.archive-sha256")" != "$actual" ]]; then
      red "版本目录 ${final_dir} 已存在但内容标识不同；拒绝覆盖不可变版本，请发布新版本号。"
      exit 1
    elif version_dir_matches "$final_dir" "$new_dir"; then
      version_action=matched
    else
      [[ ! -e "$version_backup" && ! -L "$version_backup" ]] \
        || { red "版本修复备份目录已存在: ${version_backup}"; exit 1; }
      version_action=repair
      yellow "检测到 ${final_dir} 内容损坏或不完整，将使用已验证发布包修复。"
    fi
  fi

  if [[ "$version_action" == "matched" ]]; then
    rm -rf -- "$new_dir"
    PENDING_INSTALL_DIR=""
  fi

  if ! prepare_entrypoint_transaction "$final_dir"; then
    red "无法准备命令入口切换事务。"
    exit 1
  fi

  INSTALL_TRANSACTION_ACTIVE=1
  VERSION_FINAL_DIR="$final_dir"
  case "$version_action" in
    create)
      VERSION_CHANGE_KIND=created
      if ! mv -Tf -- "$new_dir" "$final_dir"; then
        red "无法安装版本目录: ${final_dir}"
        exit 1
      fi
      PENDING_INSTALL_DIR=""
      ;;
    repair)
      VERSION_CHANGE_KIND=repaired
      VERSION_BACKUP_DIR="$version_backup"
      if ! mv -Tf -- "$final_dir" "$version_backup"; then
        red "无法创建版本修复备份: ${version_backup}"
        exit 1
      fi
      if ! mv -Tf -- "$new_dir" "$final_dir"; then
        red "无法安装修复后的版本目录: ${final_dir}"
        exit 1
      fi
      PENDING_INSTALL_DIR=""
      ;;
    matched)
      VERSION_CHANGE_KIND=""
      ;;
  esac

  if ! apply_entrypoint_transaction; then
    red "命令入口或 current 切换失败，将恢复安装前状态。"
    exit 1
  fi

  INSTALL_TRANSACTION_ACTIVE=0
  if [[ -n "$VERSION_BACKUP_DIR" && -d "$VERSION_BACKUP_DIR" ]]; then
    rm -rf -- "$VERSION_BACKUP_DIR" || yellow "无法删除版本修复备份: ${VERSION_BACKUP_DIR}"
  fi
  cleanup_entrypoint_artifacts
  for tool_name in "${OBSOLETE_ENTRY_NAMES[@]}"; do
    obsolete_path="${INSTALL_DIR}/${tool_name}"
    if [[ -L "$obsolete_path" ]]; then
      obsolete_target="$(readlink -- "$obsolete_path" 2>/dev/null || true)"
      case "$obsolete_target" in
        "${INSTALL_ROOT}"/*) rm -f -- "$obsolete_path" ;;
      esac
    fi
  done
  VERSION_CHANGE_KIND=""
  VERSION_FINAL_DIR=""
  VERSION_BACKUP_DIR=""

  rm -rf -- "$tmp"
  BOOTSTRAP_TMP=""
  trap - EXIT INT TERM HUP
  unset GITHUB_TOKEN GH_TOKEN TOKEN
  green "安装完成：${INSTALL_DIR}/${APP_NAME}"
  echo
  if [[ "$HARDEN" == "1" ]]; then
    yellow "接下来进入安装菜单：选好协议、等安装跑完后退出菜单，脚本会自动执行加固。"
    echo
  fi
  env -u GITHUB_TOKEN -u GH_TOKEN -u TOKEN RELEASE_REPO="$RELEASE_REPO" VXR_RELEASE_VERSION="$RELEASE_VERSION" "${INSTALL_DIR}/${APP_NAME}" menu || true
  if [[ "$HARDEN" == "1" ]]; then
    echo
    apply_hardening
  fi
}

# ===========================================================================
#  加固层（改装部分）
#  设计原则：
#   - 每一步都幂等，重复执行不产生副作用
#   - 改任何配置前先备份到 /root/vxrs-custom-backup-<时间戳>/
#   - 每步改完立刻自检，失败自动回滚该步，不影响其他步骤
#   - 无法验证的改动宁可不做（例如目标伪装站不可达时保持原 SNI）
# ===========================================================================
CUSTOM_MODE="install"
HARDEN="${HARDEN:-1}"
REALITY_SNI="${REALITY_SNI:-www.microsoft.com}"
SUB_AUTH="${SUB_AUTH:-1}"
SUB_AUTH_USER="${SUB_AUTH_USER:-}"
SUB_AUTH_PASS="${SUB_AUTH_PASS:-}"
HY2_HOP="${HY2_HOP:-1}"
SSH_HARDEN="${SSH_HARDEN:-0}"
SSH_PORT="${SSH_PORT:-22222}"
SSH_PUBKEY="${SSH_PUBKEY:-}"
# 本脚本自身的在线地址，供 /usr/local/sbin/vxrs-custom-harden 回退取用
SELF_URL="${SELF_URL:-https://raw.githubusercontent.com/luckwind8/vless-xhttp-reality-self/main/install.sh}"

APP_ETC="/etc/vless-xhttp-reality-self"
SUB_DIR="${APP_ETC}/subscription"
SUB_PY="/usr/local/bin/${APP_NAME}-subscription-server.py"
SUB_UNIT="/etc/systemd/system/${APP_NAME}-subscription.service"
AUTH_ENV="${APP_ETC}/custom-auth.env"
SINGBOX_CFG="/etc/sing-box/config.json"
INSTALL_ENV="${APP_ETC}/install.env"
REALITY_TAG="vless-tcp-reality-in"
HARDEN_BACKUP_DIR=""
SUB_USER=""
SUB_PASS=""

hlog()  { printf '\033[0;36m[加固]\033[0m %s\n' "$*"; }
hok()   { printf '\033[0;32m[ OK ]\033[0m %s\n' "$*"; }
hskip() { printf '\033[1;33m[跳过]\033[0m %s\n' "$*"; }
hbad()  { printf '\033[0;31m[失败]\033[0m %s\n' "$*"; }

usage() {
  sed -n '2,30p' "${BASH_SOURCE[0]:-/dev/null}" 2>/dev/null | sed 's/^# \{0,1\}//'
}

env_get() {
  local key="$1" val=""
  [[ -f "$INSTALL_ENV" ]] || return 1
  val="$(sed -n "s/^${key}=//p" "$INSTALL_ENV" 2>/dev/null | head -1)"
  case "$val" in
    \'*\') val="${val#\'}"; val="${val%\'}" ;;
  esac
  printf '%s' "$val"
}

set_env_kv() {
  local file="$1" key="$2" val="$3"
  [[ -f "$file" ]] || return 0
  if grep -q "^${key}=" "$file"; then
    awk -v k="$key" -v v="'${val}'" '$1==k{print k"="v; next}{print}' FS='=' OFS='=' "$file" > "${file}.tmp" \
      && mv -f "${file}.tmp" "$file"
  else
    printf "%s='%s'\n" "$key" "$val" >> "$file"
  fi
}

gen_tok() {
  local n="${1:-8}"
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex "$n" | cut -c1-$((n * 2))
  elif [[ -r /dev/urandom ]]; then
    od -An -tx1 -N "$n" /dev/urandom | tr -d ' \n'
  else
    printf '%s%s' "$(date +%s)" "$$"
  fi
}

backup_one() {
  local f="$1" dest
  [[ -e "$f" ]] || return 0
  dest="${HARDEN_BACKUP_DIR}/$(printf '%s' "${f#/}" | tr '/' '_')"
  cp -a "$f" "$dest" 2>/dev/null || true
}

# 伪装目标站可用性预检：服务器必须能直连并校验通过，否则 REALITY 会握手失败
check_tls_target() {
  local host="$1" out
  command -v openssl >/dev/null 2>&1 || return 0
  if command -v timeout >/dev/null 2>&1; then
    out="$(timeout 12 openssl s_client -connect "${host}:443" -servername "$host" </dev/null 2>/dev/null || true)"
  else
    out="$(openssl s_client -connect "${host}:443" -servername "$host" </dev/null 2>/dev/null || true)"
  fi
  printf '%s' "$out" | grep -q "Verify return code: 0"
}

# ---------------------------------------------------------------------------
# 1) REALITY 伪装 SNI 换大众站点
# ---------------------------------------------------------------------------
harden_reality_sni() {
  local cur new="$REALITY_SNI"
  if ! command -v jq >/dev/null 2>&1; then
    hskip "缺少 jq，跳过 REALITY 加固"
    return 0
  fi
  cur="$(jq -r --arg t "$REALITY_TAG" '.inbounds[]|select(.tag==$t)|.tls.server_name // empty' "$SINGBOX_CFG" 2>/dev/null || true)"
  if [[ -z "$cur" ]]; then
    hskip "未找到 ${REALITY_TAG} 入站（未装 VLESS-REALITY），跳过"
    return 0
  fi
  if [[ "$cur" == "$new" ]]; then
    hok "REALITY 伪装站已是 ${new}"
    return 0
  fi
  if ! check_tls_target "$new"; then
    hskip "服务器无法通过 ${new}:443 的证书校验，为免打断现有连接，保持 ${cur} 不变"
    hskip "可换目标站重试：REALITY_SNI=www.apple.com bash install.sh --harden-only"
    return 0
  fi

  hlog "REALITY 伪装站：${cur} -> ${new}"
  if ! jq --arg t "$REALITY_TAG" --arg s "$new" \
    '(.inbounds[]|select(.tag==$t)) |= (.tls.server_name=$s | .tls.reality.handshake.server=$s | .tls.reality.handshake.server_port=443)' \
    "$SINGBOX_CFG" > "${SINGBOX_CFG}.tmp" 2>/dev/null; then
    hbad "改写 sing-box 配置失败，已放弃"
    rm -f "${SINGBOX_CFG}.tmp"
    return 0
  fi
  if ! sing-box check -c "${SINGBOX_CFG}.tmp" >/dev/null 2>&1; then
    hbad "新配置校验不通过，已放弃（原配置未改动）"
    rm -f "${SINGBOX_CFG}.tmp"
    return 0
  fi
  mv -f "${SINGBOX_CFG}.tmp" "$SINGBOX_CFG"
  chmod 600 "$SINGBOX_CFG" 2>/dev/null || true

  # install.env 同步，防止菜单重装/重置时被覆盖回旧值
  set_env_kv "$INSTALL_ENV" VLESS_SNI "$new"
  set_env_kv "$INSTALL_ENV" VLESS_HANDSHAKE_SERVER "$new"
  set_env_kv "$INSTALL_ENV" VLESS_HANDSHAKE_PORT "443"

  # 订阅与分享文件同步（用 python 做字面替换，避开 sed 替换串里 & 的坑）
  if command -v python3 >/dev/null 2>&1; then
    cat > "${HARDEN_BACKUP_DIR}/patch-sni.py" <<'PYEOF'
import base64, os, re, sys

old, new = sys.argv[1], sys.argv[2]
sub = "/etc/vless-xhttp-reality-self/subscription"
touched = []

def patch_reality_lines(path):
    if not os.path.isfile(path):
        return
    try:
        text = open(path, encoding="utf-8").read()
    except OSError:
        return
    lines = text.splitlines()
    hit = False
    for i, ln in enumerate(lines):
        if "security=reality" in ln and ("sni=" + old) in ln:
            lines[i] = ln.replace("sni=" + old, "sni=" + new)
            hit = True
    if hit:
        open(path, "w", encoding="utf-8").write("\n".join(lines) + "\n")
        touched.append(path)

for p in (
    sub + "/raw.txt",
    "/root/vless-xhttp-reality-self-all-subscription-raw.txt",
    "/root/vless-xhttp-reality-self-subscription-raw.txt",
    "/root/vless-xhttp-reality-self-hy2-subscription-raw.txt",
    "/root/vless-xhttp-reality-self-share.txt",
):
    patch_reality_lines(p)

raw = sub + "/raw.txt"
if os.path.isfile(raw):
    b = base64.b64encode(open(raw, "rb").read()).decode()
    open(sub + "/base64.txt", "w", encoding="utf-8").write(b)
    for p in (
        "/root/vless-xhttp-reality-self-all-subscription-base64.txt",
        "/root/vless-xhttp-reality-self-subscription-base64.txt",
    ):
        try:
            open(p, "w", encoding="utf-8").write(b)
        except OSError:
            pass

# clash.yaml：只改含 reality-opts 的那个 proxy 块的 servername，别碰 hy2/argo
clash = sub + "/clash.yaml"
if os.path.isfile(clash):
    lines = open(clash, encoding="utf-8").read().splitlines()
    starts = [i for i, l in enumerate(lines) if re.match(r"^  - name:", l)]
    starts.append(len(lines))
    hit = False
    for a, b in zip(starts, starts[1:]):
        if not any("reality-opts:" in x for x in lines[a:b]):
            continue
        for i in range(a, b):
            if re.match(r"^\s+servername:", lines[i]):
                indent = lines[i][: len(lines[i]) - len(lines[i].lstrip())]
                want = indent + 'servername: "' + new + '"'
                if lines[i] != want:
                    lines[i] = want
                    hit = True
    if hit:
        open(clash, "w", encoding="utf-8").write("\n".join(lines) + "\n")
        touched.append(clash)

print("TOUCHED:" + (",".join(touched) if touched else "none"))
PYEOF
    python3 "${HARDEN_BACKUP_DIR}/patch-sni.py" "$cur" "$new" 2>/dev/null || hskip "订阅文件同步失败（不影响服务端加固）"
  else
    hskip "缺少 python3，订阅文件未同步，需手动改客户端 SNI"
  fi

  # 重启并验证
  systemctl restart sing-box 2>/dev/null || true
  sleep 2
  if [[ "$(systemctl is-active sing-box 2>/dev/null || true)" != "active" ]]; then
    hbad "sing-box 重启后未运行，回滚配置"
    cp -a "${HARDEN_BACKUP_DIR}/$(printf '%s' "${SINGBOX_CFG#/}" | tr '/' '_')" "$SINGBOX_CFG" 2>/dev/null || true
    systemctl restart sing-box 2>/dev/null || true
    return 0
  fi
  hok "REALITY 伪装站已切换为 ${new}，sing-box 运行正常"
  hskip "已连接的 REALITY 客户端需要把 SNI 改成 ${new}（其余参数不变）"
}

# ---------------------------------------------------------------------------
# 2) 订阅服务 HTTP Basic 认证
# ---------------------------------------------------------------------------
harden_sub_auth() {
  local user pass port path code_no code_ok code_bad

  if [[ ! -f "$SUB_PY" ]]; then
    hskip "未找到订阅服务脚本，跳过（未启用订阅服务？）"
    return 0
  fi
  if ! command -v python3 >/dev/null 2>&1; then
    hskip "缺少 python3，跳过订阅认证"
    return 0
  fi

  local envf="$AUTH_ENV" created_env=0
  # 已有凭据文件就沿用，避免重新生成导致客户端手上那串订阅地址失效
  if [[ ! -f "$envf" ]]; then
    local existing
    existing="$(sed -n 's/^EnvironmentFile=//p' "$SUB_UNIT" 2>/dev/null | head -1)"
    if [[ -n "$existing" && -f "$existing" ]] && grep -q '^SUB_AUTH_USER=' "$existing" 2>/dev/null; then
      envf="$existing"
      hskip "沿用已有凭据文件：${envf}"
    fi
  fi

  user="${SUB_AUTH_USER:-}"
  pass="${SUB_AUTH_PASS:-}"
  if [[ -f "$envf" ]]; then
    local eu ep
    eu="$(sed -n 's/^SUB_AUTH_USER=//p' "$envf" 2>/dev/null | head -1)"
    ep="$(sed -n 's/^SUB_AUTH_PASS=//p' "$envf" 2>/dev/null | head -1)"
    [[ -n "$eu" ]] && user="$eu"
    [[ -n "$ep" ]] && pass="$ep"
  fi
  [[ -n "$user" ]] || user="sub_$(gen_tok 3)"
  [[ -n "$pass" ]] || pass="$(gen_tok 10)"

  # --- 2.1 给 python 服务脚本注入认证（源码级补丁，锚点缺失即中止） ---
  if ! grep -q -- "--auth-user" "$SUB_PY" 2>/dev/null; then
    hlog "为订阅服务注入 Basic 认证逻辑"
    if ! python3 - "$SUB_PY" <<'PYEOF'
import sys

p = sys.argv[1]
src = open(p, encoding="utf-8").read()

if "--auth-user" in src and "_authorized" in src:
    print("already")
    sys.exit(0)

pairs = [
    ("import argparse\n", "import argparse\nimport base64\n", "base64"),
    ("import http.server\n", "import http.server\nimport hmac\n", "hmac"),
]
for old, new, token in pairs:
    if ("import %s\n" % token) not in src:
        if old not in src:
            print("MISS_IMPORT_" + token)
            sys.exit(11)
        src = src.replace(old, new, 1)

anchor = "    refresh_lock = threading.Lock()\n"
if anchor not in src:
    print("MISS_ATTRS")
    sys.exit(12)
src = src.replace(
    anchor,
    anchor + '    auth_user = ""\n    auth_pass = ""\n    # >>> vxrs-custom-auth\n',
    1,
)

gate = (
    "        if normalized_path != self.sub_path:\n"
    "            self.send_error(404)\n"
    "            return\n"
)
if gate not in src:
    print("MISS_DOGET")
    sys.exit(13)
src = src.replace(
    gate,
    gate
    + "\n"
    "        if not self._authorized():\n"
    "            self.send_response(401)\n"
    "            self.send_header(\"WWW-Authenticate\", 'Basic realm=\"subscription\"')\n"
    "            self.send_header(\"Content-Length\", \"0\")\n"
    "            self.end_headers()\n"
    "            return\n",
    1,
)

method_anchor = "    def refresh_payload(self):\n"
if method_anchor not in src:
    print("MISS_METHOD")
    sys.exit(14)
method = (
    "    def _authorized(self):\n"
    "        if not self.auth_user:\n"
    "            return True\n"
    "        header = self.headers.get(\"Authorization\", \"\")\n"
    "        if not header.startswith(\"Basic \"):\n"
    "            return False\n"
    "        try:\n"
    "            raw = base64.b64decode(header[6:].strip()).decode(\"utf-8\")\n"
    "        except Exception:\n"
    "            return False\n"
    "        user, _, pwd = raw.partition(\":\")\n"
    "        return hmac.compare_digest(user, self.auth_user) and hmac.compare_digest(pwd, self.auth_pass)\n"
    "\n"
)
src = src.replace(method_anchor, method + method_anchor, 1)

arg_anchor = '    parser.add_argument("--refresh-ttl", type=int, default=10)\n'
if arg_anchor not in src:
    print("MISS_ARG")
    sys.exit(15)
src = src.replace(
    arg_anchor,
    arg_anchor
    + '    parser.add_argument("--auth-user", default="")\n'
    + '    parser.add_argument("--auth-pass", default="")\n',
    1,
)

assign_anchor = "    SubscriptionHandler.refresh_ttl = max(args.refresh_ttl, 0)\n"
if assign_anchor not in src:
    print("MISS_ASSIGN")
    sys.exit(16)
src = src.replace(
    assign_anchor,
    assign_anchor
    + "    SubscriptionHandler.auth_user = args.auth_user\n"
    + "    SubscriptionHandler.auth_pass = args.auth_pass\n",
    1,
)

open(p, "w", encoding="utf-8").write(src)
print("patched")
PYEOF
    then
      hbad "订阅服务脚本补丁失败（上游脚本结构可能已变），本步跳过"
      cp -a "${HARDEN_BACKUP_DIR}/$(printf '%s' "${SUB_PY#/}" | tr '/' '_')" "$SUB_PY" 2>/dev/null || true
      return 0
    fi
    if ! python3 -m py_compile "$SUB_PY" >/dev/null 2>&1; then
      hbad "补丁后语法检查未通过，已回滚"
      cp -a "${HARDEN_BACKUP_DIR}/$(printf '%s' "${SUB_PY#/}" | tr '/' '_')" "$SUB_PY" 2>/dev/null || true
      return 0
    fi
  fi

  # --- 2.2 凭据落盘（640，只有 root 和服务组可读；不进命令行，ps 看不到） ---
  [[ -f "$envf" ]] || created_env=1
  umask 077
  cat > "$envf" <<EOF
SUB_AUTH_USER=${user}
SUB_AUTH_PASS=${pass}
EOF
  umask 022
  chmod 640 "$envf" 2>/dev/null || true
  if id "vless-xhttp-reality-self-sub" >/dev/null 2>&1; then
    chown root:vless-xhttp-reality-self-sub "$envf" 2>/dev/null || true
  fi

  # --- 2.3 systemd 单元挂上认证参数 ---
  if ! grep -q -- "--auth-user" "$SUB_UNIT" 2>/dev/null; then
    if ! python3 - "$SUB_UNIT" "$envf" <<'PYEOF'
import re
import sys

unit, envf = sys.argv[1], sys.argv[2]
src = open(unit, encoding="utf-8").read()

if "EnvironmentFile=" not in src:
    src = src.replace("[Service]\n", "[Service]\nEnvironmentFile=" + envf + "\n", 1)

if "--auth-user" not in src:
    m = re.search(r"^ExecStart=.*$", src, re.M)
    if not m:
        print("MISS_EXECSTART")
        sys.exit(21)
    line = m.group(0).rstrip() + " --auth-user ${SUB_AUTH_USER} --auth-pass ${SUB_AUTH_PASS}"
    src = src[: m.start(0)] + line + src[m.end(0):]

open(unit, "w", encoding="utf-8").write(src)
print("unit-patched")
PYEOF
    then
      hbad "systemd 单元补丁失败，订阅认证未生效"
      return 0
    fi
  fi

  systemctl daemon-reload 2>/dev/null || true
  systemctl restart "${APP_NAME}-subscription" 2>/dev/null || true
  sleep 2

  # --- 2.4 自检：无认证 401 / 正确凭据 200 / 错误密码 401 ---
  port="$(env_get SUB_PORT 2>/dev/null || true)"
  path="$(env_get SUB_PATH 2>/dev/null || true)"
  if [[ -z "$port" || -z "$path" ]]; then
    port="$(sed -n 's/.*--port[ =]\([0-9]\{1,5\}\).*/\1/p' "$SUB_UNIT" 2>/dev/null | head -1)"
    path="$(sed -n 's/.*--path[ =]\([^ ]*\).*/\1/p' "$SUB_UNIT" 2>/dev/null | head -1)"
  fi
  if [[ -z "$port" || -z "$path" ]]; then
    hskip "未能确定订阅端口/路径，跳过自检（认证参数已写入）"
    SUB_USER="$user"; SUB_PASS="$pass"
    return 0
  fi

  code_no="$(curl -sk -o /dev/null -w '%{http_code}' --max-time 8 "https://127.0.0.1:${port}/${path}" 2>/dev/null || true)"
  code_ok="$(curl -sk -u "${user}:${pass}" -o /dev/null -w '%{http_code}' --max-time 8 "https://127.0.0.1:${port}/${path}" 2>/dev/null || true)"
  code_bad="$(curl -sk -u "${user}:wrongpass" -o /dev/null -w '%{http_code}' --max-time 8 "https://127.0.0.1:${port}/${path}" 2>/dev/null || true)"

  if [[ "$code_no" == "401" && "$code_ok" == "200" && "$code_bad" == "401" ]]; then
    hok "订阅认证生效（无认证 401 / 正确凭据 200 / 错误密码 401）"
    SUB_USER="$user"
    SUB_PASS="$pass"
  else
    hbad "认证自检异常（无认证 ${code_no:-超时} / 正确 ${code_ok:-超时} / 错误 ${code_bad:-超时}），已回滚本次改动"
    if [[ -f "${HARDEN_BACKUP_DIR}/$(printf '%s' "${SUB_UNIT#/}" | tr '/' '_')" ]]; then
      cp -a "${HARDEN_BACKUP_DIR}/$(printf '%s' "${SUB_UNIT#/}" | tr '/' '_')" "$SUB_UNIT" 2>/dev/null || true
    fi
    if [[ -f "${HARDEN_BACKUP_DIR}/$(printf '%s' "${SUB_PY#/}" | tr '/' '_')" ]]; then
      cp -a "${HARDEN_BACKUP_DIR}/$(printf '%s' "${SUB_PY#/}" | tr '/' '_')" "$SUB_PY" 2>/dev/null || true
    fi
    [[ "$created_env" == "1" ]] && rm -f "$envf" 2>/dev/null || true
    systemctl daemon-reload 2>/dev/null || true
    systemctl restart "${APP_NAME}-subscription" 2>/dev/null || true
  fi
  return 0
}

# ---------------------------------------------------------------------------
# 3) HY2 端口跳跃写入订阅
# ---------------------------------------------------------------------------
harden_hy2_hop() {
  local range hy2port
  if [[ ! -d "$SUB_DIR" ]]; then
    hskip "未找到订阅目录，跳过端口跳跃"
    return 0
  fi
  if ! command -v python3 >/dev/null 2>&1; then
    hskip "缺少 python3，跳过端口跳跃"
    return 0
  fi

  range="$(env_get HY2_PORT_RANGE 2>/dev/null || true)"
  if [[ -z "$range" ]]; then
    range="$(iptables -t nat -S PREROUTING 2>/dev/null | grep -o 'dport [0-9]*:[0-9]*' | head -1 | awk '{print $2}')"
  fi
  if [[ -z "$range" ]]; then
    hskip "未发现 HY2 跳跃端口段（可能未启用 HY2 或未开跳跃），跳过"
    return 0
  fi
  hy2port="$(env_get HY2_PORT 2>/dev/null || true)"

  cat > "${HARDEN_BACKUP_DIR}/patch-hop.py" <<'PYEOF'
import base64
import os
import re
import sys

rng, hy2port = sys.argv[1], (sys.argv[2] if len(sys.argv) > 2 else "")
sub = "/etc/vless-xhttp-reality-self/subscription"
log = []

def add_mport(line):
    if not line.startswith("hysteria2://"):
        return line, False
    if "mport=" in line:
        return line, False
    body, sep, frag = line.partition("#")
    if "?" in body:
        if not body.endswith("&") and not body.endswith("?"):
            body += "&"
        body += "mport=" + rng
    else:
        body += "?mport=" + rng
    return body + sep + frag, True

raw = sub + "/raw.txt"
if os.path.isfile(raw):
    lines = open(raw, encoding="utf-8").read().splitlines()
    out, hit = [], False
    for ln in lines:
        nl, ch = add_mport(ln)
        hit = hit or ch
        out.append(nl)
    if hit:
        open(raw, "w", encoding="utf-8").write("\n".join(out) + "\n")
        open(sub + "/base64.txt", "w", encoding="utf-8").write(
            base64.b64encode(open(raw, "rb").read()).decode()
        )
        log.append("raw+base64")

port = hy2port or "30024"
for name in ("clash.yaml", "clash-stable.yaml"):
    p = sub + "/" + name
    if not os.path.isfile(p):
        continue
    lines = open(p, encoding="utf-8").read().splitlines()
    starts = [i for i, l in enumerate(lines) if re.match(r"^  - name:", l)]
    starts.append(len(lines))
    hit = False
    for a, b in zip(starts, starts[1:]):
        seg = lines[a:b]
        if not any(re.match(r"^\s+type:\s*hysteria2\s*$", x) for x in seg):
            continue
        if any(re.match(r"^\s+ports:", x) for x in seg):
            continue
        for i in range(a, b):
            if re.match(r"^\s+server:", lines[i]):
                indent = lines[i][: len(lines[i]) - len(lines[i].lstrip())]
                lines.insert(i, indent + 'ports: "' + rng + '"')
                hit = True
                break
    if hit:
        open(p, "w", encoding="utf-8").write("\n".join(lines) + "\n")
        log.append(name)

print("HOP:" + (",".join(log) if log else "already"))
PYEOF

  hlog "HY2 端口跳跃段：${range}（服务端口 ${hy2port:-未知}）"
  local out
  out="$(python3 "${HARDEN_BACKUP_DIR}/patch-hop.py" "$range" "$hy2port" 2>/dev/null || true)"
  case "$out" in
    HOP:already*) hok "订阅已带端口跳跃参数，无需修改" ;;
    HOP:*)        hok "端口跳跃已写入订阅：${out#HOP:}" ;;
    *)            hbad "端口跳跃写入失败，已跳过" ;;
  esac
  return 0
}

# ---------------------------------------------------------------------------
# 4) SSH 密钥加固（可选，默认关闭）
# ---------------------------------------------------------------------------
harden_ssh() {
  local current_port dropin rollback
  if [[ -z "$SSH_PUBKEY" ]]; then
    hskip "SSH_HARDEN=1 但没提供 SSH_PUBKEY，跳过（防止把自己锁在门外）"
    hskip '用法：SSH_HARDEN=1 SSH_PUBKEY="ssh-ed25519 AAAA..." bash install.sh --harden-only'
    return 0
  fi
  case "$SSH_PUBKEY" in
    ssh-*|ecdsa-*) ;;
    *) hbad "SSH_PUBKEY 格式不像公钥，跳过"; return 0 ;;
  esac

  current_port="$(sshd -T 2>/dev/null | awk '$1=="port"{print $2; exit}' || true)"
  if [[ "$current_port" == "$SSH_PORT" ]] && grep -qs "PasswordAuthentication no" /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null; then
    hok "SSH 已是端口 ${SSH_PORT} + 仅密钥登录"
    return 0
  fi

  hlog "SSH 加固：端口 ${current_port:-22} -> ${SSH_PORT}，禁用密码登录"
  mkdir -p /root/.ssh && chmod 700 /root/.ssh
  grep -qxF "$SSH_PUBKEY" /root/.ssh/authorized_keys 2>/dev/null || printf '%s\n' "$SSH_PUBKEY" >> /root/.ssh/authorized_keys
  chmod 600 /root/.ssh/authorized_keys

  dropin="/etc/ssh/sshd_config.d/99-vxrs-hardening.conf"
  rollback="/root/vxrs-ssh-rollback.sh"
  cat > "$rollback" <<EOF
#!/bin/bash
rm -f "${dropin}"
systemctl reload sshd 2>/dev/null || systemctl reload ssh 2>/dev/null || true
echo "ssh hardening rolled back at \$(date)" >> /root/vxrs-ssh-rollback.log
EOF
  chmod 0755 "$rollback"

  mkdir -p /etc/ssh/sshd_config.d
  cat > "$dropin" <<EOF
Port ${SSH_PORT}
PermitRootLogin prohibit-password
PasswordAuthentication no
PubkeyAuthentication yes
MaxAuthTries 3
ClientAliveInterval 60
ClientAliveCountMax 3
EOF

  if ! sshd -t 2>/dev/null; then
    hbad "sshd 配置校验失败，已删除加固片段"
    rm -f "$dropin"
    return 0
  fi

  # 5 分钟内没人取消就自动回滚：改错了也不会被锁死
  if command -v systemd-run >/dev/null 2>&1; then
    systemd-run --on-active=300 --unit=vxrs-ssh-rollback "$rollback" >/dev/null 2>&1 \
      && hskip "已设置 5 分钟自动回滚保险（改错了会自动还原）"
  fi

  systemctl reload sshd 2>/dev/null || systemctl reload ssh 2>/dev/null || true
  hok "已切换到端口 ${SSH_PORT} + 仅密钥登录"
  hskip "请立刻用新端口验证登录，成功后执行：systemctl stop vxrs-ssh-rollback.timer"
  return 0
}

# ---------------------------------------------------------------------------
# 5) 装一个重放脚本，菜单重装后一键恢复加固
# ---------------------------------------------------------------------------
install_postpatch() {
  local self="${BASH_SOURCE[0]:-}" dst="/usr/local/sbin/vxrs-custom-harden"
  local lib="/usr/local/lib/vxrs-custom/install.sh" ok=0
  mkdir -p /usr/local/sbin /usr/local/lib/vxrs-custom

  # 先尝试保存一份完整脚本到 lib。注意 bash <(curl ...) 时 BASH_SOURCE 是 /dev/fd/NN，
  # 那时 fd 已被 bash 读空，复制出来只有残片，所以必须校验结尾标记和行数，不能只看非空。
  if [[ -n "$self" && -f "$self" && -r "$self" ]] && cp -f "$self" "${lib}.tmp" 2>/dev/null; then
    if grep -qx 'main "\$@"' "${lib}.tmp" 2>/dev/null \
      && [[ "$(wc -l < "${lib}.tmp" 2>/dev/null || echo 0)" -gt 200 ]]; then
      mv -f "${lib}.tmp" "$lib"
      chmod 0755 "$lib" 2>/dev/null || true
      ok=1
    fi
  fi
  rm -f "${lib}.tmp" 2>/dev/null || true

  # 入口脚本永远是个瘦包装：不带参数就默认 --harden-only，避免误入安装菜单
  if [[ "$ok" == "1" ]]; then
    cat > "$dst" <<EOF
#!/usr/bin/env bash
# 菜单重装后重放加固；不带参数默认 --harden-only
set -euo pipefail
[ \$# -gt 0 ] || set -- --harden-only
exec bash "${lib}" "\$@"
EOF
    hok "重放脚本（离线副本）：${dst}"
  else
    cat > "$dst" <<EOF
#!/usr/bin/env bash
# 菜单重装后重放加固：从仓库取最新脚本；不带参数默认 --harden-only
set -euo pipefail
[ \$# -gt 0 ] || set -- --harden-only
TMP="\$(mktemp)"
trap 'rm -f "\$TMP"' EXIT
curl -fsSL --proto '=https' --max-time 60 "${SELF_URL}" -o "\$TMP"
exec bash "\$TMP" "\$@"
EOF
    hok "重放脚本（在线拉取最新版）：${dst}"
  fi
  chmod 0755 "$dst" 2>/dev/null || true
  return 0
}

custom_summary() {
  local domain sub_port sub_path sni range
  domain="$(env_get DOMAIN 2>/dev/null || true)"
  sub_port="$(env_get SUB_PORT 2>/dev/null || true)"
  sub_path="$(env_get SUB_PATH 2>/dev/null || true)"
  range="$(env_get HY2_PORT_RANGE 2>/dev/null || true)"
  sni="$(jq -r --arg t "$REALITY_TAG" '.inbounds[]|select(.tag==$t)|.tls.server_name // empty' "$SINGBOX_CFG" 2>/dev/null || true)"

  echo
  printf '================= 加固结果 =================\n'
  printf 'REALITY 伪装 SNI  : %s\n' "${sni:-未知}"
  printf 'HY2 端口跳跃      : %s\n' "${range:-未启用}"
  if [[ -n "$SUB_USER" && -n "$sub_port" && -n "$sub_path" ]]; then
    printf '订阅地址(含认证)  : https://%s:%s@%s:%s/%s\n' "$SUB_USER" "$SUB_PASS" "$domain" "$sub_port" "$sub_path"
  elif [[ -n "$sub_port" && -n "$sub_path" ]]; then
    printf '订阅地址          : https://%s:%s/%s（认证未生效）\n' "$domain" "$sub_port" "$sub_path"
  fi
  printf '备份目录          : %s\n' "$HARDEN_BACKUP_DIR"
  printf '重放加固          : vxrs-custom-harden\n'
  printf '============================================\n'
}

apply_hardening() {
  if [[ "$(id -u)" != "0" ]]; then
    red "加固需要 root，请用 sudo 运行"
    return 1
  fi
  if [[ ! -f "$SINGBOX_CFG" ]]; then
    hskip "未检测到 ${SINGBOX_CFG}，菜单里的安装还没有完成"
    hskip "完成菜单安装后再执行：bash install.sh --harden-only"
    return 0
  fi

  HARDEN_BACKUP_DIR="/root/vxrs-custom-backup-$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$HARDEN_BACKUP_DIR"
  hlog "加固开始，改动前先备份到 ${HARDEN_BACKUP_DIR}"
  backup_one "$SINGBOX_CFG"
  backup_one "$INSTALL_ENV"
  backup_one "$SUB_PY"
  backup_one "$SUB_UNIT"
  [[ -d "$SUB_DIR" ]] && cp -a "$SUB_DIR" "${HARDEN_BACKUP_DIR}/subscription" 2>/dev/null || true

  harden_reality_sni || true
  if [[ "$SUB_AUTH" == "1" ]]; then harden_sub_auth || true; fi
  if [[ "$HY2_HOP" == "1" ]]; then harden_hy2_hop || true; fi
  if [[ "$SSH_HARDEN" == "1" ]]; then harden_ssh || true; fi
  install_postpatch || true
  custom_summary
  return 0
}

case "${1:-}" in
  --harden-only) CUSTOM_MODE="harden" ;;
  --no-hardening) HARDEN=0 ;;
  --help|-h) usage; exit 0 ;;
  "") ;;
  *) red "未知参数: $1"; echo; usage; exit 1 ;;
esac

if [[ "$CUSTOM_MODE" == "harden" ]]; then
  require_root
  apply_hardening
  exit 0
fi

main "$@"
