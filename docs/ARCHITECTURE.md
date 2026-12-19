# 「轻控 1.2.0」整体技术架构设计文档

> 版本：1.2.0（跨四端低延迟远程控制与虚拟副屏架构）
> 语言：简体中文
> 目标工作区：`/Volumes/2T/远程`

---

## 1. 设计目标与核心架构原则

「轻控 1.2.0」面向个人深度长期使用，致力于构建**局域网极低延迟（端到端玻璃到玻璃 4K120 / 高刷副屏）、零依赖离线可构建、四端原生一致体验**的跨端远程控制与副屏系统：

1. **双引擎并存兼容**：保留原有 Go/Pion WebRTC + Safari 网页零安装兼容模式（`Link/`），同时构建基于 Rust 共享内核（`rust/qingkong-core`）的原生 UDP 低延迟通道 **QKTP（QingKong Transport Protocol）**。
2. **零 CPU 拷贝编码管线**：Mac 端依托 `ScreenCaptureKit` + `IOSurface` + `VideoToolbox`（4K120 `420v`/硬件编码直通），Windows 端依托 DXGI Desktop Duplication + D3D11 + NVENC 零拷贝路径。
3. **免关 SIP 的专业级虚拟外设**：Mac 端通过私有 `CGVirtualDisplay` SPI 与用户态 CoreAudio `AudioServerPlugIn`（`QingKongAudio.driver`）实现完整副屏拓扑与无漏音虚拟扬声器/虚拟麦克风。
4. **跨端唯一共享内核（Single Source of Truth）**：协议、密码学、TOFU 配对、分块 FEC/NACK、可靠 ARQ 控制信道、Opus 音频与 ASRC 时钟漂移补偿全部下沉至 `rust/qingkong-core`，通过冻结的 C-ABI（`qingkong_core.h`）服务 macOS、iPadOS、Windows 与 Android（JNI）。

---

## 2. 目标仓库目录结构（Target Repository Layout）

```text
/Volumes/2T/远程/
├── .signing/                         # [保留] Secure Enclave 签名凭据（严禁破坏）
├── Signing/                          # [保留] 固定签名身份（leaf.sha1: 81276E4F...）与本地签名脚本
├── Vendor/                           # [保留] libopus.a (macOS 1.5.2), go1.27.5, deps.tar.gz, Notices.txt
├── Link/                             # [保留] Go 1.27.5 + Pion WebRTC + Safari Web 零安装兼容层
├── Sources/                          # [升级] Mac 宿主端 Swift/ObjC（轻控.app）
│   ├── Bridge.h                      # 桥接 link.h, opus.h, qingkong_core.h, CGVirtualDisplay SPI
│   ├── Info.plist                    # local.zhou.qingkong 权限配置
│   ├── Icon.swift / Availability.swift
│   ├── DisplayTopology.swift         # [新增] CGVirtualDisplay 三模式与拓扑/坐标恢复
│   ├── AudioBridge.swift             # [新增] HAL 虚拟音麦接管、断连/崩溃恢复、SCK 回退
│   ├── NativeSession.swift           # [新增] 接入 libqingkong_core.a 原生 QKTP 会话
│   ├── Media.swift                   # [升级] Step 0 4K120 VT 参数、虚拟屏采集、双通道输出
│   ├── Control.swift                 # [升级] 支持 targetDisplay 映射与 cache 立即失效
│   └── Main.swift                    # [升级] 原生/Web 双模式、副屏模式、音麦状态面板
├── hal-audio/                        # [新增] CoreAudio AudioServerPlugIn 虚拟音麦驱动
│   ├── Info.plist
│   ├── build_hal.sh
│   ├── src/
│   │   ├── asrc.h / asrc.c           # 无锁 SPSC 环形缓冲 + 停流静音门控 + PI-ASRC + AEC 延迟窗
│   │   └── QingKongAudioPlugin.c     # AudioServerPlugInDriverInterface 实现
│   └── tests/
│       └── hal_host_test.c           # 进程内 AudioServerPlugInHostInterface 环回与算法验证
├── rust/qingkong-core/               # [新增] 跨四端 Rust 共享内核
│   ├── Cargo.toml
│   ├── build.rs                      # 直接编译 vendored Opus C 源码（qk_opus_* 符号前缀隔离）
│   ├── .cargo/config.toml            # 离线 vendor 编译配置
│   ├── vendor/                       # cargo vendor 离线依赖 + Opus 1.5.2 C 源码
│   ├── include/
│   │   └── qingkong_core.h           # 冻结跨端 C-ABI 头文件
│   ├── src/
│   │   ├── lib.rs
│   │   ├── protocol.rs               # QKTP 线协议、Video 分片/重组、0x41 ReliableAck ARQ、Pacer
│   │   ├── crypto.rs                 # Ed25519 + X25519 + HKDF-SHA256 + ChaCha20-Poly1305 + 重放窗口
│   │   ├── fec.rs                    # 分块 GF(2^8) RS/XOR FEC + NACK 位图重传
│   │   ├── audio.rs                  # qk_opus_* 48kHz 音频管线 + Jitter Buffer + PI-ASRC
│   │   ├── pairing.rs                # TOFU TrustStore、secret HMAC 绑定、directConnect 策略
│   │   ├── transport.rs              # 非阻塞 UDP 多路复用引擎与无锁回调状态机
│   │   └── ffi.rs                    # C-ABI 与 Android JNI 导出
│   └── tests/
│       └── integration_tests.rs      # 端到端回环、加密、FEC/NACK、ReliableAck、ASRC、TOFU 测试
├── clients/
│   ├── ipados/                       # [新增] 原生 iPadOS 客户端（SwiftUI + Metal + VideoToolbox）
│   ├── windows/                      # [新增] 原生 Windows 客户端/宿主（C++20 + DXGI + NVENC + WASAPI）
│   └── android/                      # [新增] 原生 Android 客户端（Kotlin + MediaCodec + NDK AAudio + JNI）
├── benchmarks/                       # [新增] VideoToolbox 4K120 零 CPU 填充微基准与结果报告
├── docs/
│   └── ARCHITECTURE.md               # 本文档
├── scripts/
│   └── install_audio_driver.sh       # sudo 安装/重载 HAL 驱动至 /Library/Audio/Plug-Ins/HAL/
├── tests/                            # [新增] 1.2.0 升级自动化验收脚本
├── Tests/                            # [保留] 既有 Go/Swift 回归测试集
├── env.sh                            # 离线 Go + /Volumes/2T/dev/rust + /Volumes/2T/dev/android 环境
└── build.sh                          # 统一构建 rust staticlib + link.a + hal-audio + 轻控.app
```

---

## 3. QKTP 低延迟 UDP 传输协议设计

### 3.1 报文封装结构（16B AAD + AEAD + 16B Tag）

每个 UDP 数据报（明文分片上限 `1200 B`，叠加 `16 B` 明文头部与 `16 B` AEAD Tag 后总 UDP 负载 `<= 1232 B`，确保内网/IPv6/隧道 `1280 B` MTU 下不分片）采用统一帧格式：

```text
 0                   1                   2                   3
 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|         Magic = 0x514B ('QK') |Ver(4b)|Flg(4b)|  ChannelType  |
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|                        SessionID (u32, BE)                    |
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|                                                               |
+                        PacketSeq (u64, BE)                    +
|                                                               |
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|          AEAD ChaCha20-Poly1305 Ciphertext (<= 1200 B)        |
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|                     Poly1305 Auth Tag (16 B)                  |
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
```

精确的 16 字节固定明文头部（同时作为 ChaCha20-Poly1305 的 AAD 附加认证数据，全多字节字段统一采用网络大端序 `big-endian`）：

| 偏移 | 长度 | 字段 | 说明 |
| --- | --- | --- | --- |
| `0..2` | `2 B` | `Magic` | 固定 `0x514B`（`'QK'`） |
| `2..3` | `1 B` | `VerFlags` | 高 4 位为协议版本 `Ver = 1`；低 4 位为 `Flags`（`0x01`: `ENCRYPTED`, `0x02`: `KEYFRAME_HINT`, `0x04`: `URGENT`） |
| `3..4` | `1 B` | `ChannelType` | 通道类型枚举（见 3.2 节） |
| `4..8` | `4 B` | `SessionID` | 大端 `u32` 会话标识（Handshake 阶段可为 `0` 或协商 ID） |
| `8..16` | `8 B` | `PacketSeq` | 大端 `u64` 单调包序号 / Nonce 计数器 |

- 头部之后紧跟 `AEAD ChaCha20-Poly1305` 加密负载（明文握手包在未启用加密时可带 `Flags & 0x01 == 0`），末尾附带 `16 B` Poly1305 Auth Tag；Nonce 为 96-bit：`[direction_byte (1B) | 0x00,0x00,0x00 (3B) | PacketSeq (8B, big-endian)]`，彻底消除相同序号在上下行方向的 Nonce 重用风险。

### 3.2 全通道类型定义（含 `0x41 ReliableAck`）

| `ChannelType` | 名称 | 可靠性模型 | 负载格式与用途 |
| --- | --- | --- | --- |
| `0x01` | `Handshake` | 有限重试握手 | Ed25519/X25519 密钥交换、挑战随机数、HMAC 配对绑定 |
| `0x02` | `Keepalive` | 不可靠实时 | 双向 RTT 探测（`tx_ts_us: u64`, `echo_ts_us: u64`）与保活 |
| `0x10` | `VideoSlice` | 半可靠（FEC+NACK） | 单个 `<= 1200 B` 视频分片，含分块 FEC 索引元数据 |
| `0x11` | `VideoFecParity` | 单向冗余 | 对应 `(frame_id, block_id)` 的 RS/XOR 校验分片 |
| `0x12` | `VideoNack` | 低延迟即时反馈 | 请求重传缺失分片位图 `missing_bitmap: u32` 及 PLI 关键帧请求标志 |
| `0x20` | `AudioDownlink` | 低延迟实时 | 宿主机 → 客户端 48kHz Opus 音频帧（20ms / 960 samples）+ `seq` + `pts_us` + `dtx_silence` |
| `0x21` | `AudioUplink` | 低延迟实时 | 客户端 → 宿主机 48kHz Opus 麦克风上行帧 |
| `0x30` | `InputEvent` | 高频低延迟 | 二进制键鼠、多点触控、Apple Pencil（坐标/压力/倾角/按钮/滚轮）事件 |
| `0x40` | `ControlJson` | **可靠有序 ARQ** | 携带 `reliable_seq: u32` 的 JSON 控制指令（分辨率/模式切换/状态同步） |
| `0x41` | `ReliableAck` | 控制反馈 | 携带 `cum_ack: u32`、`sack_bitmap: u64`、`rwnd: u32`，驱动 `0x40/0x50/0x60` 重传与背压 |
| `0x50` | `DetailPng` | **可靠有序 ARQ** | 携带 `reliable_seq: u32` 的静态区域无损 PNG 细节补强分块 |
| `0x60` | `FileTransfer` | **可靠有序 ARQ** | 携带 `reliable_seq: u32` 的 32 KiB 文件传输分块及元数据 |

### 3.3 拥塞控制与 Pacer
- 发送端维护基于目标码率与 RTT/丢包反馈的轻量级 Pacer，平滑突发关键帧（避免 4K 关键帧在单微秒内灌满 Wi-Fi 队列造成缓冲膨胀 Bufferbloat）。
- 当 NACK 频率或 `ReliableAck` RTO 表明链路拥塞时，引擎触发 `QK_EVENT_BITRATE_ADAPT` 通知上层下调 VideoToolbox 码率（最低保留清晰底线），恢复稳定后渐进回升。

---

## 4. 密码学、TOFU 信任存储与抗重放设计

### 4.1 身份与密钥协商
- **长期身份**：每台设备首次启动时在 `identity_dir_utf8` 下持久化一对 `Ed25519` 身份密钥，指纹由公钥 SHA-256 十六进制串生成（`qk_get_identity_fingerprint`）。
- **前向安全会话密钥**：每次连接双方生成全新临时 `X25519` 密钥对，经 `Ed25519` 对 `(ephem_pk || challenge || session_nonce)` 签名防中间人篡改后，通过 `HKDF-SHA256` 派生出独立的 `c2s_key`（客户端→宿主）与 `s2c_key`（宿主→客户端）两个 256-bit `ChaCha20-Poly1305` 密钥。

### 4.2 配对密钥绑定与 `allow_direct_connect` 策略
- **有码配对模式（`!allow_direct_connect` 或客户端携带非空 `secret_20`）**：
  - 双方在 `Handshake` 阶段必须计算并恒定时间校验：
    $$\text{MAC} = \text{HMAC-SHA256}(\text{key} = \text{secret\_20}, \text{msg} = \text{client\_ephem} \parallel \text{server\_ephem} \parallel \text{client\_ed25519\_pk} \parallel \text{server\_ed25519\_pk} \parallel \text{challenge})$$
  - 彻底阻断同网段未知设备抢先握手或中间人钉扎攻击。
- **局域网免码直连模式（`allow_direct_connect == true` 且客户端携带空密钥）**：
  - 仅在私有局域网来源地址下允许进入 TOFU（Trust On First Use）流程；
  - 若客户端公钥未在本地 TrustStore 中记录，引擎向宿主上层派发 `QK_EVENT_PEER_VERIFY_TOFU` 供确认并落盘信任；
  - 若同 IP 对应的对端 `Ed25519` 公钥发生突变（密钥钉扎冲突），强拦截并上报安全告警 `QK_EVENT_ERROR`。

### 4.3 2048-bit 滑动重放窗口
- 接收端为每条会话维护单调 `max_seq: u64` 与 `[u64; 32]`（共 `2048 bit`）滑动位图窗口；
- 先完成 `ChaCha20-Poly1305` Tag 校验（防止伪造序号推动窗口），再判定 `seq` 是否落入窗口且未置位，严拒重复包与滞后过老包。

---

## 5. 大帧分块 FEC、NACK 与可靠 ARQ 机制

### 5.1 4K120 分块系统 FEC（`block_id = frag_idx / 32`, `k <= 32`）
4K120 I 帧或复杂 P 帧单帧体积可达 `150 KiB – 400 KiB`，按 `<= 1200 B` 分片会产生 `125 – 340` 个 UDP 包，若整帧做单个 FEC 块不仅 Galois 域矩阵维度过大，且尾部丢包需等整帧收齐。因此设计**定界分块 FEC**：

- **源分片划分**：将一帧视频的 `frag_total` 个分片按每 32 片划分为一个独立 FEC 块：
  - `block_id = frag_idx / 32`（`u16`）
  - `frag_in_block = frag_idx % 32`（`0..31`）
  - `block_k = min(32, frag_total - block_id * 32)`（严格满足 `1 <= block_k <= 32`）
- **校验片生成（`0x11 VideoFecParity`）**：
  - 冗余度由 `cfg.fec_parity_pct` 决定（`m = ceil(block_k * pct / 100)`）；
  - 当 `m == 1` 时退化为零查表开销的纯 **XOR** 系统码；当 `m >= 2` 时采用系统化 **GF(2^8) Reed-Solomon（Cauchy/Vandermonde 矩阵）**，任意丢失 `<= m` 个分片均可原地解出，无需等待重传 RTT。

### 5.2 快速 NACK 位图重传
- 接收端重组器按 `(frame_id, block_id)` 跟踪 32-bit 到达位图；当高序号分片（或后续块/后续帧）抵达且当前块仍缺片超过轻微乱序容忍阈值（如 `2 ms` 或跨越 4 个包）且 FEC 无法补齐时，立即发送 `0x12 VideoNack(frame_id, block_id, missing_bitmap)`。
- 发送端环形保留最近 `N` 帧分片缓存，收到 NACK 后优先重传对应分片；若超出缓存窗口或连续丢帧，接收端在 NACK 中置位 `pli_requested = true`，触发编码端强制插入 IDR 关键帧（`QK_EVENT_KEYFRAME_REQUESTED`）。

### 5.3 有序可靠 ARQ（`0x40 / 0x50 / 0x60` + `0x41 ReliableAck`）
- 共享同一单调 `reliable_seq: u32`（或按消息序号顺序交付）机制：发送端维护滑动发送窗口、未确认队列与基于 SRTT/RTTVAR 的自适应 RTO 定时器；
- 接收端按序交付上层 `on_control` 回调，乱序到达的可靠包暂存重组队列，并周期性/事件驱动回传 `0x41 ReliableAck(cum_ack, sack_bitmap: u64, rwnd: u32)`；
- 当 `rwnd` 收缩或未确认队列达到水位上限时，对大文件（`0x60` 32 KiB 块）和细节 PNG（`0x50`）施加发送背压，避免挤占音视频实时带宽。

---

## 6. 音频管线：符号隔离 Opus、Jitter Buffer 与 PI-ASRC

### 6.1 `qk_opus_*` 编译期符号隔离
- 原仓库 `Vendor/opus/libopus.a` 仅含 macOS arm64 静态库且继续被旧 `Sources/Media.swift` / `Tests/bench.sh` 链接。
- `rust/qingkong-core/build.rs` 使用 `cc` crate 直接编译随仓库 vendored 的 Opus 1.5.2 C 源码（零外部 `cmake`/autotools 依赖），并通过编译器宏定义与前缀映射头文件将全部 Opus 公开符号重命名为 **`qk_opus_*`**（例如 `qk_opus_encoder_create`、`qk_opus_encode_float`、`qk_opus_decoder_create`、`qk_opus_decode_float`）。
- 彻底消除与 `Vendor/opus/libopus.a` 的 `_opus_*` 重复符号冲突，同时支持 macOS、iOS、Android NDK、Windows 四端统一离线交叉编译。

### 6.2 48kHz 帧切分、Jitter Buffer 与 PI-ASRC（`±5000 PPM`）
- **任意块大小输入适配**：`qk_send_audio_pcm` 允许调用方传入任意 `frames` 长度的 `48000 Hz` 立体声 `Float32` 交错 PCM，内部无额外锁争用的残留 FIFO 自动凑齐 `960 samples`（`20 ms`）送入 Opus 编码（开启 Inband FEC 与 DTX 静音抑制）。
- **自适应 Jitter Buffer**：接收端以 `cfg.target_audio_jitter_ms` 为目标水位（如 `20–40 ms`），利用 Opus 序列号识别丢包并自动触发 Opus PLC（Packet Loss Concealment）或带内 FEC 恢复。
- **PI 控制器驱动的三次插值 ASRC**：发送端与接收端硬件晶振存在几十至上千 PPM 时钟漂移，长期运行必然产生周期性爆音或延迟累积。内核与 HAL 插件均采用**比例-积分（PI）缓冲水位控制器**：
  - 实时测量环形缓冲实际填充度与目标水位的误差 $e(t)$ 及积分项 $\int e(t)dt$，输出重采样步进微调量（限幅 **`±5000 PPM`**）；
  - 音频采样通过 4 点 Catmull-Rom / 三次 Hermite 插值实现连续无卡顿变速播放/采集，保障数小时连续使用零漂移、零爆音。

---

## 7. CoreAudio `AudioServerPlugIn` HAL 驱动架构（免关 SIP）

### 7.1 沙盒与安装模型
- 系统允许将用户态 `AudioServerPlugIn` Bundle 安装至 `/Library/Audio/Plug-Ins/HAL/QingKongAudio.driver`（无需关闭 SIP）。
- `coreaudiod` 以受限用户 `_coreaudiod` 隔离加载插件。插件不得依赖宿主机 App 进程间 Mach 端口或私有共享文件；宿主机 App（`Sources/AudioBridge.swift`）与系统音频应用完全通过标准 CoreAudio 设备流与 Device 自定义属性进行隔离通信。

### 7.2 双虚拟设备 + 隐藏环回端点拓扑

```text
  [macOS 其他应用 / 系统默认输出]
               │  (系统混音输出)
               ▼
  ┌─────────────────────────────────┐
  │ QingKong Virtual Speaker (可见) │ ◄── 本地物理扬声器自动静音不漏音
  │  2ch 48kHz Float32 Output       │
  └──────────────┬──────────────────┘
                 │  无锁 SPSC Ring + 停流静音门控 (>20ms 归零)
                 │  + 20-200ms Far-End AEC 能量包络记录
                 ▼
  ┌─────────────────────────────────┐
  │ QingKong Speaker Tap (隐藏)     │ ──► 轻控 App 采集并编码下发客户端
  │  kAudioDevicePropertyIsHidden=1 │
  └─────────────────────────────────┘

  ┌─────────────────────────────────┐
  │ QingKong Mic Feed (隐藏)        │ ◄── 轻控 App 写入客户端上传的麦克风 PCM
  │  kAudioDevicePropertyIsHidden=1 │
  └──────────────┬──────────────────┘
                 │  统一单调时钟 + PI-ASRC (±5000 PPM)
                 │  + 1ch/2ch 均值下混 + 远端回声延迟门控
                 ▼
  ┌─────────────────────────────────┐
  │ QingKong Virtual Mic (可见)     │ ──► 供会议软件 / 录音 App 采集
  │  1ch / 2ch 48kHz Float32 Input  │
  └─────────────────────────────────┘
```

### 7.3 实时线程安全、停流门控与 AEC 延迟包络
1. **统一单调时钟**：`Speaker`/`Tap` 与 `Mic`/`Feed` 共享 `mach_absolute_time` 时钟锚点（`GetZeroTimeStamp` 返回严格对齐周期的 HostTime 与 SampleTime）。
2. **停流静音门控（Anti-Loopback Tail）**：当 `Speaker` 未处于 `StartIO` 状态，或距离最近一次 `WriteMix` 超过 **`20 ms`** 时，`Tap` 的 `ReadInput` 强制输出全 `0.0f` 静音帧，杜绝停止播放后循环重读缓冲区尾部旧声波。
3. **RT 线程零分配/无锁与 Device 属性挂载**：
   - `DoIOOperation` / `GetZeroTimeStamp` 严禁 `malloc`、加锁及 `CFPropertyList` 解析；
   - 自定义属性 `'qkSt'`（只读运行态字典）与 `'qkAc'`（读写 AEC 配置字典）通过 `kAudioObjectPropertyCustomPropertyInfoList` 直接挂载于 **Device 对象**（不依赖已弃用接口），`SetPropertyData` 在非实时控制线程完成解析后以原子变量发布至 RT 线程。
4. **远端参考延迟 AEC 包络**：针对远程桌面音频路径「Mac 输出 → 网络下发 → iPad/客户端外放 → 声学回传麦克风 → 网络回传」总计 **`20–200 ms`** 的远端延迟，插件在共享环回上下文中按时间片维护覆盖 `20–200 ms` 跨度的 Far-End RMS 能量包络环形窗，对满足高回声相关窗口的 Mic 上行信号执行平滑衰减/门控，避免远端外放产生啸叫回声。
5. **默认输出接管与崩溃自愈**：`Sources/AudioBridge.swift` 在切至 `QingKong Virtual Speaker` 前，先将原 `DefaultOutput` 与 `DefaultSystemOutput` 的 `DeviceUID` 持久化至 `UserDefaults`；断连、`StopHost()`、`applicationWillTerminate` 及异常重启自检时自动恢复原设备；若用户尚未通过 `sudo scripts/install_audio_driver.sh` 安装驱动，无缝回退至 `ScreenCaptureKit` 音频捕获。

---

## 8. `CGVirtualDisplay` 三模式与拓扑恢复架构

`Sources/DisplayTopology.swift` 对虚拟副屏实现三大模式解耦：

1. **`mirror`（镜像模式）**：
   - 创建匹配客户端比例的 `CGVirtualDisplay`，通过单一 `CGBeginDisplayConfiguration` / `CGCompleteDisplayConfiguration(.forSession)` 事务令物理主屏镜像虚拟屏（与既有行为一致），兼容快速镜像使用场景。
2. **`extended`（独立扩展副屏模式）**：
   - 彻底移除 `< 3%` 宽高比跳过逻辑，**禁止**调用 `CGConfigureDisplayMirrorOfDisplay`；
   - 通过 `CGConfigureDisplayOrigin` 将虚拟屏置于物理屏右侧或独立偏移坐标，Mac 本机保留独立工作区，客户端仅采集 `virtualDisplayID` 并通过 `InputRouter.setDisplay(virtualDisplayID)` 将远程键鼠/触控精确映射到扩展屏坐标系。
3. **`headlessPrimary`（无头主屏解耦模式）**：
   - 同样禁用宽高比跳过；在同一显示配置事务内，若存在占着 `(0, 0)` 原点的物理屏幕，先将物理屏移至非重叠坐标（如 `(virtualW, 0)`），再将 `virtualDisplayID` 置于 `(0, 0)` 成为主显示器（配合 `PrivacyCurtain` 遮罩物理屏防窥）。
4. **拓扑双保存与输入缓存立即失效**：
   - 切换模式前同时保存每块物理显示器的原 `CGDisplayMode` 与 `CGDisplayBounds(id).origin`，断连/退出时事务内完整恢复分辨率与物理排布坐标；
   - 任意拓扑或目标屏变化及 `InputRouter.resetControl()` 时立即调用 `Control.invalidateDisplayCache()`（将 `cachedBoundsAt = -Double.infinity`），消除 1 秒陈旧坐标误点。

---

## 9. 四端原生客户端与 Safari 兼容架构

| 平台 | 采集 / 渲染 / 解码技术栈 | 音频与外设策略 | 与共享内核对接方式 |
| --- | --- | --- | --- |
| **macOS (Host)** | `ScreenCaptureKit` + `VideoToolbox` (HEVC 4K120 `420v`) + `CGVirtualDisplay` | `QingKongAudio.driver`（未安装时平滑回退 SCK 音频） | Swift/ObjC Bridging 链接 `libqingkong_core.a` + `liblink.a` |
| **iPadOS (Client)** | SwiftUI + `Metal` (`CVMetalTextureCache` 零拷贝直渲) + `VideoToolbox` (`VTDecompressionSession`) | `AVAudioEngine` 播放下行 + 麦克风采集上行 | `CoreSession.swift` 通过 `qingkong_core.h` 调用 `libqingkong_core.a` |
| **Windows (Host/Client)** | C++20 + DXGI Desktop Duplication / D3D11 + NVENC / D3D11 渲染 + `SendInput` | WASAPI 独占/共享采集与播放 + 用户态检测 `IddCx` 虚拟屏与虚拟音频驱动（附 WDK 契约） | CMake 链接 `qingkong_core.h` / `qingkong_core.lib` |
| **Android (Client)** | Kotlin + `MediaCodec` (`Surface` 直出低延迟解码) + 多点触控/键鼠手势转换 | NDK 原生 **`<aaudio/AAudio.h>`** 低延迟播放与麦克风采集（零外部 AAR 依赖） | `qingkong_jni.cpp` 桥接 Kotlin 与 `libqingkong_core.a` |
| **Safari (Web Fallback)** | 保留 `Link/`（Go + Pion WebRTC + `Link/Web/`） | WebAudio / Opus | 宿主端并存 WebRTC 端口，无需在客户端安装 App 即可应急访问 |

---

## 10. Apple M4 VideoToolbox 4K120 微基准核心发现（实测摘要）

> 详细测试矩阵与全量实测数据见 `benchmarks/RESULTS_M4_4K120.md`。

在当前 Apple M4（10 核 CPU，`macOS 26.7`）上运行零 CPU 填充微基准（`bash benchmarks/run_vt_bench.sh`）得到以下确定性工程结论：

1. **硬件单引擎像素吞吐天花板 ≈ `900 MPix/s`**：
   - **`2752×2064`（iPad Pro 13" M4 原生分辨率，`5.68 MPix`）**：无节流极限 **`153.3 FPS`**；120 FPS 定频实测稳定 **`120.0 FPS`**、`DropVT=0`、`SkipIF=0`、提交到回调延迟 **`P50 = 7.52–7.62 ms`**、**`P95 = 7.87–8.04 ms`**，CPU 仅 **`5.3%–5.7%`**。
   - **`3840×2160`（标准 4K，`8.29 MPix`）**：无论全屏高熵变化（`109.1 FPS`）还是局部桌面运动（`108.3 FPS`），硬件单引擎极限均为 **`108.3–109.1 FPS`**。因此若对原生 4K 强行以 `120 FPS` 推帧，会导致 `inFlight` 排队膨胀（`IF=6` 时 `P50` 升至 `49.1 ms`）；工程上采取两档最优策略：**`<= 6.8 MPix` 直跑 120Hz（`P50 < 8.5 ms`）**，全 **`3840×2160`** 建议以 **`90–100 FPS`** 或 **`~6.8 MPix` 缩放** 保持零排队低延迟。
2. **必须规避的 VideoToolbox 属性陷阱**：
   - **HEVC 严禁开启 `EnableLowLatencyRateControl`**：开启后 `PrioritizeEncodingSpeedOverQuality` 返回 `-12900`，且 HEVC 吞吐腰斩（`3840×2160` 跌至 `53.0 FPS`，`2752×2064` 跌至 `75.7 FPS`）。
   - **`PrioritizeEncodingSpeedOverQuality = true` 必开**：关闭后 4K HEVC 从 `108.5 FPS` 跌至 `58.8 FPS`。
   - **`MaxFrameDelayCount` 在 M4 HEVC 返回 `-12900`**：初始化不可因该返回值报错中止。
3. **`420v` 与码率档位突破**：
   - `420v` 比 `BGRA` 延迟低 `2.4 ms`、CPU 与 RSS 减半；H.264 在 4K/`2752×2064` 下仅 `60.8`/`86.9 FPS` 且开启 `LLRC` 会 100% 丢帧，**高刷必选 HEVC**。
   - 原生 QKTP 模式将码率范围从旧版 `4–60 Mbps` 扩展至 **`4–120 Mbps`**（实测 `25–120 Mbps` 档位在 `2752×2064 @ 120 FPS` 下均稳定 0 丢帧）。
