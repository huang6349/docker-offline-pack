#!/bin/bash

# Docker 离线镜像包管理脚本（Linux）

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMAGES_FILE="${SCRIPT_DIR}/images.txt"
OUTPUT_DIR="${SCRIPT_DIR}/packages"
HASH_FILE="${OUTPUT_DIR}/packages.sha256"

# 颜色定义
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

log_info() { echo -e "${GREEN}[INFO]${NC} $1"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
log_error() { echo -e "${RED}[ERROR]${NC} $1"; }
log_step() { echo -e "${BLUE}[STEP]${NC} $1"; }

show_help() {
  cat << EOF
Docker 离线镜像包管理工具

用法: $0 <命令> [选项]

命令:
  pack        打包镜像（无参数时默认执行）
  unpack      解包镜像到 Docker
  list        列出所有离线包
  clean       清理旧离线包

选项:
  pack:
    --force    强制重新打包已存在的镜像
  unpack:
    --all      解包所有离线包
    <包名>     解包指定包
  list:
    --size     按大小排序
    --date     按日期排序
  clean:
    --dry-run  预览要清理的包（不实际删除）
    --days N   清理 N 天前的包（默认 30）

示例:
  $0                  # 打包所有镜像
  $0 pack --force     # 强制重新打包
  $0 unpack           # 解包最新包
  $0 unpack --all     # 解包所有包
  $0 list --size      # 按大小列出包
  $0 clean --dry-run  # 预览清理

EOF
  exit 0
}

get_package_name() {
  local image="$1"
  if [[ "$image" == *"/"* ]]; then
    echo "$image" | awk -F'/' '{print $NF}'
  else
    echo "$image"
  fi
}

sha256_file() {
  sha256sum "$1" | awk '{print $1}'
}

update_hash_file() {
  cd "$OUTPUT_DIR"
  find . -name "*.tar.gz" -not -name "packages.sha256" -type f -exec sha256sum {} \; > "$HASH_FILE" 2>/dev/null || true
}

verify_file() {
  local file="$1"
  local expected_hash="$2"
  [[ -z "$expected_hash" ]] && return 1
  [[ "$(sha256_file "$file")" == "$expected_hash" ]]
}

cmd_pack() {
  local force=false
  [[ "$1" == "--force" ]] && force=true

  log_step "开始打包镜像..."

  [[ ! -f "$IMAGES_FILE" ]] && { log_error "未找到 images.txt 文件"; exit 1; }

  mkdir -p "$OUTPUT_DIR"
  update_hash_file 2>/dev/null || true

  local count=0 success=0 skip=0

  while IFS= read -r line || [[ -n "$line" ]]; do
    line=$(echo "$line" | xargs)
    [[ -z "$line" ]] && continue
    [[ "$line" =~ ^# ]] && continue

    ((count++))

    local package_name=$(get_package_name "$line")
    local package_file="${OUTPUT_DIR}/${package_name}.tar.gz"

    if [[ -f "$package_file" ]] && [[ "$force" == "false" ]]; then
      log_warn "跳过 (已存在): $package_name"
      ((skip++))
      continue
    fi

    log_info "处理: $line"
    log_info "  -> 包名: $package_name"

    log_info "  -> 拉取镜像..."
    if ! docker pull "$line"; then
      log_error "  -> 拉取失败: $line"
      continue
    fi

    log_info "  -> 打包..."
    if docker save "$line" | gzip > "$package_file.tmp"; then
      mv "$package_file.tmp" "$package_file"
      local size=$(du -h "$package_file" | cut -f1)
      # 验证包完整性
      if gzip -t "$package_file" 2>/dev/null; then
        local manifest_count=$(zcat "$package_file" | tar -t -f - 2>/dev/null | grep -c "manifest.json" || echo "0")
        if [[ "$manifest_count" -gt 0 ]]; then
          log_info "  -> 完成! 大小: $size (验证通过)"
          ((success++))
        else
          log_error "  -> 完成但验证失败: $package_file"
        fi
      else
        rm -f "$package_file"
        log_error "  -> 打包失败: 压缩文件损坏"
      fi
    else
      rm -f "$package_file.tmp"
      log_error "  -> 打包失败: $line"
    fi
  done < "$IMAGES_FILE"

  update_hash_file

  echo ""
  log_info "打包完成! 总计: $count, 成功: $success, 跳过: $skip"
  ls -lh "$OUTPUT_DIR"/*.tar.gz 2>/dev/null | wc -l | xargs echo "离线包数量:"
}

cmd_unpack() {
  local target=""
  local unpack_all=false

  if [[ "$1" == "--all" ]]; then
    unpack_all=true
  else
    target="$1"
  fi

  mkdir -p "$OUTPUT_DIR"

  local packages=()

  if [[ -n "$target" ]]; then
    if [[ -f "${OUTPUT_DIR}/${target}" ]]; then
      packages=("${OUTPUT_DIR}/${target}")
    elif [[ -f "${OUTPUT_DIR}/${target}.tar.gz" ]]; then
      packages=("${OUTPUT_DIR}/${target}.tar.gz")
    else
      log_error "未找到离线包: $target"
      exit 1
    fi
  elif [[ "$unpack_all" == "true" ]]; then
    local tmpfile=$(mktemp)
    find "$OUTPUT_DIR" -name "*.tar.gz" -type f | sort > "$tmpfile"
    while IFS= read -r pkg; do
      packages+=("$pkg")
    done < "$tmpfile"
    rm -f "$tmpfile"
    [[ ${#packages[@]} -eq 0 ]] && { log_error "未找到离线包"; exit 1; }
  else
    local latest=$(find "$OUTPUT_DIR" -name "*.tar.gz" -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -1 | cut -d' ' -f2-)
    [[ -z "$latest" ]] && { log_error "未找到离线包"; exit 1; }
    packages=("$latest")
  fi

  local count=0
  for pkg in "${packages[@]}"; do
    local pkg_name=$(basename "$pkg" .tar.gz)
    log_step "解包: $pkg_name"

    if [[ -f "$HASH_FILE" ]]; then
      local expected_hash=$(grep "$(basename "$pkg")" "$HASH_FILE" | awk '{print $1}')
      if [[ -n "$expected_hash" ]]; then
        if ! verify_file "$pkg" "$expected_hash"; then
          log_error "  -> 校验失败: $pkg_name"
          continue
        fi
        log_info "  -> 校验通过"
      fi
    fi

    local image_count=$(docker images --format '{{.Repository}}:{{.Tag}}' | wc -l)
    docker load -i "$pkg"
    local new_count=$(docker images --format '{{.Repository}}:{{.Tag}}' | wc -l)
    local loaded=$((new_count - image_count))

    if [[ $loaded -gt 0 ]]; then
      log_info "  -> 成功加载 $loaded 个镜像"
    else
      log_info "  -> 镜像已存在，跳过"
    fi

    ((count++))
  done

  log_info "完成! 共解包 $count 个包"
}

cmd_list() {
  mkdir -p "$OUTPUT_DIR"

  local packages=()
  local tmpfile=$(mktemp)
  find "$OUTPUT_DIR" -name "*.tar.gz" -type f 2>/dev/null > "$tmpfile"
  while IFS= read -r pkg; do
    packages+=("$pkg")
  done < "$tmpfile"
  rm -f "$tmpfile"

  [[ ${#packages[@]} -eq 0 ]] && { log_info "未找到离线包"; exit 0; }

  echo ""
  printf "${BLUE}%-40s %12s %20s %10s${NC}\n" "包名" "大小" "创建时间" "镜像数"
  printf "%-40s %12s %20s %10s\n" "------" "----" "---------" "-----"

  local total_size=0 total_images=0

  for pkg in "${packages[@]}"; do
    local name=$(basename "$pkg" .tar.gz)
    local size=$(stat -c%s "$pkg")
    local size_human=$(du -h "$pkg" | cut -f1)
    local mtime=$(stat -c%y "$pkg" | cut -d'.' -f1 | cut -d' ' -f1)
    local images_count=$(zcat "$pkg" 2>/dev/null | tar -t -f - 2>/dev/null | grep -c "manifest.json\|repositories" || echo "?")

    printf "%-40s %12s %20s %10s\n" "$name" "$size_human" "$mtime" "$images_count"

    ((total_size += size))
    ((total_images += images_count))
  done

  echo ""
  local total_size_human=$(du -ch "${packages[@]}" 2>/dev/null | tail -1 | cut -f1)
  log_info "总计: ${#packages[@]} 个包, $total_size_human, 约 $total_images 个镜像"
  echo ""
  log_step "加载命令:"
  for pkg in "${packages[@]}"; do
    echo "  docker load -i ${pkg}"
  done
  echo ""
}

cmd_clean() {
  local dry_run=false days=30

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --dry-run) dry_run=true; shift ;;
      --days) days="$2"; shift 2 ;;
      *) shift ;;
    esac
  done

  mkdir -p "$OUTPUT_DIR"

  local old_packages=()
  local tmpfile=$(mktemp)
  find "$OUTPUT_DIR" -name "*.tar.gz" -mtime +${days} -type f 2>/dev/null > "$tmpfile"
  while IFS= read -r pkg; do
    old_packages+=("$pkg")
  done < "$tmpfile"
  rm -f "$tmpfile"

  [[ ${#old_packages[@]} -eq 0 ]] && { log_info "没有找到超过 $days 天的旧包"; exit 0; }

  local total_size=0
  for pkg in "${old_packages[@]}"; do
    ((total_size += $(stat -c%s "$pkg")))
  done

  local size_human=$(numfmt --to=iec $total_size 2>/dev/null || echo "$(du -ch "${old_packages[@]}" 2>/dev/null | tail -1 | cut -f1)")

  echo ""
  log_warn "以下 ${#old_packages[@]} 个旧包将被清理 (超过 $days 天):"
  echo ""
  for pkg in "${old_packages[@]}"; do
    local name=$(basename "$pkg")
    local size=$(du -h "$pkg" | cut -f1)
    local mtime=$(stat -c%y "$pkg" | cut -d'.' -f1 | cut -d' ' -f1)
    echo "  $name ($size, $mtime)"
  done
  echo ""
  log_warn "将释放: $size_human"
  echo ""

  if [[ "$dry_run" == "true" ]]; then
    log_info "预览模式，无实际删除"
    exit 0
  fi

  read -p "确认清理? [y/N] " -n 1 -r
  echo

  if [[ ! $REPLY =~ ^[Yy]$ ]]; then
    log_info "已取消"
    exit 0
  fi

  local count=0
  for pkg in "${old_packages[@]}"; do
    rm -f "$pkg"
    ((count++))
  done

  update_hash_file
  log_info "已清理 $count 个包，释放 $size_human 空间"
}

main() {
  [[ $# -eq 0 ]] && set -- pack

  case "$1" in
    -h|--help|help) show_help ;;
    pack) shift; cmd_pack "$@" ;;
    unpack) shift; cmd_unpack "$@" ;;
    list) shift; cmd_list "$@" ;;
    clean) shift; cmd_clean "$@" ;;
    *) log_error "未知命令: $1"; echo "使用 $0 --help 查看帮助"; exit 1 ;;
  esac
}

main "$@"
