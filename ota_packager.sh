#!/bin/bash
#
# ota_packager.sh - OTA升级包生成工具
# 用法: ./ota_packager.sh <版本号> <根文件系统路径>
# 版本号格式: X.Y.Z (如 1.0.0, 2.1.3)

set -euo pipefail

# 颜色定义
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
NC='\033[0m'

# 日志文件
LOG_FILE="ota_package_$(date +%Y%m%d_%H%M%S).log"

# 最小磁盘空间要求（MB）
MIN_DISK_SPACE_MB=100

log() {
    local level="$1"
    shift
    local msg="$*"
    local timestamp
    timestamp=$(date '+%Y-%m-%d %H:%M:%S')
    local line="[$timestamp] [$level] $msg"

    echo "$line" >> "$LOG_FILE"

    case "$level" in
        ERROR) echo -e "${RED}$line${NC}" ;;
        WARN)  echo -e "${YELLOW}$line${NC}" ;;
        INFO)  echo -e "${GREEN}$line${NC}" ;;
        *)     echo "$line" ;;
    esac
}

usage() {
    echo "用法: $0 <版本号> <根文件系统路径>"
    echo ""
    echo "参数:"
    echo "  版本号          固件版本号，格式为 X.Y.Z（如 1.0.0）"
    echo "  根文件系统路径  需要打包的根文件系统目录路径"
    echo ""
    echo "示例:"
    echo "  $0 1.2.3 /path/to/rootfs"
    exit 1
}

# 校验版本号格式 (X.Y.Z，每段为非负整数)
validate_version() {
    local version="$1"
    if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        log ERROR "版本号格式错误: '$version'，要求格式为 X.Y.Z（如 1.0.0）"
        exit 1
    fi
    log INFO "版本号格式校验通过: $version"
}

# 校验根文件系统路径
validate_rootfs_path() {
    local rootfs_path="$1"
    if [ ! -e "$rootfs_path" ]; then
        log ERROR "路径不存在: '$rootfs_path'"
        exit 1
    fi
    if [ ! -d "$rootfs_path" ]; then
        log ERROR "路径不是目录: '$rootfs_path'"
        exit 1
    fi
    if [ ! -r "$rootfs_path" ]; then
        log ERROR "路径无读取权限: '$rootfs_path'"
        exit 1
    fi
    if [ -z "$(ls -A "$rootfs_path" 2>/dev/null)" ]; then
        log WARN "根文件系统目录为空: '$rootfs_path'"
    fi
    log INFO "根文件系统路径校验通过: $rootfs_path"
}

# 检查磁盘空间
check_disk_space() {
    local rootfs_path="$1"
    local output_dir="$2"

    # 估算源目录大小（KB）
    local src_size_kb
    src_size_kb=$(du -sk "$rootfs_path" 2>/dev/null | awk '{print $1}')
    log INFO "源目录大小: ${src_size_kb} KB"

    # 获取输出目录可用空间（KB）
    local avail_kb
    avail_kb=$(df -k "$output_dir" | awk 'NR==2 {print $4}')
    log INFO "输出目录可用空间: ${avail_kb} KB"

    # 需要的空间：源目录大小 + 最小预留空间
    local min_required_kb=$(( MIN_DISK_SPACE_MB * 1024 ))
    local required_kb=$(( src_size_kb + min_required_kb ))

    if [ "$avail_kb" -lt "$required_kb" ]; then
        log ERROR "磁盘空间不足: 需要 ${required_kb} KB，可用 ${avail_kb} KB"
        exit 1
    fi
    log INFO "磁盘空间检查通过: 需要 ${required_kb} KB，可用 ${avail_kb} KB"
}

# 生成OTA升级包
generate_ota_package() {
    local version="$1"
    local rootfs_path="$2"

    local pkg_name="ota_firmware_v${version}"
    local tar_file="${pkg_name}.tar.gz"
    local md5_file="${pkg_name}.md5"

    log INFO "========== 开始生成OTA升级包 =========="
    log INFO "固件版本: $version"
    log INFO "根文件系统: $rootfs_path"
    log INFO "输出文件: $tar_file"

    # 打包
    log INFO "正在压缩打包..."
    if ! tar -czf "$tar_file" -C "$(dirname "$rootfs_path")" "$(basename "$rootfs_path")" 2>>"$LOG_FILE"; then
        log ERROR "打包失败"
        rm -f "$tar_file"
        exit 1
    fi

    local tar_size
    tar_size=$(wc -c < "$tar_file" | tr -d ' ')
    log INFO "打包完成，文件大小: ${tar_size} 字节"

    # 生成 MD5 校验
    log INFO "正在生成MD5校验文件..."
    local md5_value
    if command -v md5sum &>/dev/null; then
        md5_value=$(md5sum "$tar_file" | awk '{print $1}')
    elif command -v md5 &>/dev/null; then
        md5_value=$(md5 -q "$tar_file")
    else
        log ERROR "系统缺少 md5sum 或 md5 命令"
        exit 1
    fi

    echo "$md5_value  $tar_file" > "$md5_file"
    log INFO "MD5校验值: $md5_value"
    log INFO "校验文件已生成: $md5_file"

    log INFO "========== OTA升级包生成完成 =========="
    log INFO "升级包: $(pwd)/$tar_file"
    log INFO "校验文件: $(pwd)/$md5_file"
    log INFO "日志文件: $(pwd)/$LOG_FILE"
}

# === 主流程 ===

if [ $# -ne 2 ]; then
    usage
fi

VERSION="$1"
ROOTFS_PATH="$2"

log INFO "OTA打包工具启动"

validate_version "$VERSION"
validate_rootfs_path "$ROOTFS_PATH"
check_disk_space "$ROOTFS_PATH" "$(pwd)"
generate_ota_package "$VERSION" "$ROOTFS_PATH"

exit 0
