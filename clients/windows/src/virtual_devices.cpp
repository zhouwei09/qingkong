#include "virtual_devices.hpp"

#include <avrt.h>
#include <functiondiscoverykeys_devpkey.h>
#include <objbase.h>
#include <propidl.h>

#include <algorithm>
#include <cstring>
#include <fstream>
#include <vector>

namespace qingkong::win {

using Microsoft::WRL::ComPtr;

namespace {

// Undocumented but stable Windows IPolicyConfig interface for switching default audio endpoints.
// Matching WDK_DRIVER_CONTRACT.md §3.2.
struct __declspec(uuid("F8679F50-850A-41CF-9C72-430F290290C8")) IPolicyConfig : public IUnknown {
    virtual HRESULT STDMETHODCALLTYPE GetMixFormat(PCWSTR, void**) = 0;
    virtual HRESULT STDMETHODCALLTYPE GetDeviceFormat(PCWSTR, INT, void**) = 0;
    virtual HRESULT STDMETHODCALLTYPE ResetDeviceFormat(PCWSTR) = 0;
    virtual HRESULT STDMETHODCALLTYPE SetDeviceFormat(PCWSTR, void*, void*) = 0;
    virtual HRESULT STDMETHODCALLTYPE GetProcessingPeriod(PCWSTR, INT, INT64*, INT64*) = 0;
    virtual HRESULT STDMETHODCALLTYPE SetProcessingPeriod(PCWSTR, INT64*) = 0;
    virtual HRESULT STDMETHODCALLTYPE GetShareMode(PCWSTR, void*) = 0;
    virtual HRESULT STDMETHODCALLTYPE SetShareMode(PCWSTR, void*) = 0;
    virtual HRESULT STDMETHODCALLTYPE GetPropertyValue(PCWSTR, const PROPERTYKEY&, PROPVARIANT*) = 0;
    virtual HRESULT STDMETHODCALLTYPE SetPropertyValue(PCWSTR, const PROPERTYKEY&, PROPVARIANT*) = 0;
    virtual HRESULT STDMETHODCALLTYPE SetDefaultEndpoint(PCWSTR wszDeviceId, ERole role) = 0;
    virtual HRESULT STDMETHODCALLTYPE SetEndpointVisibility(PCWSTR, INT) = 0;
};

static const CLSID kClsidPolicyConfigClient = {
    0x870af99c, 0x171d, 0x4f9e, {0xaf, 0x0d, 0xe6, 0x3d, 0xf4, 0x0c, 0x2b, 0xc9}
};

struct ScopedComInit {
    HRESULT hr = E_FAIL;
    ScopedComInit() { hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED); }
    ~ScopedComInit() {
        if (SUCCEEDED(hr)) {
            CoUninitialize();
        }
    }
};

std::wstring query_device_friendly_name(IMMDevice* dev) {
    if (dev == nullptr) {
        return {};
    }
    ComPtr<IPropertyStore> props;
    if (FAILED(dev->OpenPropertyStore(STGM_READ, props.ReleaseAndGetAddressOf())) || !props) {
        return {};
    }
    PROPVARIANT var{};
    PropVariantInit(&var);
    std::wstring name;
    if (SUCCEEDED(props->GetValue(PKEY_Device_FriendlyName, &var)) && var.vt == VT_LPWSTR && var.pwszVal != nullptr) {
        name = var.pwszVal;
    }
    PropVariantClear(&var);
    return name;
}

std::wstring query_device_id(IMMDevice* dev) {
    if (dev == nullptr) {
        return {};
    }
    LPWSTR raw_id = nullptr;
    if (FAILED(dev->GetId(&raw_id)) || raw_id == nullptr) {
        return {};
    }
    std::wstring id(raw_id);
    CoTaskMemFree(raw_id);
    return id;
}

uint64_t qpc_now_us() {
    LARGE_INTEGER freq{};
    LARGE_INTEGER counter{};
    QueryPerformanceFrequency(&freq);
    QueryPerformanceCounter(&counter);
    if (freq.QuadPart <= 0) {
        return 0;
    }
    return static_cast<uint64_t>((counter.QuadPart * 1000000ULL) / static_cast<uint64_t>(freq.QuadPart));
}

std::string narrow_utf8(const std::wstring& ws) {
    if (ws.empty()) {
        return {};
    }
    const int needed = WideCharToMultiByte(CP_UTF8, 0, ws.data(), static_cast<int>(ws.size()), nullptr, 0, nullptr, nullptr);
    if (needed <= 0) {
        return {};
    }
    std::string out(static_cast<size_t>(needed), '\0');
    WideCharToMultiByte(CP_UTF8, 0, ws.data(), static_cast<int>(ws.size()), out.data(), needed, nullptr, nullptr);
    return out;
}

std::wstring widen_utf8(const std::string& s) {
    if (s.empty()) {
        return {};
    }
    const int needed = MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), nullptr, 0);
    if (needed <= 0) {
        return {};
    }
    std::wstring out(static_cast<size_t>(needed), L'\0');
    MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), out.data(), needed);
    return out;
}

}  // namespace

VirtualDevices::VirtualDevices() = default;

VirtualDevices::~VirtualDevices() {
    stop_audio_capture();
    stop_audio_playback();
    restore_default_audio_endpoint();
    restore_display_topology();
}

std::wstring VirtualDevices::get_recovery_file_path() {
    wchar_t buf[MAX_PATH]{};
    const DWORD len = GetEnvironmentVariableW(L"LOCALAPPDATA", buf, MAX_PATH);
    if (len > 0 && len < MAX_PATH) {
        std::wstring dir = std::wstring(buf) + L"\\QingKong";
        CreateDirectoryW(dir.c_str(), nullptr);
        return dir + L"\\saved_audio_endpoint.txt";
    }
    return L"qingkong_saved_audio_endpoint.txt";
}

void VirtualDevices::recover_from_crash_if_needed() {
    const std::wstring path = get_recovery_file_path();
    const std::string path_utf8 = narrow_utf8(path);
    std::ifstream ifs(path_utf8, std::ios::in);
    if (!ifs.is_open()) {
        return;
    }
    std::string saved_utf8;
    std::getline(ifs, saved_utf8);
    ifs.close();

    if (!saved_utf8.empty()) {
        set_default_audio_endpoint(widen_utf8(saved_utf8));
    }
    DeleteFileW(path.c_str());
}

std::wstring VirtualDevices::get_default_render_endpoint_id(IMMDeviceEnumerator* enumerator) {
    if (enumerator == nullptr) {
        return {};
    }
    ComPtr<IMMDevice> dev;
    if (FAILED(enumerator->GetDefaultAudioEndpoint(eRender, eConsole, dev.ReleaseAndGetAddressOf())) || !dev) {
        return {};
    }
    return query_device_id(dev.Get());
}

bool VirtualDevices::set_default_audio_endpoint(const std::wstring& device_id) {
    if (device_id.empty()) {
        return false;
    }
    ScopedComInit com;
    ComPtr<IPolicyConfig> policy;
    const HRESULT hr = CoCreateInstance(
        kClsidPolicyConfigClient,
        nullptr,
        CLSCTX_ALL,
        __uuidof(IPolicyConfig),
        reinterpret_cast<void**>(policy.ReleaseAndGetAddressOf()));
    if (FAILED(hr) || !policy) {
        return false;
    }
    const HRESULT hr1 = policy->SetDefaultEndpoint(device_id.c_str(), eConsole);
    const HRESULT hr2 = policy->SetDefaultEndpoint(device_id.c_str(), eMultimedia);
    const HRESULT hr3 = policy->SetDefaultEndpoint(device_id.c_str(), eCommunications);
    return SUCCEEDED(hr1) || SUCCEEDED(hr2) || SUCCEEDED(hr3);
}

VirtualDeviceStatus VirtualDevices::probe() {
    status_ = VirtualDeviceStatus{};

    // 1. Probe IddCx virtual display via EnumDisplayDevicesW
    DISPLAY_DEVICEW dd{};
    dd.cb = sizeof(dd);
    for (DWORD i = 0; EnumDisplayDevicesW(nullptr, i, &dd, 0); ++i) {
        const std::wstring dev_str(dd.DeviceString);
        const std::wstring dev_name(dd.DeviceName);
        if (dev_str.find(L"QingKong") != std::wstring::npos ||
            dev_str.find(L"IddCx") != std::wstring::npos) {
            status_.idd_driver_present = true;
            status_.virtual_display_device_name = dev_name;

            DEVMODEW dm{};
            dm.dmSize = sizeof(dm);
            if (EnumDisplaySettingsW(dd.DeviceName, ENUM_CURRENT_SETTINGS, &dm)) {
                status_.virtual_display_bounds = RECT{
                    dm.dmPosition.x,
                    dm.dmPosition.y,
                    dm.dmPosition.x + static_cast<LONG>(dm.dmPelsWidth),
                    dm.dmPosition.y + static_cast<LONG>(dm.dmPelsHeight),
                };
            }
            break;
        }
        std::memset(&dd, 0, sizeof(dd));
        dd.cb = sizeof(dd);
    }

    // 2. Probe Core Audio virtual endpoints via IMMDeviceEnumerator
    ScopedComInit com;
    ComPtr<IMMDeviceEnumerator> enumerator;
    if (SUCCEEDED(CoCreateInstance(
            __uuidof(MMDeviceEnumerator),
            nullptr,
            CLSCTX_ALL,
            IID_PPV_ARGS(enumerator.ReleaseAndGetAddressOf()))) &&
        enumerator) {
        auto scan_collection = [&](EDataFlow flow) {
            ComPtr<IMMDeviceCollection> col;
            if (FAILED(enumerator->EnumAudioEndpoints(flow, DEVICE_STATE_ACTIVE, col.ReleaseAndGetAddressOf())) || !col) {
                return;
            }
            UINT count = 0;
            col->GetCount(&count);
            for (UINT i = 0; i < count; ++i) {
                ComPtr<IMMDevice> dev;
                if (FAILED(col->Item(i, dev.ReleaseAndGetAddressOf())) || !dev) {
                    continue;
                }
                const std::wstring name = query_device_friendly_name(dev.Get());
                const std::wstring id = query_device_id(dev.Get());
                if (flow == eRender && name.find(L"QingKong Virtual Speaker") != std::wstring::npos) {
                    status_.virtual_speaker_present = true;
                    status_.virtual_speaker_id = id;
                } else if (flow == eCapture && name.find(L"QingKong Speaker Tap") != std::wstring::npos) {
                    status_.virtual_speaker_tap_present = true;
                    status_.virtual_speaker_tap_id = id;
                } else if (flow == eCapture && name.find(L"QingKong Virtual Mic") != std::wstring::npos) {
                    status_.virtual_mic_present = true;
                    status_.virtual_mic_id = id;
                }
            }
        };

        scan_collection(eRender);
        scan_collection(eCapture);
    }

    status_.using_wasapi_loopback_fallback = !status_.virtual_speaker_tap_present;
    return status_;
}

bool VirtualDevices::save_display_topology() {
    UINT32 num_paths = 0;
    UINT32 num_modes = 0;
    if (GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, &num_paths, &num_modes) != ERROR_SUCCESS) {
        return false;
    }
    saved_paths_.resize(num_paths);
    saved_modes_.resize(num_modes);
    if (QueryDisplayConfig(
            QDC_ONLY_ACTIVE_PATHS,
            &num_paths,
            saved_paths_.data(),
            &num_modes,
            saved_modes_.data(),
            nullptr) != ERROR_SUCCESS) {
        saved_paths_.clear();
        saved_modes_.clear();
        return false;
    }
    saved_paths_.resize(num_paths);
    saved_modes_.resize(num_modes);
    topology_saved_ = true;
    return true;
}

bool VirtualDevices::apply_display_mode(DisplayMode mode, uint32_t width, uint32_t height, uint32_t refresh_hz) {
    if (!topology_saved_) {
        save_display_topology();
    }
    probe();
    if (!status_.idd_driver_present || status_.virtual_display_device_name.empty()) {
        // No WDK IddCx driver installed; host falls back to capturing primary display via DXGI.
        return false;
    }

    DEVMODEW dm{};
    dm.dmSize = sizeof(dm);
    dm.dmFields = DM_PELSWIDTH | DM_PELSHEIGHT | DM_DISPLAYFREQUENCY | DM_POSITION;
    dm.dmPelsWidth = width;
    dm.dmPelsHeight = height;
    dm.dmDisplayFrequency = refresh_hz;

    if (mode == DisplayMode::HeadlessPrimary) {
        dm.dmPosition.x = 0;
        dm.dmPosition.y = 0;
        return ChangeDisplaySettingsExW(
                   status_.virtual_display_device_name.c_str(),
                   &dm,
                   nullptr,
                   CDS_UPDATEREGISTRY | CDS_SET_PRIMARY,
                   nullptr) == DISP_CHANGE_SUCCESSFUL;
    }

    if (mode == DisplayMode::Extended) {
        const int primary_w = GetSystemMetrics(SM_CXSCREEN);
        dm.dmPosition.x = primary_w > 0 ? primary_w : 1920;
        dm.dmPosition.y = 0;
        return ChangeDisplaySettingsExW(
                   status_.virtual_display_device_name.c_str(),
                   &dm,
                   nullptr,
                   CDS_UPDATEREGISTRY,
                   nullptr) == DISP_CHANGE_SUCCESSFUL;
    }

    // Mirror mode via SetDisplayConfig topology flags
    return SetDisplayConfig(0, nullptr, 0, nullptr, SDC_TOPOLOGY_CLONE | SDC_APPLY) == ERROR_SUCCESS;
}

bool VirtualDevices::restore_display_topology() {
    if (!topology_saved_ || saved_paths_.empty() || saved_modes_.empty()) {
        return false;
    }
    const LONG rc = SetDisplayConfig(
        static_cast<UINT32>(saved_paths_.size()),
        saved_paths_.data(),
        static_cast<UINT32>(saved_modes_.size()),
        saved_modes_.data(),
        SDC_APPLY | SDC_USE_SUPPLIED_DISPLAY_CONFIG | SDC_ALLOW_CHANGES);
    topology_saved_ = false;
    saved_paths_.clear();
    saved_modes_.clear();
    return rc == ERROR_SUCCESS;
}

bool VirtualDevices::switch_to_virtual_speaker() {
    probe();
    if (!status_.virtual_speaker_present || status_.virtual_speaker_id.empty()) {
        return false;
    }

    ScopedComInit com;
    ComPtr<IMMDeviceEnumerator> enumerator;
    if (FAILED(CoCreateInstance(
            __uuidof(MMDeviceEnumerator),
            nullptr,
            CLSCTX_ALL,
            IID_PPV_ARGS(enumerator.ReleaseAndGetAddressOf()))) ||
        !enumerator) {
        return false;
    }

    const std::wstring current_default = get_default_render_endpoint_id(enumerator.Get());
    if (current_default.empty() || current_default == status_.virtual_speaker_id) {
        return true;
    }

    saved_audio_endpoint_id_ = current_default;
    const std::wstring rec_path = get_recovery_file_path();
    {
        std::ofstream ofs(narrow_utf8(rec_path), std::ios::out | std::ios::trunc);
        if (ofs.is_open()) {
            ofs << narrow_utf8(saved_audio_endpoint_id_);
        }
    }

    if (!set_default_audio_endpoint(status_.virtual_speaker_id)) {
        DeleteFileW(rec_path.c_str());
        saved_audio_endpoint_id_.clear();
        return false;
    }

    audio_switched_ = true;
    return true;
}

bool VirtualDevices::restore_default_audio_endpoint() {
    if (!audio_switched_ || saved_audio_endpoint_id_.empty()) {
        return false;
    }
    const bool ok = set_default_audio_endpoint(saved_audio_endpoint_id_);
    DeleteFileW(get_recovery_file_path().c_str());
    saved_audio_endpoint_id_.clear();
    audio_switched_ = false;
    return ok;
}

bool VirtualDevices::start_audio_capture(AudioCaptureCallback callback) {
    stop_audio_capture();
    if (!callback) {
        return false;
    }

    probe();
    capture_callback_ = std::move(callback);
    if (status_.virtual_speaker_tap_present && !status_.virtual_speaker_tap_id.empty()) {
        capture_loopback_mode_ = false;
        capture_device_id_ = status_.virtual_speaker_tap_id;
    } else {
        // Fallback: WASAPI loopback on default render endpoint
        capture_loopback_mode_ = true;
        capture_device_id_.clear();
    }

    capture_running_.store(true, std::memory_order_release);
    capture_thread_ = std::thread(&VirtualDevices::capture_thread_loop, this);
    return true;
}

void VirtualDevices::stop_audio_capture() {
    capture_running_.store(false, std::memory_order_release);
    if (capture_thread_.joinable()) {
        capture_thread_.join();
    }
    capture_callback_ = nullptr;
}

void VirtualDevices::capture_thread_loop() {
    ScopedComInit com;

    DWORD task_idx = 0;
    HANDLE avrt_handle = AvSetMmThreadCharacteristicsW(L"Pro Audio", &task_idx);

    ComPtr<IMMDeviceEnumerator> enumerator;
    if (FAILED(CoCreateInstance(
            __uuidof(MMDeviceEnumerator),
            nullptr,
            CLSCTX_ALL,
            IID_PPV_ARGS(enumerator.ReleaseAndGetAddressOf()))) ||
        !enumerator) {
        if (avrt_handle != nullptr) {
            AvRevertMmThreadCharacteristics(avrt_handle);
        }
        return;
    }

    ComPtr<IMMDevice> device;
    if (!capture_device_id_.empty()) {
        enumerator->GetDevice(capture_device_id_.c_str(), device.ReleaseAndGetAddressOf());
    } else {
        enumerator->GetDefaultAudioEndpoint(eRender, eConsole, device.ReleaseAndGetAddressOf());
    }
    if (!device) {
        if (avrt_handle != nullptr) {
            AvRevertMmThreadCharacteristics(avrt_handle);
        }
        return;
    }

    ComPtr<IAudioClient> client;
    if (FAILED(device->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr, reinterpret_cast<void**>(client.ReleaseAndGetAddressOf()))) ||
        !client) {
        if (avrt_handle != nullptr) {
            AvRevertMmThreadCharacteristics(avrt_handle);
        }
        return;
    }

    WAVEFORMATEX* mix_fmt = nullptr;
    if (FAILED(client->GetMixFormat(&mix_fmt)) || mix_fmt == nullptr) {
        if (avrt_handle != nullptr) {
            AvRevertMmThreadCharacteristics(avrt_handle);
        }
        return;
    }

    const uint16_t channels = mix_fmt->nChannels > 0 ? mix_fmt->nChannels : 2;
    const DWORD stream_flags = capture_loopback_mode_ ? AUDCLNT_STREAMFLAGS_LOOPBACK : 0;
    const REFERENCE_TIME hns_buffer = 200000;  // 20 ms
    const HRESULT init_hr = client->Initialize(AUDCLNT_SHAREMODE_SHARED, stream_flags, hns_buffer, 0, mix_fmt, nullptr);
    CoTaskMemFree(mix_fmt);
    if (FAILED(init_hr)) {
        if (avrt_handle != nullptr) {
            AvRevertMmThreadCharacteristics(avrt_handle);
        }
        return;
    }

    ComPtr<IAudioCaptureClient> capture;
    if (FAILED(client->GetService(IID_PPV_ARGS(capture.ReleaseAndGetAddressOf()))) || !capture) {
        if (avrt_handle != nullptr) {
            AvRevertMmThreadCharacteristics(avrt_handle);
        }
        return;
    }

    if (FAILED(client->Start())) {
        if (avrt_handle != nullptr) {
            AvRevertMmThreadCharacteristics(avrt_handle);
        }
        return;
    }

    std::vector<float> stereo_scratch;
    while (capture_running_.load(std::memory_order_acquire)) {
        UINT32 packet_frames = 0;
        if (FAILED(capture->GetNextPacketSize(&packet_frames))) {
            break;
        }
        if (packet_frames == 0) {
            Sleep(2);
            continue;
        }

        while (packet_frames > 0 && capture_running_.load(std::memory_order_acquire)) {
            BYTE* data = nullptr;
            UINT32 num_frames = 0;
            DWORD flags = 0;
            if (FAILED(capture->GetBuffer(&data, &num_frames, &flags, nullptr, nullptr))) {
                break;
            }

            if (num_frames > 0 && capture_callback_) {
                stereo_scratch.resize(static_cast<size_t>(num_frames) * 2);
                if ((flags & AUDCLNT_BUFFERFLAGS_SILENT) != 0 || data == nullptr) {
                    std::fill(stereo_scratch.begin(), stereo_scratch.end(), 0.0f);
                } else {
                    const auto* fdata = reinterpret_cast<const float*>(data);
                    if (channels == 2) {
                        std::memcpy(stereo_scratch.data(), fdata, stereo_scratch.size() * sizeof(float));
                    } else if (channels == 1) {
                        for (UINT32 f = 0; f < num_frames; ++f) {
                            stereo_scratch[2 * f] = fdata[f];
                            stereo_scratch[2 * f + 1] = fdata[f];
                        }
                    } else {
                        for (UINT32 f = 0; f < num_frames; ++f) {
                            stereo_scratch[2 * f] = fdata[f * channels];
                            stereo_scratch[2 * f + 1] = fdata[f * channels + 1];
                        }
                    }
                }
                capture_callback_(stereo_scratch.data(), num_frames, qpc_now_us());
            }

            capture->ReleaseBuffer(num_frames);
            if (FAILED(capture->GetNextPacketSize(&packet_frames))) {
                packet_frames = 0;
            }
        }
    }

    client->Stop();
    if (avrt_handle != nullptr) {
        AvRevertMmThreadCharacteristics(avrt_handle);
    }
}

bool VirtualDevices::start_audio_playback() {
    std::lock_guard<std::mutex> lock(playback_mutex_);
    stop_audio_playback();

    ScopedComInit com;
    ComPtr<IMMDeviceEnumerator> enumerator;
    if (FAILED(CoCreateInstance(
            __uuidof(MMDeviceEnumerator),
            nullptr,
            CLSCTX_ALL,
            IID_PPV_ARGS(enumerator.ReleaseAndGetAddressOf()))) ||
        !enumerator) {
        return false;
    }

    if (FAILED(enumerator->GetDefaultAudioEndpoint(eRender, eConsole, playback_device_.ReleaseAndGetAddressOf())) ||
        !playback_device_) {
        return false;
    }

    if (FAILED(playback_device_->Activate(
            __uuidof(IAudioClient),
            CLSCTX_ALL,
            nullptr,
            reinterpret_cast<void**>(playback_client_.ReleaseAndGetAddressOf()))) ||
        !playback_client_) {
        return false;
    }

    WAVEFORMATEX* mix_fmt = nullptr;
    if (FAILED(playback_client_->GetMixFormat(&mix_fmt)) || mix_fmt == nullptr) {
        return false;
    }
    playback_channels_ = mix_fmt->nChannels > 0 ? mix_fmt->nChannels : 2;
    playback_sample_rate_ = mix_fmt->nSamplesPerSec > 0 ? mix_fmt->nSamplesPerSec : 48000;

    const REFERENCE_TIME hns_buffer = 300000;  // 30 ms
    const HRESULT init_hr = playback_client_->Initialize(AUDCLNT_SHAREMODE_SHARED, 0, hns_buffer, 0, mix_fmt, nullptr);
    CoTaskMemFree(mix_fmt);
    if (FAILED(init_hr)) {
        return false;
    }

    if (FAILED(playback_client_->GetBufferSize(&playback_buffer_frames_))) {
        return false;
    }
    if (FAILED(playback_client_->GetService(IID_PPV_ARGS(playback_render_.ReleaseAndGetAddressOf()))) ||
        !playback_render_) {
        return false;
    }

    return SUCCEEDED(playback_client_->Start());
}

void VirtualDevices::stop_audio_playback() {
    if (playback_client_) {
        playback_client_->Stop();
    }
    playback_render_.Reset();
    playback_client_.Reset();
    playback_device_.Reset();
    playback_buffer_frames_ = 0;
}

bool VirtualDevices::write_playback_pcm(const float* interleaved_pcm, size_t frames) {
    if (interleaved_pcm == nullptr || frames == 0) {
        return false;
    }
    std::lock_guard<std::mutex> lock(playback_mutex_);
    if (!playback_client_ || !playback_render_ || playback_buffer_frames_ == 0) {
        return false;
    }

    UINT32 padding = 0;
    if (FAILED(playback_client_->GetCurrentPadding(&padding))) {
        return false;
    }

    const UINT32 available = (playback_buffer_frames_ > padding) ? (playback_buffer_frames_ - padding) : 0;
    const UINT32 to_write = std::min<UINT32>(available, static_cast<UINT32>(frames));
    if (to_write == 0) {
        return true;
    }

    BYTE* dst_bytes = nullptr;
    if (FAILED(playback_render_->GetBuffer(to_write, &dst_bytes)) || dst_bytes == nullptr) {
        return false;
    }

    auto* dst = reinterpret_cast<float*>(dst_bytes);
    if (playback_channels_ == 2) {
        std::memcpy(dst, interleaved_pcm, static_cast<size_t>(to_write) * 2 * sizeof(float));
    } else if (playback_channels_ == 1) {
        for (UINT32 f = 0; f < to_write; ++f) {
            dst[f] = 0.5f * (interleaved_pcm[2 * f] + interleaved_pcm[2 * f + 1]);
        }
    } else {
        std::memset(dst, 0, static_cast<size_t>(to_write) * playback_channels_ * sizeof(float));
        for (UINT32 f = 0; f < to_write; ++f) {
            dst[f * playback_channels_] = interleaved_pcm[2 * f];
            dst[f * playback_channels_ + 1] = interleaved_pcm[2 * f + 1];
        }
    }

    return SUCCEEDED(playback_render_->ReleaseBuffer(to_write, 0));
}

}  // namespace qingkong::win
