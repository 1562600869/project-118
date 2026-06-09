#!/usr/bin/env bash
# ============================================================================
#  OTA Packager - 固件OTA升级包生成工具
#  用法: ./ota_packager.sh <固件版本号> <根文件系统路径> [输出目录]
#
#  版本号格式: X.Y.Z（如 1.2.3、2.0.0-beta1）
#  输出: ota_<版本号>.tar.gz + ota_<版本号>.md5 + 打包日志
# ============================================================================

set -euo pipefail

# --------------------------------- 配置 --------------------------------------
readonly SCRIPT_NAME="$(basename "$0")"
readonly VERSION_REGEX='^[0-9]+\.[0-9]+\.[0-9]+(-[a-zA-Z0-9.]+)?$'
readonly MIN_DISK_SPACE_MB=100          # 最低磁盘空间要求 (MB)
readonly LOG_DIR="./ota_logs"
readonly OUTPUT_DIR_DEFAULT="./ota_output"

# --------------------------------- 颜色 --------------------------------------
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'  # No Color

# --------------------------------- 日志系统 -----------------------------------
LOG_FILE=""

init_log() {
    mkdir -p "$LOG_DIR"
    LOG_FILE="${LOG_DIR}/ota_pack_$(date '+%Y%m%d_%H%M%S').log"
    log "INFO" "========== OTA Packager 启动 =========="
    log "INFO" "日志文件: $LOG_FILE"
}

log() {
    local level="$1"
    shift
    local msg="$*"
    local timestamp
    timestamp="$(date '+%Y-%m-%d %H:%M:%S')"
    local log_line="[$timestamp] [$level] $msg"

    # 写入日志文件
    if [[ -n "$LOG_FILE" ]]; then
        echo "$log_line" >> "$LOG_FILE"
    fi

    # 终端彩色输出
    case "$level" in
        INFO)    echo -e "${CYAN}$log_line${NC}" ;;
        WARN)    echo -e "${YELLOW}$log_line${NC}" ;;
        ERROR)   echo -e "${RED}$log_line${NC}" ;;
        SUCCESS) echo -e "${GREEN}$log_line${NC}" ;;
        *)       echo "$log_line" ;;
    esac
}

# --------------------------------- 工具函数 -----------------------------------

# 打印使用帮助
usage() {
    cat <<EOF
用法: $SCRIPT_NAME <固件版本号> <根文件系统路径> [输出目录]

参数:
  固件版本号    格式: X.Y.Z 或 X.Y.Z-suffix（如 1.2.3, 2.0.0-beta1）
  根文件系统路径  要打包的根文件系统目录路径
  输出目录      OTA包输出目录 (可选, 默认: ${OUTPUT_DIR_DEFAULT})

示例:
  $SCRIPT_NAME 1.0.0 /opt/rootfs
  $SCRIPT_NAME 2.1.0-rc1 /mnt/rootfs /tmp/ota_build

EOF
}

# 清理临时文件（trap 回调）
cleanup() {
    local exit_code=$?
    if [[ -n "${TEMP_DIR:-}" && -d "$TEMP_DIR" ]]; then
        log "INFO" "清理临时目录: $TEMP_DIR"
        rm -rf "$TEMP_DIR"
    fi
    if [[ $exit_code -ne 0 ]]; then
        log "ERROR" "脚本异常退出，退出码: $exit_code"
    fi
}
trap cleanup EXIT

# --------------------------------- 校验函数 -----------------------------------

# 校验版本号格式
validate_version() {
    local version="$1"
    if [[ ! "$version" =~ $VERSION_REGEX ]]; then
        log "ERROR" "版本号格式错误: '$version'"
        log "ERROR" "正确格式: X.Y.Z 或 X.Y.Z-suffix（如 1.2.3, 2.0.0-beta1）"
        return 1
    fi
    log "INFO" "版本号校验通过: $version"
}

# 校验根文件系统路径
validate_rootfs() {
    local rootfs_path="$1"

    if [[ ! -e "$rootfs_path" ]]; then
        log "ERROR" "路径不存在: $rootfs_path"
        return 1
    fi

    if [[ ! -d "$rootfs_path" ]]; then
        log "ERROR" "路径不是目录: $rootfs_path"
        return 1
    fi

    if [[ ! -r "$rootfs_path" ]]; then
        log "ERROR" "目录无读取权限: $rootfs_path"
        return 1
    fi

    # 检查目录是否为空
    if [[ -z "$(ls -A "$rootfs_path" 2>/dev/null)" ]]; then
        log "ERROR" "根文件系统目录为空: $rootfs_path"
        return 1
    fi

    local file_count
    file_count=$(find "$rootfs_path" -type f 2>/dev/null | wc -l | tr -d ' ')
    log "INFO" "根文件系统路径校验通过: ${rootfs_path} (共 ${file_count} 个文件)"
}

# 校验磁盘空间
check_disk_space() {
    local target_dir="$1"
    local required_mb="$2"

    # 获取目标目录所在分区的可用空间 (KB -> MB)
    local available_kb
    available_kb=$(df -k "$target_dir" 2>/dev/null | awk 'NR==2 {print $4}')

    if [[ -z "$available_kb" ]]; then
        log "WARN" "无法获取磁盘空间信息，跳过磁盘检查"
        return 0
    fi

    local available_mb=$((available_kb / 1024))
    log "INFO" "目标分区可用空间: ${available_mb}MB (需要: ${required_mb}MB)"

    if [[ $available_mb -lt $required_mb ]]; then
        log "ERROR" "磁盘空间不足！可用: ${available_mb}MB，最低需要: ${required_mb}MB"
        return 1
    fi
}

# 估算所需磁盘空间（源目录大小的 1.5 倍 + 基础余量）
estimate_required_space() {
    local rootfs_path="$1"
    local size_kb
    size_kb=$(du -sk "$rootfs_path" 2>/dev/null | awk '{print $1}')
    if [[ -z "$size_kb" || "$size_kb" -eq 0 ]]; then
        echo "$((MIN_DISK_SPACE_MB * 1024))"  # 返回 KB
        return
    fi
    # 1.5 倍源大小 + 50MB 余量
    local required_kb=$(( size_kb * 3 / 2 + 50 * 1024 ))
    echo "$required_kb"
}

# --------------------------------- 核心逻辑 -----------------------------------

# 生成 OTA 包
create_ota_package() {
    local version="$1"
    local rootfs_path="$2"
    local output_dir="$3"

    local package_name="ota_${version}"
    local tar_file="${output_dir}/${package_name}.tar.gz"
    local md5_file="${output_dir}/${package_name}.md5"
    local manifest_file="${output_dir}/${package_name}_manifest.txt"

    # 创建临时工作目录
    TEMP_DIR="$(mktemp -d "${output_dir}/.ota_tmp_XXXXXX")"
    log "INFO" "创建临时目录: $TEMP_DIR"

    # 步骤 1: 复制根文件系统到临时目录
    log "INFO" "步骤 1/5: 复制根文件系统..."
    local staging_dir="${TEMP_DIR}/rootfs"
    mkdir -p "$staging_dir"

    if ! cp -a "$rootfs_path"/. "$staging_dir"/ 2>/dev/null; then
        log "ERROR" "复制根文件系统失败"
        return 1
    fi
    log "INFO" "根文件系统复制完成"

    # 步骤 2: 生成 manifest 文件
    log "INFO" "步骤 2/5: 生成 manifest 文件..."
    cat > "${TEMP_DIR}/manifest.txt" <<MANIFEST
# OTA Package Manifest
# Generated: $(date '+%Y-%m-%d %H:%M:%S')
version=${version}
source_path=${rootfs_path}
package_name=${package_name}
file_count=$(find "$staging_dir" -type f | wc -l | tr -d ' ')
dir_count=$(find "$staging_dir" -type d | wc -l | tr -d ' ')
total_size=$(du -sh "$staging_dir" 2>/dev/null | awk '{print $1}')
MANIFEST
    log "INFO" "Manifest 生成完成"

    # 步骤 3: 创建 tar.gz 压缩包
    log "INFO" "步骤 3/5: 创建 tar.gz 压缩包..."
    local tar_start
    tar_start=$(date +%s)

    if ! tar -czf "$tar_file" -C "$TEMP_DIR" . 2>>"$LOG_FILE"; then
        log "ERROR" "tar 压缩失败"
        return 1
    fi

    local tar_end
    tar_end=$(date +%s)
    local tar_duration=$(( tar_end - tar_start ))
    local tar_size
    tar_size=$(du -sh "$tar_file" | awk '{print $1}')
    log "INFO" "压缩完成: $tar_file (${tar_size}, 耗时 ${tar_duration}s)"

    # 步骤 4: 生成 MD5 校验文件
    log "INFO" "步骤 4/5: 生成 MD5 校验文件..."
    local md5_value
    if command -v md5sum &>/dev/null; then
        md5_value=$(md5sum "$tar_file" | awk '{print $1}')
    elif command -v md5 &>/dev/null; then
        md5_value=$(md5 -q "$tar_file")
    else
        log "ERROR" "系统中未找到 md5sum 或 md5 命令"
        return 1
    fi

    # 写入 MD5 文件（格式兼容 md5sum -c）
    echo "${md5_value}  ${package_name}.tar.gz" > "$md5_file"
    log "INFO" "MD5: ${md5_value}"

    # 步骤 5: 生成打包摘要
    log "INFO" "步骤 5/5: 生成打包摘要..."
    cp "${TEMP_DIR}/manifest.txt" "$manifest_file"
    {
        echo "compressed_size=${tar_size}"
        echo "md5=${md5_value}"
        echo "compress_duration=${tar_duration}s"
        echo "tar_file=${tar_file}"
        echo "md5_file=${md5_file}"
    } >> "$manifest_file"

    # 清理临时目录
    rm -rf "$TEMP_DIR"
    TEMP_DIR=""

    # 输出最终结果
    echo ""
    log "SUCCESS" "============================================"
    log "SUCCESS" "  OTA 升级包生成完成！"
    log "SUCCESS" "============================================"
    log "INFO" "  版本号:   $version"
    log "INFO" "  压缩包:   $tar_file"
    log "INFO" "  MD5文件:  $md5_file"
    log "INFO" "  Manifest: $manifest_file"
    log "INFO" "  包大小:   ${tar_size}"
    log "INFO" "  MD5:      ${md5_value}"
    log "INFO" "  日志:     $LOG_FILE"
    log "SUCCESS" "============================================"
}

# --------------------------------- 主函数 -------------------------------------

main() {
    # 参数数量检查
    if [[ $# -lt 2 || $# -gt 3 ]]; then
        usage
        log "ERROR" "参数数量错误: 期望 2-3 个参数，实际 $# 个"
        exit 1
    fi

    local version="$1"
    local rootfs_path="$2"
    local output_dir="${3:-$OUTPUT_DIR_DEFAULT}"

    # 初始化日志
    init_log
    log "INFO" "参数: 版本号=$version, 根文件系统=$rootfs_path, 输出目录=$output_dir"

    # 校验版本号
    validate_version "$version" || exit 1

    # 校验根文件系统路径
    validate_rootfs "$rootfs_path" || exit 1

    # 创建输出目录
    if [[ ! -d "$output_dir" ]]; then
        mkdir -p "$output_dir" || {
            log "ERROR" "无法创建输出目录: $output_dir"
            exit 1
        }
        log "INFO" "已创建输出目录: $output_dir"
    fi

    # 检查磁盘空间
    local required_kb
    required_kb=$(estimate_required_space "$rootfs_path")
    local required_mb=$((required_kb / 1024))
    if [[ $required_mb -lt $MIN_DISK_SPACE_MB ]]; then
        required_mb=$MIN_DISK_SPACE_MB
    fi
    check_disk_space "$output_dir" "$required_mb" || exit 1

    # 检查输出路径是否有同名文件
    local package_name="ota_${version}"
    if [[ -f "${output_dir}/${package_name}.tar.gz" ]]; then
        log "WARN" "已存在同名OTA包: ${output_dir}/${package_name}.tar.gz"
        log "WARN" "将覆盖已有文件"
    fi

    # 生成 OTA 包
    create_ota_package "$version" "$rootfs_path" "$output_dir" || exit 1

    log "INFO" "========== OTA Packager 完成 =========="
}

main "$@"
