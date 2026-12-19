#include "core_client.hpp"
#include "d3d_renderer.hpp"
#include "dxgi_capture.hpp"
#include "input_injector.hpp"
#include "nvenc_encoder.hpp"
#include "virtual_devices.hpp"

#include <windows.h>

#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <mutex>
#include <string>
#include <thread>

namespace {

std::atomic<bool> g_running{true};

BOOL WINAPI console_ctrl_handler(DWORD ctrl_type) {
    switch (ctrl_type) {
        case CTRL_C_EVENT:
        case CTRL_BREAK_EVENT:
        case CTRL_CLOSE_EVENT:
        case CTRL_SHUTDOWN_EVENT:
            g_running.store(false, std::memory_order_release);
            return TRUE;
        default:
            return FALSE;
    }
}

struct CliOptions {
    bool is_host = true;
    std::string bind_ip = "0.0.0.0";
    uint16_t port = 0;
    std::string secret;
    std::string connect_uri;
    std::string identity_dir = "./qingkong_identity";
    bool allow_direct_connect = true;
    qingkong::win::DisplayMode display_mode = qingkong::win::DisplayMode::Extended;
    uint32_t width = 2752;
    uint32_t height = 2064;
    uint32_t fps = 120;
    uint32_t bitrate_mbps = 50;
};

void print_usage() {
    std::printf(
        "QingKong 1.2.0 Windows Native Host/Client\n"
        "Usage:\n"
        "  qingkong_windows --host [--port PORT] [--secret SECRET20] [--mode mirror|extended|headless] [--fps 120]\n"
        "  qingkong_windows --client --uri \"qingkong://pair?ip=HOST&port=PORT&fp=...&code=...\"\n"
        "  qingkong_windows --client --uri \"qk://HOST:PORT?secret=...&fp=...\"\n");
}

bool parse_args(int argc, char** argv, CliOptions& opts) {
    for (int i = 1; i < argc; ++i) {
        const std::string arg = argv[i];
        if (arg == "--host") {
            opts.is_host = true;
        } else if (arg == "--client") {
            opts.is_host = false;
        } else if (arg == "--port" && i + 1 < argc) {
            opts.port = static_cast<uint16_t>(std::strtoul(argv[++i], nullptr, 10));
        } else if (arg == "--bind" && i + 1 < argc) {
            opts.bind_ip = argv[++i];
        } else if (arg == "--secret" && i + 1 < argc) {
            opts.secret = argv[++i];
        } else if (arg == "--uri" && i + 1 < argc) {
            opts.connect_uri = argv[++i];
        } else if (arg == "--identity-dir" && i + 1 < argc) {
            opts.identity_dir = argv[++i];
        } else if (arg == "--no-direct") {
            opts.allow_direct_connect = false;
        } else if (arg == "--fps" && i + 1 < argc) {
            opts.fps = static_cast<uint32_t>(std::strtoul(argv[++i], nullptr, 10));
        } else if (arg == "--bitrate" && i + 1 < argc) {
            opts.bitrate_mbps = static_cast<uint32_t>(std::strtoul(argv[++i], nullptr, 10));
        } else if (arg == "--mode" && i + 1 < argc) {
            const std::string mode = argv[++i];
            if (mode == "mirror") {
                opts.display_mode = qingkong::win::DisplayMode::Mirror;
            } else if (mode == "headless") {
                opts.display_mode = qingkong::win::DisplayMode::HeadlessPrimary;
            } else {
                opts.display_mode = qingkong::win::DisplayMode::Extended;
            }
        } else if (arg == "--help" || arg == "-h") {
            print_usage();
            return false;
        }
    }
    return true;
}

LRESULT CALLBACK client_wnd_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    if (msg == WM_CLOSE || msg == WM_DESTROY) {
        g_running.store(false, std::memory_order_release);
        PostQuitMessage(0);
        return 0;
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

int run_host_mode(const CliOptions& opts) {
    using namespace qingkong::win;

    VirtualDevices devices;
    devices.recover_from_crash_if_needed();
    const VirtualDeviceStatus dev_status = devices.probe();

    std::printf("[Host] IddCx Virtual Display: %s | Virtual Speaker: %s | Loopback Fallback: %s\n",
                dev_status.idd_driver_present ? "yes" : "no",
                dev_status.virtual_speaker_present ? "yes" : "no",
                dev_status.using_wasapi_loopback_fallback ? "yes" : "no");

    devices.save_display_topology();
    devices.apply_display_mode(opts.display_mode, opts.width, opts.height, opts.fps);

    DxgiCapture capture;
    if (!capture.initialize(nullptr, dev_status.virtual_display_device_name, 0)) {
        std::fprintf(stderr, "[Host] Failed to initialize DXGI Desktop Duplication.\n");
        return 1;
    }

    NvencEncoder encoder;
    NvencConfig enc_cfg{};
    enc_cfg.width = capture.width();
    enc_cfg.height = capture.height();
    enc_cfg.fps = opts.fps;
    enc_cfg.bitrate_bps = opts.bitrate_mbps * 1'000'000U;
    enc_cfg.codec = VideoCodec::HEVC;
    const bool nvenc_ready = encoder.initialize(capture.device(), enc_cfg);
    if (!nvenc_ready) {
        std::fprintf(stderr, "[Host] Warning: NVENC hardware encoder unavailable in current environment.\n");
    }

    InputInjector injector;
    injector.initialize();
    injector.set_target_display_bounds(capture.desktop_bounds());

    std::mutex session_mutex;
    uint32_t active_session_id = 0;

    QkConfig core_cfg{};
    core_cfg.udp_port = opts.port;
    core_cfg.fec_parity_pct = 15;
    core_cfg.enable_nack = true;
    core_cfg.enable_asrc = true;
    core_cfg.target_audio_jitter_ms = 24;

    CoreCallbacks cbs{};
    cbs.on_event = [&](uint32_t sid, QkEventType ev, const std::string& detail, uint64_t val) {
        if (ev == QK_EVENT_CONNECTED) {
            std::lock_guard<std::mutex> lock(session_mutex);
            active_session_id = sid;
            encoder.request_idr();
            devices.switch_to_virtual_speaker();
            std::printf("[Host] Client connected: session=%u (%s)\n", sid, detail.c_str());
        } else if (ev == QK_EVENT_DISCONNECTED) {
            std::lock_guard<std::mutex> lock(session_mutex);
            if (active_session_id == sid) {
                active_session_id = 0;
            }
            injector.release_all();
            devices.restore_default_audio_endpoint();
            std::printf("[Host] Client disconnected: session=%u\n", sid);
        } else if (ev == QK_EVENT_KEYFRAME_REQUESTED) {
            encoder.request_idr();
        } else if (ev == QK_EVENT_BITRATE_ADAPT && val > 0) {
            encoder.update_bitrate(static_cast<uint32_t>(val));
        } else if (ev == QK_EVENT_PEER_VERIFY_TOFU) {
            std::printf("[Host] TOFU verification requested: %s\n", detail.c_str());
        }
    };
    cbs.on_control = [&](uint32_t sid, uint8_t channel_type, const uint8_t* data, size_t len) {
        (void)sid;
        if (channel_type == kChannelInputEvent) {
            injector.handle_packet(data, len);
        }
    };

    CoreClient core(QK_ROLE_HOST, opts.identity_dir, core_cfg, std::move(cbs));
    if (!core.is_valid()) {
        std::fprintf(stderr, "[Host] Failed to create QkEngine.\n");
        return 1;
    }

    uint16_t bound_port = 0;
    if (!core.host_start(opts.bind_ip, opts.secret, opts.allow_direct_connect, &bound_port)) {
        std::fprintf(stderr, "[Host] qk_host_start failed.\n");
        return 1;
    }

    std::printf("[Host] Listening on %s:%u | Fingerprint=%s\n",
                opts.bind_ip.c_str(),
                bound_port,
                core.identity_fingerprint().c_str());

    devices.start_audio_capture([&](const float* pcm, size_t frames, uint64_t pts_us) {
        uint32_t sid = 0;
        {
            std::lock_guard<std::mutex> lock(session_mutex);
            sid = active_session_id;
        }
        if (sid != 0) {
            core.send_audio_pcm(sid, false, pts_us, pcm, frames);
        }
    });

    CapturedFrame frame;
    EncodedPacket pkt;
    while (g_running.load(std::memory_order_acquire)) {
        uint32_t sid = 0;
        {
            std::lock_guard<std::mutex> lock(session_mutex);
            sid = active_session_id;
        }
        if (sid == 0) {
            std::this_thread::sleep_for(std::chrono::milliseconds(10));
            continue;
        }

        if (!capture.acquire_next_frame(16, frame) || frame.timed_out || !frame.texture) {
            continue;
        }
        if (nvenc_ready && encoder.encode_texture(frame.texture.Get(), frame.pts_us, pkt)) {
            core.send_video(
                sid,
                static_cast<uint8_t>(pkt.codec),
                pkt.is_keyframe,
                pkt.pts_us,
                pkt.data.data(),
                pkt.data.size());
        }
    }

    devices.stop_audio_capture();
    devices.restore_default_audio_endpoint();
    devices.restore_display_topology();
    return 0;
}

int run_client_mode(const CliOptions& opts) {
    using namespace qingkong::win;

    const auto uri = parse_pairing_uri(opts.connect_uri);
    if (!uri.has_value() || uri->port == 0) {
        std::fprintf(stderr, "[Client] Invalid pairing URI: %s\n", opts.connect_uri.c_str());
        return 1;
    }

    WNDCLASSEXW wc{};
    wc.cbSize = sizeof(wc);
    wc.lpfnWndProc = client_wnd_proc;
    wc.hInstance = GetModuleHandleW(nullptr);
    wc.lpszClassName = L"QingKongClientWindow";
    RegisterClassExW(&wc);

    HWND hwnd = CreateWindowExW(
        0,
        wc.lpszClassName,
        L"QingKong 1.2.0",
        WS_OVERLAPPEDWINDOW,
        CW_USEDEFAULT,
        CW_USEDEFAULT,
        1280,
        720,
        nullptr,
        nullptr,
        wc.hInstance,
        nullptr);
    if (hwnd == nullptr) {
        std::fprintf(stderr, "[Client] Failed to create client window.\n");
        return 1;
    }
    ShowWindow(hwnd, SW_SHOW);

    D3DRenderer renderer;
    renderer.initialize(hwnd, 1280, 720);

    VirtualDevices devices;
    devices.start_audio_playback();

    QkConfig core_cfg{};
    core_cfg.fec_parity_pct = 15;
    core_cfg.enable_nack = true;
    core_cfg.enable_asrc = true;
    core_cfg.target_audio_jitter_ms = 24;

    CoreCallbacks cbs{};
    cbs.on_event = [](uint32_t sid, QkEventType ev, const std::string& detail, uint64_t val) {
        (void)val;
        std::printf("[Client] Event=%d sid=%u detail=%s\n", static_cast<int>(ev), sid, detail.c_str());
        if (ev == QK_EVENT_DISCONNECTED) {
            g_running.store(false, std::memory_order_release);
        }
    };
    cbs.on_audio = [&](uint32_t sid, bool is_uplink, uint64_t pts_us, const float* pcm, size_t frames) {
        (void)sid;
        (void)is_uplink;
        (void)pts_us;
        devices.write_playback_pcm(pcm, frames);
    };

    CoreClient core(QK_ROLE_CLIENT, opts.identity_dir, core_cfg, std::move(cbs));
    uint32_t session_id = 0;
    if (!core.is_valid() ||
        !core.client_connect(
            uri->host,
            uri->port,
            uri->secret.empty() ? opts.secret : uri->secret,
            uri->fingerprint,
            &session_id)) {
        std::fprintf(stderr, "[Client] Failed to connect to %s:%u\n", uri->host.c_str(), uri->port);
        DestroyWindow(hwnd);
        return 1;
    }

    MSG msg{};
    while (g_running.load(std::memory_order_acquire)) {
        while (PeekMessageW(&msg, nullptr, 0, 0, PM_REMOVE)) {
            if (msg.message == WM_QUIT) {
                g_running.store(false, std::memory_order_release);
                break;
            }
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(4));
    }

    core.session_close(session_id);
    devices.stop_audio_playback();
    renderer.shutdown();
    DestroyWindow(hwnd);
    return 0;
}

}  // namespace

int main(int argc, char** argv) {
    SetConsoleCtrlHandler(console_ctrl_handler, TRUE);

    CliOptions opts;
    if (!parse_args(argc, argv, opts)) {
        return 0;
    }

    if (opts.is_host) {
        return run_host_mode(opts);
    }
    return run_client_mode(opts);
}
