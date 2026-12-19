#pragma once

#include <audioclient.h>
#include <mmdeviceapi.h>
#include <windows.h>
#include <wrl/client.h>

#include <atomic>
#include <cstdint>
#include <functional>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

namespace qingkong::win {

enum class DisplayMode : uint8_t {
    Mirror = 0,
    Extended = 1,
    HeadlessPrimary = 2,
};

struct VirtualDeviceStatus {
    bool idd_driver_present = false;
    std::wstring virtual_display_device_name;
    RECT virtual_display_bounds{};

    bool virtual_speaker_present = false;
    std::wstring virtual_speaker_id;

    bool virtual_speaker_tap_present = false;
    std::wstring virtual_speaker_tap_id;

    bool virtual_mic_present = false;
    std::wstring virtual_mic_id;

    bool using_wasapi_loopback_fallback = false;
};

// User-mode integration layer for Windows virtual display (IddCx UMDF2) and virtual audio / WASAPI fallback.
// See docs/WDK_DRIVER_CONTRACT.md for the WDK driver boundary and IOCTL contracts.
class VirtualDevices {
public:
    using AudioCaptureCallback = std::function<void(const float* interleaved_pcm, size_t frames, uint64_t pts_us)>;

    VirtualDevices();
    ~VirtualDevices();

    VirtualDevices(const VirtualDevices&) = delete;
    VirtualDevices& operator=(const VirtualDevices&) = delete;

    // Recovers any dangling saved audio endpoint left behind by a previous unexpected termination.
    void recover_from_crash_if_needed();

    // Probes EnumDisplayDevicesW + IMMDeviceEnumerator for installed QingKong virtual drivers.
    VirtualDeviceStatus probe();

    // Saves current Windows display configuration (QueryDisplayConfig) and attempts virtual monitor setup.
    bool save_display_topology();
    bool apply_display_mode(DisplayMode mode, uint32_t width, uint32_t height, uint32_t refresh_hz);
    bool restore_display_topology();

    // Saves default render endpoint to disk before switching to QingKong Virtual Speaker; restores cleanly.
    bool switch_to_virtual_speaker();
    bool restore_default_audio_endpoint();

    // Starts WASAPI capture on "QingKong Speaker Tap" if available, otherwise falls back to
    // WASAPI loopback (AUDCLNT_STREAMFLAGS_LOOPBACK) on the active default render device.
    bool start_audio_capture(AudioCaptureCallback callback);
    void stop_audio_capture();

    // Initializes WASAPI render client for client-side playback (48kHz 2ch Float32).
    bool start_audio_playback();
    void stop_audio_playback();
    bool write_playback_pcm(const float* interleaved_pcm, size_t frames);

    const VirtualDeviceStatus& status() const noexcept { return status_; }

private:
    static std::wstring get_recovery_file_path();
    static bool set_default_audio_endpoint(const std::wstring& device_id);
    static std::wstring get_default_render_endpoint_id(IMMDeviceEnumerator* enumerator);
    void capture_thread_loop();

    VirtualDeviceStatus status_{};
    std::wstring saved_audio_endpoint_id_;
    bool audio_switched_ = false;

    std::vector<DISPLAYCONFIG_PATH_INFO> saved_paths_;
    std::vector<DISPLAYCONFIG_MODE_INFO> saved_modes_;
    bool topology_saved_ = false;

    // Audio capture thread & WASAPI objects
    std::atomic<bool> capture_running_{false};
    std::thread capture_thread_;
    AudioCaptureCallback capture_callback_;
    bool capture_loopback_mode_ = false;
    std::wstring capture_device_id_;

    // Audio playback WASAPI objects
    std::mutex playback_mutex_;
    Microsoft::WRL::ComPtr<IMMDevice> playback_device_;
    Microsoft::WRL::ComPtr<IAudioClient> playback_client_;
    Microsoft::WRL::ComPtr<IAudioRenderClient> playback_render_;
    uint32_t playback_buffer_frames_ = 0;
    uint16_t playback_channels_ = 2;
    uint32_t playback_sample_rate_ = 48000;
};

}  // namespace qingkong::win
