#!/usr/bin/env bash
# ==============================================================================
# 「轻控 1.2.0」全链路验收矩阵脚本 (SPEC.md §5)
# 用法:
#   bash tests/verify_all_1_2.sh              # 运行全部构建/单测/回归（静态核验 Bench 文档）
#   bash tests/verify_all_1_2.sh --run-bench  # 额外实测 VideoToolbox 4K120 微基准
# ==============================================================================
set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

RUN_BENCH=0
for arg in "$@"; do
    case "$arg" in
        --run-bench)
            RUN_BENCH=1
            ;;
        -h|--help)
            sed -n '2,7p' "$0"
            exit 0
            ;;
        *)
            echo "未知参数: $arg" >&2
            exit 2
            ;;
    esac
done

mkdir -p build/tmp Tests/Logs/verify_1_2
LOG_DIR="$ROOT_DIR/Tests/Logs/verify_1_2"
RUN_TMP="$(mktemp -d "$ROOT_DIR/build/tmp/verify_all_1_2.XXXXXX")"
cleanup() {
    rm -rf "$RUN_TMP"
}
trap cleanup EXIT

PASS_COUNT=0
FAIL_COUNT=0
SKIP_SUDO_COUNT=0
SKIP_OPT_COUNT=0

RESULTS_NAMES=()
RESULTS_STATUS=()
RESULTS_DURATION=()
RESULTS_EXIT=()
RESULTS_NOTE=()

WALL_START=$(python3 - <<'PY'
import time; print(f"{time.clock_gettime(time.CLOCK_MONOTONIC):.3f}")
PY
)

snapshot_env_state() {
    local out_file="$1"
    python3 - "$out_file" <<'PY'
import subprocess, json, re, sys

def run(cmd):
    return subprocess.check_output(cmd, text=True, stderr=subprocess.STDOUT)

sp = run(["system_profiler", "SPDisplaysDataType", "SPAudioDataType"])
displays = re.findall(r'^\s{8}([^:\n]+):\s*$', sp, re.M)
def_out = None
sys_out = None
cur_dev = None
for line in sp.splitlines():
    m = re.match(r'^\s{8}([^:\n]+):\s*$', line)
    if m:
        cur_dev = m.group(1)
    if "Default Output Device: Yes" in line:
        def_out = cur_dev
    if "Default System Output Device: Yes" in line:
        sys_out = cur_dev

ps_out = run(["pgrep", "-fl", "QingKong|轻控|vt_4k120_bench"]) if False else ""
try:
    ps_out = subprocess.check_output(["pgrep", "-fl", "QingKong|轻控|vt_4k120_bench"], text=True)
except subprocess.CalledProcessError:
    ps_out = ""

data = {
    "default_output": def_out,
    "default_system_output": sys_out,
    "sp_displays_audio": sp,
    "procs": [l for l in ps_out.splitlines() if l.strip()],
}
with open(sys.argv[1], "w") as f:
    json.dump(data, f, ensure_ascii=False, indent=2)
PY
}

record_result() {
    local name="$1"
    local status="$2"
    local duration="$3"
    local exit_code="$4"
    local note="$5"

    RESULTS_NAMES+=("$name")
    RESULTS_STATUS+=("$status")
    RESULTS_DURATION+=("$duration")
    RESULTS_EXIT+=("$exit_code")
    RESULTS_NOTE+=("$note")

    case "$status" in
        PASS) PASS_COUNT=$((PASS_COUNT + 1)) ;;
        FAIL) FAIL_COUNT=$((FAIL_COUNT + 1)) ;;
        SKIPPED-NEEDS-SUDO) SKIP_SUDO_COUNT=$((SKIP_SUDO_COUNT + 1)) ;;
        SKIPPED) SKIP_OPT_COUNT=$((SKIP_OPT_COUNT + 1)) ;;
    esac
    printf '[%-17s] (%6ss, rc=%s) %s — %s\n' "$status" "$duration" "$exit_code" "$name" "$note"
}

run_step() {
    local id="$1"
    local name="$2"
    local cmd="$3"
    local log_file="$LOG_DIR/${id}.log"

    echo ""
    echo "----------------------------------------------------------------------"
    echo "[RUN][$id] $name"
    echo "Command: $cmd"
    echo "----------------------------------------------------------------------"

    local t0 t1 dur rc
    t0=$(python3 -c 'import time; print(f"{time.clock_gettime(time.CLOCK_MONOTONIC):.3f}")')
    set +e
    bash -euo pipefail -c "$cmd" 2>&1 | tee "$log_file"
    rc=${PIPESTATUS[0]}
    set -e
    t1=$(python3 -c 'import time; print(f"{time.clock_gettime(time.CLOCK_MONOTONIC):.3f}")')
    dur=$(python3 -c "print(f'{float($t1)-float($t0):.2f}')")

    if [[ $rc -eq 0 ]]; then
        record_result "$name" "PASS" "$dur" "$rc" "log=${log_file#$ROOT_DIR/}"
    else
        record_result "$name" "FAIL" "$dur" "$rc" "see ${log_file#$ROOT_DIR/}"
    fi
}

echo "======================================================================"
echo "「轻控 1.2.0」全链路验收矩阵 (tests/verify_all_1_2.sh)"
echo "工作区: $ROOT_DIR | --run-bench=$RUN_BENCH"
echo "======================================================================"

STATE_BEFORE="$RUN_TMP/state_before.json"
STATE_AFTER="$RUN_TMP/state_after.json"
snapshot_env_state "$STATE_BEFORE"

# 1. Step 0 文档与基准报告校验
run_step "01_step0_docs" "Step 0: 架构文档与 4K120 报告静态核验" '
test -f docs/ARCHITECTURE.md
test -f benchmarks/RESULTS_M4_4K120.md
test -f benchmarks/vt_4k120_bench.swift
test -x benchmarks/run_vt_bench.sh
python3 - << "PY"
from pathlib import Path
arch = Path("docs/ARCHITECTURE.md").read_text(encoding="utf-8")
for kw in [
    "目录结构", "QKTP", "0x41", "ReliableAck", "ChaCha20-Poly1305",
    "Ed25519", "X25519", "HKDF-SHA256", "TOFU", "2048",
    "VideoFecParity", "VideoNack", "qk_opus_", "ASRC",
    "AudioServerPlugIn", "QingKongAudio.driver", "CGVirtualDisplay", "headlessPrimary"
]:
    assert kw in arch, f"docs/ARCHITECTURE.md missing required section/keyword: {kw}"

res = Path("benchmarks/RESULTS_M4_4K120.md").read_text(encoding="utf-8")
for kw in ["3840×2160", "2752×2064", "P50", "P95", "Mbps", "-12900", "HEVC"]:
    assert kw in res, f"benchmarks/RESULTS_M4_4K120.md missing required metric/keyword: {kw}"
print("PASS: docs/ARCHITECTURE.md and benchmarks/RESULTS_M4_4K120.md verified.")
PY
'

# 2. Step 0 VideoToolbox 4K120 微基准（--run-bench 时实测）
if [[ $RUN_BENCH -eq 1 ]]; then
    run_step "02_vt_4k120_bench" "Step 0: VideoToolbox 4K120 零 CPU 填充微基准实测" '
bash benchmarks/run_vt_bench.sh
python3 - << "PY"
from pathlib import Path
log = Path("build/vt_4k120_latest.log").read_text(encoding="utf-8")
assert "3840x2160" in log, "Missing 3840x2160 benchmark cases"
assert "2752x2064" in log, "Missing 2752x2064 benchmark cases"
assert "=== Benchmark Complete ===" in log, "Benchmark did not reach === Benchmark Complete ==="
assert "iPad120_HEVC_IF6_65M" in log and "DropVT=0" in log, "Missing 2752x2064 120Hz DropVT=0 case"
print("PASS: vt_4k120_bench completed and recorded 3840x2160 & 2752x2064 metrics.")
PY
'
else
    record_result "Step 0: VideoToolbox 4K120 零 CPU 填充微基准实测" "SKIPPED" "0.00" "0" "未指定 --run-bench，跳过重测（可加 --run-bench 复测）"
fi

# 3. Step 1 CoreAudio HAL 驱动编译 + 进程内宿主测试
run_step "03_hal_audio" "Step 1: CoreAudio HAL 驱动编译与进程内环回测试" '
bash hal-audio/build_hal.sh
codesign --verify --deep --strict --verbose=2 build/QingKongAudio.driver
./build/hal_host_test
'

# 4. Step 2 Rust 共享内核离线全量测试 + Opus 符号隔离检查
run_step "04_rust_core" "Step 2: Rust qingkong-core 离线编译测试与 qk_opus_* 符号隔离" '
source env.sh
(cd rust/qingkong-core && cargo test --offline --all-targets)
(cd rust/qingkong-core && cargo build --release --offline)
LIB="rust/qingkong-core/target/release/libqingkong_core.a"
test -f "$LIB"
python3 - "$LIB" << "PY"
import re, subprocess, sys
lib = sys.argv[1]
p = subprocess.run(["nm", "-g", lib], capture_output=True, text=True)
assert "_qk_opus_encoder_create" in p.stdout, "Missing _qk_opus_encoder_create in libqingkong_core.a"
bad = [l for l in p.stdout.splitlines() if re.search(r"\s+[TS]\s+_opus_", l)]
assert not bad, f"Found unprefixed global _opus_* symbols: {bad}"
print("PASS: libqingkong_core.a exposes _qk_opus_* and zero bare _opus_* symbols.")
PY
'

# 5. Step 1+3 Mac 宿主端构建 + 固定签名连续性 + verify_step1_mac.sh
run_step "05_mac_host" "Step 1+3: Mac 宿主构建、固定签名身份验证与 verify_step1_mac" '
source env.sh
bash build.sh

# 验证固定证书指纹、Bundle ID 与 codesign 严格校验
codesign --verify --deep --strict --verbose=2 "轻控.app"
EXPECTED_LEAF="$(tr "[:upper:]" "[:lower:]" < Signing/leaf.sha1)"
DESIGNATED="$(codesign -d -r- "轻控.app" 2>&1 | sed -n "s/^designated => //p")"
[[ "$DESIGNATED" == *"certificate leaf = H\"$EXPECTED_LEAF\""* ]]
BUNDLE_ID="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "轻控.app/Contents/Info.plist")"
[[ "$BUNDLE_ID" == "local.zhou.qingkong" ]]

# 用临时重签的不同 CDHash 副本真实执行 Tests/identity.sh（Tests/identity.sh 要求前后 CDHash 不同且共用同一 leaf.sha1）
ID_STAGE="$(mktemp -d "$PWD/build/tmp/id_check.XXXXXX")"
trap "rm -rf \"$ID_STAGE\"" EXIT
/usr/bin/rsync -a "轻控.app/" "$ID_STAGE/轻控.app/"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion 1.2.0-idcheck" "$ID_STAGE/轻控.app/Contents/Info.plist"
bash Signing/sign.sh "$ID_STAGE/轻控.app"
bash Tests/identity.sh "$ID_STAGE/轻控.app"
rm -rf "$ID_STAGE"

bash tests/verify_step1_mac.sh
'

# 6. Step 3 iPadOS 原生客户端（Mac Catalyst + Darwin 真实 FFI）
run_step "06_ipados" "Step 3: iPadOS 客户端 Catalyst 构建测试与 Darwin FFI 实测" '
bash clients/ipados/build_catalyst_test.sh
'

# 7. Step 3 Windows 原生工程语法与结构检查
run_step "07_windows" "Step 3: Windows C++20 用户态工程语法与契约检查" '
bash clients/windows/tests/check_syntax.sh
'

# 8. Step 3 Android 原生工程 NDK 实编译与 Gradle/Kotlin 校验
run_step "08_android" "Step 3: Android NDK 23.2 (AAudio+JNI) 离线编译与结构校验" '
bash clients/android/check_android.sh
'

# 9. 既有回归测试兼容性（unit / bench / cadence / icon / preview）
run_step "09_legacy_regression" "既有回归: unit.sh + bench.sh + cadence + Icon.swift + preview.sh" '
bash Tests/unit.sh
bash Tests/bench.sh
build/bench cadence | tee Tests/Logs/cadence.log
swift Sources/Icon.swift
bash Tests/preview.sh
'

# 10. 系统级 CoreAudio HAL 安装与枚举状态检查（诚实判定）
echo ""
echo "----------------------------------------------------------------------"
echo "[CHECK][10_sys_hal] 系统级 CoreAudio HAL 安装与枚举状态"
echo "----------------------------------------------------------------------"
t0=$(python3 -c 'import time; print(f"{time.clock_gettime(time.CLOCK_MONOTONIC):.3f}")')
SYS_HAL_LOG="$LOG_DIR/10_sys_hal.log"
if [[ -d "/Library/Audio/Plug-Ins/HAL/QingKongAudio.driver" ]]; then
    if system_profiler SPAudioDataType | tee "$SYS_HAL_LOG" | grep -q "QingKong Virtual Speaker" && grep -q "QingKong Virtual Mic" "$SYS_HAL_LOG"; then
        t1=$(python3 -c 'import time; print(f"{time.clock_gettime(time.CLOCK_MONOTONIC):.3f}")')
        dur=$(python3 -c "print(f'{float($t1)-float($t0):.2f}')")
        record_result "系统级 CoreAudio HAL 驱动加载枚举" "PASS" "$dur" "0" "QingKongAudio.driver 已安装且已枚举 Speaker/Mic"
    else
        t1=$(python3 -c 'import time; print(f"{time.clock_gettime(time.CLOCK_MONOTONIC):.3f}")')
        dur=$(python3 -c "print(f'{float($t1)-float($t0):.2f}')")
        record_result "系统级 CoreAudio HAL 驱动加载枚举" "FAIL" "$dur" "1" "驱动已存在于 /Library/Audio/Plug-Ins/HAL/ 但未被 coreaudiod 枚举，请执行 sudo bash scripts/install_audio_driver.sh"
    fi
else
    echo "[SKIPPED-NEEDS-SUDO] /Library/Audio/Plug-Ins/HAL/QingKongAudio.driver 未安装（需要 sudo 权限）。" | tee "$SYS_HAL_LOG"
    echo "请手动执行: sudo bash scripts/install_audio_driver.sh" | tee -a "$SYS_HAL_LOG"
    t1=$(python3 -c 'import time; print(f"{time.clock_gettime(time.CLOCK_MONOTONIC):.3f}")')
    dur=$(python3 -c "print(f'{float($t1)-float($t0):.2f}')")
    record_result "系统级 CoreAudio HAL 驱动加载枚举" "SKIPPED-NEEDS-SUDO" "$dur" "0" "需手动执行 sudo bash scripts/install_audio_driver.sh 安装并重载 coreaudiod"
fi

# 11. 清理与环境洁净核查（确保无残留虚拟屏、测试进程或被修改的默认音频设备）
snapshot_env_state "$STATE_AFTER"
export STATE_BEFORE STATE_AFTER
run_step "11_cleanliness" "环境洁净核查: 无残留虚拟屏 / 进程 / 音频路由污染" '
python3 - "$STATE_BEFORE" "$STATE_AFTER" << "PY"
import json, os, re, subprocess, sys

before = json.load(open(sys.argv[1]))
after = json.load(open(sys.argv[2]))

b_out = before.get("default_output")
a_out = after.get("default_output")
assert b_out == a_out, f"Default output changed: {b_out} -> {a_out}"

b_sys = before.get("default_system_output")
a_sys = after.get("default_system_output")
assert b_sys == a_sys, f"Default system output changed: {b_sys} -> {a_sys}"

displays_only = subprocess.check_output(["system_profiler", "SPDisplaysDataType"], text=True)
assert "QingKong" not in displays_only and "Virtual Display" not in displays_only, (
    f"Leftover virtual display found in SPDisplaysDataType:\n{displays_only}"
)

disp_before = re.findall(r"Online: Yes", before["sp_displays_audio"])
disp_after = re.findall(r"Online: Yes", after["sp_displays_audio"])
assert len(disp_before) == len(disp_after), (
    f"Online display count changed: {len(disp_before)} -> {len(disp_after)}"
)
procs = after.get("procs", [])
assert len(procs) == 0, f"Leftover processes detected: {procs}"
print(f"PASS: Environment clean (default_output={a_out!r}, displays={len(disp_after)}, leftover_procs=0)")
PY
'

WALL_END=$(python3 -c 'import time; print(f"{time.clock_gettime(time.CLOCK_MONOTONIC):.3f}")')
WALL_TOTAL=$(python3 -c "print(f'{float($WALL_END)-float($WALL_START):.2f}')")

echo ""
echo "======================================================================"
echo "「轻控 1.2.0」全链路验收汇总 (总耗时: ${WALL_TOTAL}s)"
echo "======================================================================"
printf '%-50s | %-18s | %-7s | %-4s | %s\n' "检查项" "状态" "耗时(s)" "RC" "说明"
printf '%s\n' "------------------------------------------------------------------------------------------------------------------------"
for i in "${!RESULTS_NAMES[@]}"; do
    printf '%-50s | %-18s | %7s | %4s | %s\n' \
        "${RESULTS_NAMES[$i]}" "${RESULTS_STATUS[$i]}" "${RESULTS_DURATION[$i]}" "${RESULTS_EXIT[$i]}" "${RESULTS_NOTE[$i]}"
done
echo "------------------------------------------------------------------------------------------------------------------------"
echo "统计: PASS=$PASS_COUNT, FAIL=$FAIL_COUNT, SKIPPED-NEEDS-SUDO=$SKIP_SUDO_COUNT, SKIPPED=$SKIP_OPT_COUNT, TOTAL=${#RESULTS_NAMES[@]}"

if [[ $FAIL_COUNT -ne 0 ]]; then
    echo "FINAL RESULT: FAIL ($FAIL_COUNT failed)"
    exit 1
fi
echo "FINAL RESULT: PASS (with $SKIP_SUDO_COUNT SKIPPED-NEEDS-SUDO, $SKIP_OPT_COUNT SKIPPED)"
exit 0
