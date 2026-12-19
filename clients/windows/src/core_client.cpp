#include "core_client.hpp"

#include <array>
#include <cstdlib>
#include <utility>

namespace qingkong::win {

namespace {

std::string url_decode(const std::string& input) {
    std::string out;
    out.reserve(input.size());
    for (size_t i = 0; i < input.size(); ++i) {
        if (input[i] == '%' && i + 2 < input.size()) {
            char hex[3] = {input[i + 1], input[i + 2], '\0'};
            char* end = nullptr;
            unsigned long val = std::strtoul(hex, &end, 16);
            if (end == hex + 2) {
                out.push_back(static_cast<char>(val));
                i += 2;
                continue;
            }
        } else if (input[i] == '+') {
            out.push_back(' ');
            continue;
        }
        out.push_back(input[i]);
    }
    return out;
}

std::string trim_ascii(const std::string& s) {
    size_t start = 0;
    while (start < s.size() && (s[start] == ' ' || s[start] == '\t' || s[start] == '\r' || s[start] == '\n')) {
        ++start;
    }
    size_t end = s.size();
    while (end > start && (s[end - 1] == ' ' || s[end - 1] == '\t' || s[end - 1] == '\r' || s[end - 1] == '\n')) {
        --end;
    }
    return s.substr(start, end - start);
}

bool parse_port_str(const std::string& port_str, uint16_t& out_port) {
    if (port_str.empty()) {
        return false;
    }
    char* end = nullptr;
    const unsigned long port_val = std::strtoul(port_str.c_str(), &end, 10);
    if (end != port_str.c_str() + port_str.size() || port_val == 0 || port_val > 65535) {
        return false;
    }
    out_port = static_cast<uint16_t>(port_val);
    return true;
}

}  // namespace

std::optional<PairingUri> parse_pairing_uri(const std::string& raw_uri) {
    const std::string uri = trim_ascii(raw_uri);
    if (uri.empty()) {
        return std::nullopt;
    }

    std::string body = uri;
    bool is_qingkong_scheme = false;
    if (body.rfind("qingkong://", 0) == 0) {
        body = body.substr(11);
        is_qingkong_scheme = true;
    } else if (body.rfind("qk://", 0) == 0) {
        body = body.substr(5);
    }

    std::string authority = body;
    std::string query;
    const auto qpos = body.find('?');
    if (qpos != std::string::npos) {
        authority = body.substr(0, qpos);
        query = body.substr(qpos + 1);
    }

    // Strip any trailing path
    const auto slash_pos = authority.find('/');
    if (slash_pos != std::string::npos) {
        authority = authority.substr(0, slash_pos);
    }

    PairingUri parsed;
    std::string query_host;
    uint16_t query_port = 0;

    size_t pos = 0;
    while (pos < query.size()) {
        const auto amp = query.find('&', pos);
        const std::string kv = query.substr(pos, amp == std::string::npos ? std::string::npos : amp - pos);
        const auto eq = kv.find('=');
        if (eq != std::string::npos) {
            const std::string k = kv.substr(0, eq);
            const std::string v = url_decode(kv.substr(eq + 1));
            if (k == "ip" || k == "host") {
                if (!v.empty()) {
                    query_host = v;
                }
            } else if (k == "port") {
                parse_port_str(v, query_port);
            } else if (k == "code" || k == "secret" || k == "s") {
                if (!v.empty() || parsed.secret.empty()) {
                    parsed.secret = v;
                }
            } else if (k == "fp" || k == "fingerprint") {
                parsed.fingerprint = v;
            } else if (k == "direct") {
                parsed.allow_direct = (v == "1" || v == "true" || v == "TRUE");
            }
            // Optional keys such as "web" are intentionally ignored.
        }
        if (amp == std::string::npos) {
            break;
        }
        pos = amp + 1;
    }

    if (is_qingkong_scheme && authority == "pair") {
        parsed.host = query_host;
        parsed.port = query_port;
    } else if (!authority.empty() && authority.front() == '[') {
        // IPv6 [::1]:port
        const auto close_bracket = authority.find(']');
        if (close_bracket == std::string::npos) {
            return std::nullopt;
        }
        parsed.host = authority.substr(1, close_bracket - 1);
        if (close_bracket + 1 < authority.size() && authority[close_bracket + 1] == ':') {
            if (!parse_port_str(authority.substr(close_bracket + 2), parsed.port)) {
                return std::nullopt;
            }
        }
    } else {
        const auto colon_pos = authority.rfind(':');
        if (colon_pos == std::string::npos) {
            parsed.host = authority;
        } else {
            parsed.host = authority.substr(0, colon_pos);
            if (!parse_port_str(authority.substr(colon_pos + 1), parsed.port)) {
                return std::nullopt;
            }
        }
    }

    if (parsed.host.empty()) {
        parsed.host = query_host;
    }
    if (parsed.port == 0) {
        parsed.port = query_port;
    }
    if (parsed.host.empty() || parsed.port == 0) {
        return std::nullopt;
    }

    return parsed;
}

CoreClient::CoreClient(QkRole role,
                       const std::string& identity_dir,
                       const QkConfig& config,
                       CoreCallbacks callbacks)
    : callbacks_(std::move(callbacks)) {
    QkCallbacks c_cbs{};
    c_cbs.ctx = this;
    c_cbs.on_event = &CoreClient::c_on_event;
    c_cbs.on_video = &CoreClient::c_on_video;
    c_cbs.on_audio = &CoreClient::c_on_audio;
    c_cbs.on_control = &CoreClient::c_on_control;

    engine_ = qk_engine_create(
        role,
        identity_dir.empty() ? nullptr : identity_dir.c_str(),
        &config,
        c_cbs);
}

CoreClient::~CoreClient() {
    shutting_down_.store(true, std::memory_order_release);
    host_stop();
    if (engine_ != nullptr) {
        qk_engine_destroy(engine_);
        engine_ = nullptr;
    }
}

std::string CoreClient::identity_fingerprint() const {
    if (engine_ == nullptr) {
        return {};
    }
    std::array<char, 128> buf{};
    if (qk_get_identity_fingerprint(engine_, buf.data(), buf.size()) != 0) {
        return {};
    }
    buf.back() = '\0';
    return std::string(buf.data());
}

bool CoreClient::host_start(const std::string& bind_ip,
                            const std::string& secret_20,
                            bool allow_direct_connect,
                            uint16_t* out_port) {
    if (engine_ == nullptr) {
        return false;
    }
    std::lock_guard<std::mutex> lock(host_state_mutex_);
    uint16_t bound_port = 0;
    const int32_t rc = qk_host_start(
        engine_,
        bind_ip.empty() ? nullptr : bind_ip.c_str(),
        secret_20.empty() ? nullptr : secret_20.c_str(),
        allow_direct_connect,
        &bound_port);
    if (rc != 0) {
        return false;
    }
    host_running_ = true;
    if (out_port != nullptr) {
        *out_port = bound_port;
    }
    return true;
}

void CoreClient::host_stop() {
    if (engine_ == nullptr) {
        return;
    }
    std::lock_guard<std::mutex> lock(host_state_mutex_);
    if (host_running_) {
        qk_host_stop(engine_);
        host_running_ = false;
    }
}

bool CoreClient::client_connect(const std::string& host_ip,
                                uint16_t port,
                                const std::string& secret_20,
                                const std::string& expected_fingerprint_hex,
                                uint32_t* out_session_id) {
    if (engine_ == nullptr || host_ip.empty() || port == 0) {
        return false;
    }
    uint32_t sid = 0;
    const int32_t rc = qk_client_connect(
        engine_,
        host_ip.c_str(),
        port,
        secret_20.empty() ? nullptr : secret_20.c_str(),
        expected_fingerprint_hex.empty() ? nullptr : expected_fingerprint_hex.c_str(),
        &sid);
    if (rc != 0) {
        return false;
    }
    if (out_session_id != nullptr) {
        *out_session_id = sid;
    }
    return true;
}

void CoreClient::session_close(uint32_t session_id) {
    if (engine_ != nullptr && session_id != 0) {
        qk_session_close(engine_, session_id);
    }
}

bool CoreClient::send_video(uint32_t session_id,
                            uint8_t codec,
                            bool is_key,
                            uint64_t pts_us,
                            const uint8_t* data,
                            size_t len) {
    if (engine_ == nullptr || data == nullptr || len == 0) {
        return false;
    }
    return qk_send_video(engine_, session_id, codec, is_key, pts_us, data, len) == 0;
}

bool CoreClient::send_audio_pcm(uint32_t session_id,
                                bool is_uplink_mic,
                                uint64_t pts_us,
                                const float* interleaved_pcm,
                                size_t frames) {
    if (engine_ == nullptr || interleaved_pcm == nullptr || frames == 0) {
        return false;
    }
    return qk_send_audio_pcm(engine_, session_id, is_uplink_mic, pts_us, interleaved_pcm, frames) == 0;
}

bool CoreClient::send_packet(uint32_t session_id,
                             uint8_t channel_type,
                             const uint8_t* data,
                             size_t len) {
    if (engine_ == nullptr || data == nullptr || len == 0) {
        return false;
    }
    return qk_send_packet(engine_, session_id, channel_type, data, len) == 0;
}

bool CoreClient::get_stats(uint32_t session_id, QkStats* out_stats) const {
    if (engine_ == nullptr || out_stats == nullptr) {
        return false;
    }
    return qk_get_stats(engine_, session_id, out_stats) == 0;
}

void CoreClient::c_on_event(void* ctx,
                            uint32_t session_id,
                            QkEventType event,
                            const char* detail_utf8,
                            uint64_t value) {
    auto* self = static_cast<CoreClient*>(ctx);
    if (self == nullptr || self->shutting_down_.load(std::memory_order_acquire)) {
        return;
    }
    if (self->callbacks_.on_event) {
        self->callbacks_.on_event(
            session_id,
            event,
            detail_utf8 != nullptr ? std::string(detail_utf8) : std::string(),
            value);
    }
}

void CoreClient::c_on_video(void* ctx,
                            uint32_t session_id,
                            uint8_t codec,
                            bool is_key,
                            uint64_t pts_us,
                            const uint8_t* data,
                            size_t len) {
    auto* self = static_cast<CoreClient*>(ctx);
    if (self == nullptr || self->shutting_down_.load(std::memory_order_acquire)) {
        return;
    }
    if (self->callbacks_.on_video) {
        self->callbacks_.on_video(session_id, codec, is_key, pts_us, data, len);
    }
}

void CoreClient::c_on_audio(void* ctx,
                            uint32_t session_id,
                            bool is_uplink_mic,
                            uint64_t pts_us,
                            const float* interleaved_pcm,
                            size_t frames) {
    auto* self = static_cast<CoreClient*>(ctx);
    if (self == nullptr || self->shutting_down_.load(std::memory_order_acquire)) {
        return;
    }
    if (self->callbacks_.on_audio) {
        self->callbacks_.on_audio(session_id, is_uplink_mic, pts_us, interleaved_pcm, frames);
    }
}

void CoreClient::c_on_control(void* ctx,
                              uint32_t session_id,
                              uint8_t channel_type,
                              const uint8_t* data,
                              size_t len) {
    auto* self = static_cast<CoreClient*>(ctx);
    if (self == nullptr || self->shutting_down_.load(std::memory_order_acquire)) {
        return;
    }
    if (self->callbacks_.on_control) {
        self->callbacks_.on_control(session_id, channel_type, data, len);
    }
}

}  // namespace qingkong::win
