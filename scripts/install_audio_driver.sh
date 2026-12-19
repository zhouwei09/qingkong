#!/usr/bin/env bash
# ==============================================================================
# 「轻控 1.2.0」CoreAudio HAL 虚拟扬声器与麦克风驱动安装 / 卸载脚本
# 用法:
#   sudo bash scripts/install_audio_driver.sh            # 安装并重载 coreaudiod
#   sudo bash scripts/install_audio_driver.sh --uninstall # 卸载并重载 coreaudiod
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
SRC_DRIVER="$ROOT_DIR/build/QingKongAudio.driver"
DEST_DIR="/Library/Audio/Plug-Ins/HAL"
DEST_DRIVER="$DEST_DIR/QingKongAudio.driver"

ACTION="install"
for arg in "$@"; do
    case "$arg" in
        --uninstall)
            ACTION="uninstall"
            ;;
        -h|--help)
            sed -n '2,8p' "$0"
            exit 0
            ;;
        *)
            echo "未知参数: $arg" >&2
            exit 2
            ;;
    esac
done

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    echo "错误: 请使用 sudo 运行此脚本：" >&2
    echo "  sudo bash $0 $*" >&2
    exit 1
fi

if [[ "$ACTION" == "uninstall" ]]; then
    echo "[HAL] 正在卸载 $DEST_DRIVER ..."
    if [[ -d "$DEST_DRIVER" ]]; then
        rm -rf "$DEST_DRIVER"
        echo "[HAL] 已移除驱动包。"
    else
        echo "[HAL] 驱动未安装，跳过删除。"
    fi
    echo "[HAL] 正在重启系统音频服务 coreaudiod ..."
    launchctl kickstart -kp system/com.apple.audio.coreaudiod
    sleep 2
    echo "[HAL] 卸载完成。"
    exit 0
fi

if [[ ! -d "$SRC_DRIVER" ]]; then
    echo "错误: 未找到已编译驱动 $SRC_DRIVER" >&2
    echo "请先以普通用户运行: bash hal-audio/build_hal.sh" >&2
    exit 1
fi

echo "[HAL] 校验源驱动签名..."
codesign --verify --deep --strict "$SRC_DRIVER"

mkdir -p "$DEST_DIR"
echo "[HAL] 同步驱动至 $DEST_DRIVER ..."
rsync -a --delete "$SRC_DRIVER/" "$DEST_DRIVER/"

echo "[HAL] 设置权限 (root:wheel, 0755)..."
chown -R root:wheel "$DEST_DRIVER"
chmod -R 0755 "$DEST_DRIVER"

echo "[HAL] 复核已安装驱动签名..."
codesign --verify --deep --strict --verbose=2 "$DEST_DRIVER"

echo "[HAL] 重载 com.apple.audio.coreaudiod ..."
launchctl kickstart -kp system/com.apple.audio.coreaudiod
sleep 2

echo "[HAL] 校验系统音频设备枚举 (system_profiler SPAudioDataType):"
if system_profiler SPAudioDataType | grep -A 8 -E "QingKong Virtual (Speaker|Mic)"; then
    echo "[HAL] 驱动安装并激活成功！"
else
    echo "[HAL] 警告: 未在 SPAudioDataType 中检测到 QingKong 设备，请检查系统日志。" >&2
    exit 1
fi
