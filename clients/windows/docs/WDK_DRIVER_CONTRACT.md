# Windows WDK 驱动契约与用户态边界规范（轻控 1.2.0）

## 1. 架构边界总览

`clients/windows/` 的 CMake 工程 (`qingkong_windows.exe`) **严格属于 Windows 用户态应用程序**，仅链接标准 Windows SDK 用户态库（`d3d11`, `dxgi`, `d3d12`, `ws2_32`, `mmdevapi`, `ole32`, `user32`, `avrt`）及共享内核 `qingkong_core`。

虚拟显示与虚拟音频驱动本身需使用 **Windows Driver Kit (WDK)** 独立构建并签名安装（`IddCx` UMDF2 虚拟显示驱动 + `WaveRT/SysVAD` 虚拟音频驱动），不由用户态 `CMakeLists.txt` 直接编译 `.sys` / UMDF `.dll`。

```text
+-------------------------------------------------------------------+
| 用户态：qingkong_windows.exe (C++20 / CMake)                      |
|  - virtual_devices.cpp : 探测驱动端点、IOCTL 控制、WASAPI 切换/回退 |
|  - dxgi_capture.cpp    : DXGI Desktop Duplication 零拷贝抓屏       |
|  - nvenc_encoder.cpp   : NvEncodeAPI D3D11 纹理硬编码              |
|  - d3d_renderer.cpp    : D3D11/12 极低延迟可等待交换链渲染          |
|  - input_injector.cpp  : SendInput + TouchInjection               |
+------------------------+-----------------------+------------------+
                         | DeviceIoControl /     | WASAPI /
                         | EnumDisplayDevicesW   | IMMDeviceEnumerator
                         v                       v
+----------------------------------+   +----------------------------+
| WDK 驱动 1：IddCx 2.x UMDF2      |   | WDK 驱动 2：虚拟音频驱动     |
| QingKongIdd.dll + .inf           |   | QingKongAudio.sys + .inf   |
| - 暴露虚拟监视器 (EDID / 120Hz)   |   | - QingKong Virtual Speaker |
| - 镜像 / 扩展 / 无头主屏拓扑      |   | - QingKong Speaker Tap     |
| - SwapChain 帧直接送 DXGI Dupl   |   | - QingKong Virtual Mic     |
+----------------------------------+   +----------------------------+
```

---

## 2. IddCx UMDF2 虚拟显示驱动契约

### 2.1 设备标识与安装要求
- **驱动模型**：`IddCx` 1.4+ / 2.x (UMDF2, `WUDFRd.sys`)
- **设备接口 GUID (`GUID_DEVINTERFACE_QINGKONG_IDD`)**：
  `{7B5C2F1E-8D4A-4C9B-9E12-3A4F5B6C7D8F}`
- **Monitor / Adapter 标识**：
  - `DeviceString` / `FriendlyName` 包含 `"QingKong Virtual Display"` 或硬件 ID `ROOT\QingKongIdd`
  - 用户态通过 `EnumDisplayDevicesW` 与 `QueryDisplayConfig` 识别对应 `DISPLAY_DEVICEW` 及 `LUID`
- **安装方式**：使用 WDK 构建 `QingKongIdd.inf` + `QingKongIdd.dll` + `.cat`，在管理员权限下通过 `pnputil /add-driver QingKongIdd.inf /install` 或 `devcon install` 安装（需测试签名或 WHQL/EV 代码签名）。

### 2.2 用户态 IOCTL 控制契约
用户态 `VirtualDevices` 通过 `SetupDiGetClassDevsW` 打开设备句柄 `\\.\QingKongIdd`，发送以下自定义 IOCTL：

| IOCTL 常量 | 功能 Code | 输入结构 | 输出结构 | 说明 |
| --- | --- | --- | --- | --- |
| `IOCTL_QK_IDD_CREATE_MONITOR` | `0x800` | `QkIddMonitorConfig { width, height, refresh_hz, hdr_p010, edid_serial }` | `QkIddMonitorHandle { monitor_id, adapter_luid }` | 创建虚拟监视器并注入目标分辨率/刷新率模式列表（如 `2752x2064@120`、`3840x2160@120`） |
| `IOCTL_QK_IDD_DESTROY_MONITOR` | `0x801` | `uint32_t monitor_id` | 无 | 热拔出虚拟监视器并触发系统恢复物理拓扑 |
| `IOCTL_QK_IDD_SET_MODES` | `0x802` | `QkIddModeList` | 无 | 动态更新支持的分辨率与刷新率集合 |
| `IOCTL_QK_IDD_GET_STATS` | `0x803` | `uint32_t monitor_id` | `QkIddStats { swapchain_frames, last_present_qpc }` | 查询驱动内部 `IddCxSwapChain` 帧率与同步状态 |

### 2.3 显示拓扑与零拷贝协同
1. **扩展屏模式**：用户态调用 `IOCTL_QK_IDD_CREATE_MONITOR` 后，使用 `SetDisplayConfig` (`SDC_APPLY | SDC_USE_SUPPLIED_DISPLAY_CONFIG`) 将虚拟显示器置于物理屏旁侧，随后 `DxgiCapture` 直接打开该虚拟 `IDXGIOutput` 的 `IDXGIOutputDuplication`，全程在 GPU 显存内零拷贝进入 `NvencEncoder`。
2. **无头主屏模式**：`SetDisplayConfig` 在单次原子配置事务中将物理显示器置为扩展/禁用或非 `(0,0)` 偏移，将虚拟显示器设为主屏 `(0,0)`；断连或退出时由 `VirtualDevices` 恢复连接前保存的 `DISPLAYCONFIG_PATH_INFO` 与 `DISPLAYCONFIG_MODE_INFO` 快照。

---

## 3. WDK 虚拟音频驱动契约

### 3.1 端点命名与拓扑规范
为与 macOS HAL 驱动（`QingKongAudio.driver`）保持一致的跨端语义，WDK 虚拟音频驱动（基于 WDK `SysVAD` / `WaveRT` 模板裁剪）需暴露以下 Core Audio 端点（`48000 Hz`, `2ch`, `IEEE Float32`）：

| 端点名称 (`PKEY_Device_FriendlyName`) | 数据流向 (`EDataFlow`) | 作用 |
| --- | --- | --- |
| `QingKong Virtual Speaker` | `eRender` (播放) | 设为用户态默认输出设备，使系统及应用声音路由至此，本机物理扬声器自动静音不漏音 |
| `QingKong Speaker Tap` | `eCapture` (或共享环回) | 供 `qingkong_windows.exe` 采集 `Virtual Speaker` 混音数据编码下发客户端 |
| `QingKong Virtual Mic` | `eCapture` (麦克风) | 供 Windows 会议/录音软件采集的虚拟麦克风设备 |
| `QingKong Mic Feed` | `eRender` (或 KS Property/Ring) | 接收客户端上传的麦克风 PCM，经 PI-ASRC 喂入 `Virtual Mic` |

### 3.2 用户态无缝降级与崩溃自愈契约
1. **未安装虚拟音频驱动时的降级策略**：
   - `VirtualDevices::probe()` 通过 `IMMDeviceEnumerator::EnumAudioEndpoints` 检索名称包含 `"QingKong Virtual Speaker"` 的端点；
   - 若未安装 WDK 虚拟音频驱动，`VirtualDevices` 自动回退为 **WASAPI Loopback (`AUDCLNT_STREAMFLAGS_LOOPBACK`)** 采集当前默认物理输出设备（功能完整可用，仅本机扬声器保持发声）。
2. **默认输出切换与崩溃恢复**：
   - 若检测到 `QingKong Virtual Speaker`，切换前先将当前默认 `eConsole` / `eMultimedia` / `eCommunications` 音频设备 ID 持久化至 `%LOCALAPPDATA%\QingKong\saved_audio_endpoint.txt`；
   - 通过未公开但稳定的 `IPolicyConfig` (`{F8679F50-850A-41CF-9C72-430F290290C8}` / `{870AF99C-171D-4F9E-AF0D-E63DF40C2BC9}`) COM 接口原子切换默认播放设备；
   - 断连、正常退出或下次启动检测到遗留恢复文件时，自动还原原默认音频设备并清理恢复文件。
