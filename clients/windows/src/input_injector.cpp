#include "input_injector.hpp"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <vector>

namespace qingkong::win {

namespace {

uint16_t read_u16_be(const uint8_t* p) noexcept {
    return static_cast<uint16_t>((static_cast<uint16_t>(p[0]) << 8) | p[1]);
}

int16_t read_i16_be(const uint8_t* p) noexcept {
    return static_cast<int16_t>(read_u16_be(p));
}

uint32_t read_u32_be(const uint8_t* p) noexcept {
    return (static_cast<uint32_t>(p[0]) << 24) |
           (static_cast<uint32_t>(p[1]) << 16) |
           (static_cast<uint32_t>(p[2]) << 8) |
           static_cast<uint32_t>(p[3]);
}

float read_f32_be(const uint8_t* p) noexcept {
    const uint32_t bits = read_u32_be(p);
    float val = 0.0f;
    std::memcpy(&val, &bits, sizeof(val));
    return val;
}

float clamp01(float v) noexcept {
    if (!std::isfinite(v)) {
        return 0.0f;
    }
    return std::clamp(v, 0.0f, 1.0f);
}

}  // namespace

InputInjector::~InputInjector() {
    release_all();
}

bool InputInjector::initialize(uint32_t max_touch_contacts) {
    max_contacts_ = std::clamp<uint32_t>(max_touch_contacts, 1, 256);
    if (!touch_initialized_) {
        touch_initialized_ = (InitializeTouchInjection(max_contacts_, TOUCH_FEEDBACK_DEFAULT) == TRUE);
    }
    // Initialize default primary monitor bounds if none set yet.
    const int w = GetSystemMetrics(SM_CXSCREEN);
    const int h = GetSystemMetrics(SM_CYSCREEN);
    if (w > 0 && h > 0) {
        target_bounds_ = RECT{0, 0, w, h};
    }
    return true;
}

void InputInjector::set_target_display_bounds(RECT bounds) noexcept {
    if (bounds.right > bounds.left && bounds.bottom > bounds.top) {
        target_bounds_ = bounds;
    }
}

void InputInjector::release_all() {
    if (!active_touches_.empty() && touch_initialized_) {
        std::vector<POINTER_TOUCH_INFO> cancels;
        cancels.reserve(active_touches_.size());
        for (auto& [id, info] : active_touches_) {
            (void)id;
            info.pointerInfo.pointerFlags = POINTER_FLAG_UP | POINTER_FLAG_CANCELED;
            cancels.push_back(info);
        }
        InjectTouchInput(static_cast<UINT32>(cancels.size()), cancels.data());
    }
    active_touches_.clear();
    has_move_seq_ = false;
    last_move_seq_ = 0;
}

POINT InputInjector::map_normalized_to_screen(float norm_x, float norm_y) const noexcept {
    const float nx = clamp01(norm_x);
    const float ny = clamp01(norm_y);
    const LONG w = std::max<LONG>(1, target_bounds_.right - target_bounds_.left);
    const LONG h = std::max<LONG>(1, target_bounds_.bottom - target_bounds_.top);
    POINT pt{};
    pt.x = target_bounds_.left + static_cast<LONG>(std::lround(nx * static_cast<float>(w - 1)));
    pt.y = target_bounds_.top + static_cast<LONG>(std::lround(ny * static_cast<float>(h - 1)));
    return pt;
}

void InputInjector::map_screen_to_virtual_desktop(POINT pt, LONG& out_abs_x, LONG& out_abs_y) const noexcept {
    const int vx = GetSystemMetrics(SM_XVIRTUALSCREEN);
    const int vy = GetSystemMetrics(SM_YVIRTUALSCREEN);
    const int vw = std::max(1, GetSystemMetrics(SM_CXVIRTUALSCREEN));
    const int vh = std::max(1, GetSystemMetrics(SM_CYVIRTUALSCREEN));

    const double rx = static_cast<double>(pt.x - vx) / static_cast<double>(vw - 1 > 0 ? vw - 1 : 1);
    const double ry = static_cast<double>(pt.y - vy) / static_cast<double>(vh - 1 > 0 ? vh - 1 : 1);
    out_abs_x = static_cast<LONG>(std::clamp(std::llround(rx * 65535.0), 0LL, 65535LL));
    out_abs_y = static_cast<LONG>(std::clamp(std::llround(ry * 65535.0), 0LL, 65535LL));
}

bool InputInjector::handle_packet(const uint8_t* data, size_t len) {
    // Wire header: [ver: u8][kind: u8][flags: u16][seq: u32] = 8 bytes
    if (data == nullptr || len < 8 || data[0] != 1) {
        return false;
    }

    const auto kind = static_cast<InputEventKind>(data[1]);
    const uint16_t flags = read_u16_be(data + 2);
    const uint32_t seq = read_u32_be(data + 4);
    const uint8_t* payload = data + 8;
    const size_t plen = len - 8;

    switch (kind) {
        case InputEventKind::MouseMove: {
            if (plen < 8) {
                return false;
            }
            if (has_move_seq_ && static_cast<int32_t>(seq - last_move_seq_) <= 0) {
                return true;  // Drop stale out-of-order move
            }
            last_move_seq_ = seq;
            has_move_seq_ = true;
            return inject_mouse_move(read_f32_be(payload), read_f32_be(payload + 4));
        }
        case InputEventKind::MouseButton: {
            if (plen < 10) {
                return false;
            }
            return inject_mouse_button(
                read_f32_be(payload),
                read_f32_be(payload + 4),
                payload[8],
                payload[9] != 0);
        }
        case InputEventKind::MouseWheel: {
            if (plen < 12) {
                return false;
            }
            return inject_mouse_wheel(
                read_f32_be(payload),
                read_f32_be(payload + 4),
                read_i16_be(payload + 8),
                read_i16_be(payload + 10));
        }
        case InputEventKind::MouseRelative: {
            if (plen < 4) {
                return false;
            }
            return inject_mouse_relative(read_i16_be(payload), read_i16_be(payload + 2));
        }
        case InputEventKind::KeyEvent: {
            if (plen < 5) {
                return false;
            }
            const uint16_t vkey = read_u16_be(payload);
            const uint8_t scancode = payload[2];
            const bool down = payload[3] != 0;
            const bool extended = (flags & 0x0001) != 0 || (payload[4] & 0x01) != 0;
            return inject_key_scancode(vkey, scancode, down, extended);
        }
        case InputEventKind::UnicodeChar: {
            if (plen < 3) {
                return false;
            }
            return inject_unicode_char(read_u16_be(payload), payload[2] != 0);
        }
        case InputEventKind::TouchPoint: {
            if (plen < 18) {
                return false;
            }
            const uint32_t pointer_id = read_u32_be(payload);
            const auto phase = static_cast<TouchPhase>(payload[4]);
            const bool is_stylus = (payload[5] != 0);
            const uint16_t pressure = read_u16_be(payload + 6);
            const float nx = read_f32_be(payload + 8);
            const float ny = read_f32_be(payload + 12);
            return inject_touch_point(pointer_id, phase, is_stylus, pressure, nx, ny);
        }
        default:
            return false;
    }
}

bool InputInjector::inject_mouse_move(float norm_x, float norm_y) {
    const POINT pt = map_normalized_to_screen(norm_x, norm_y);
    LONG abs_x = 0;
    LONG abs_y = 0;
    map_screen_to_virtual_desktop(pt, abs_x, abs_y);

    INPUT inp{};
    inp.type = INPUT_MOUSE;
    inp.mi.dx = abs_x;
    inp.mi.dy = abs_y;
    inp.mi.dwFlags = MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK;
    return SendInput(1, &inp, sizeof(inp)) == 1;
}

bool InputInjector::inject_mouse_button(float norm_x, float norm_y, uint8_t button, bool down) {
    const POINT pt = map_normalized_to_screen(norm_x, norm_y);
    LONG abs_x = 0;
    LONG abs_y = 0;
    map_screen_to_virtual_desktop(pt, abs_x, abs_y);

    DWORD btn_flag = 0;
    if (button == 0) {
        btn_flag = down ? MOUSEEVENTF_LEFTDOWN : MOUSEEVENTF_LEFTUP;
    } else if (button == 1) {
        btn_flag = down ? MOUSEEVENTF_RIGHTDOWN : MOUSEEVENTF_RIGHTUP;
    } else {
        btn_flag = down ? MOUSEEVENTF_MIDDLEDOWN : MOUSEEVENTF_MIDDLEUP;
    }

    INPUT inp{};
    inp.type = INPUT_MOUSE;
    inp.mi.dx = abs_x;
    inp.mi.dy = abs_y;
    inp.mi.dwFlags = MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK | btn_flag;
    return SendInput(1, &inp, sizeof(inp)) == 1;
}

bool InputInjector::inject_mouse_wheel(float norm_x, float norm_y, int16_t dx, int16_t dy) {
    if (dx == 0 && dy == 0) {
        return true;
    }
    inject_mouse_move(norm_x, norm_y);

    std::array<INPUT, 2> inputs{};
    UINT count = 0;
    if (dy != 0) {
        inputs[count].type = INPUT_MOUSE;
        inputs[count].mi.mouseData = static_cast<DWORD>(static_cast<int32_t>(dy));
        inputs[count].mi.dwFlags = MOUSEEVENTF_WHEEL;
        ++count;
    }
    if (dx != 0) {
        inputs[count].type = INPUT_MOUSE;
        inputs[count].mi.mouseData = static_cast<DWORD>(static_cast<int32_t>(dx));
        inputs[count].mi.dwFlags = MOUSEEVENTF_HWHEEL;
        ++count;
    }
    return count == 0 || SendInput(count, inputs.data(), sizeof(INPUT)) == count;
}

bool InputInjector::inject_mouse_relative(int16_t dx, int16_t dy) {
    INPUT inp{};
    inp.type = INPUT_MOUSE;
    inp.mi.dx = dx;
    inp.mi.dy = dy;
    inp.mi.dwFlags = MOUSEEVENTF_MOVE;
    return SendInput(1, &inp, sizeof(inp)) == 1;
}

bool InputInjector::inject_key_scancode(uint16_t vkey, uint8_t scancode, bool down, bool extended) {
    INPUT inp{};
    inp.type = INPUT_KEYBOARD;
    inp.ki.wVk = vkey;
    inp.ki.wScan = scancode;
    inp.ki.dwFlags = 0;
    if (scancode != 0) {
        inp.ki.dwFlags |= KEYEVENTF_SCANCODE;
    }
    if (extended) {
        inp.ki.dwFlags |= KEYEVENTF_EXTENDEDKEY;
    }
    if (!down) {
        inp.ki.dwFlags |= KEYEVENTF_KEYUP;
    }
    return SendInput(1, &inp, sizeof(inp)) == 1;
}

bool InputInjector::inject_unicode_char(uint16_t utf16_code_unit, bool down) {
    INPUT inp{};
    inp.type = INPUT_KEYBOARD;
    inp.ki.wVk = 0;
    inp.ki.wScan = utf16_code_unit;
    inp.ki.dwFlags = KEYEVENTF_UNICODE | (down ? 0 : KEYEVENTF_KEYUP);
    return SendInput(1, &inp, sizeof(inp)) == 1;
}

bool InputInjector::inject_touch_point(uint32_t pointer_id,
                                       TouchPhase phase,
                                       bool is_stylus,
                                       uint16_t pressure_per_mille,
                                       float norm_x,
                                       float norm_y) {
    if (!touch_initialized_) {
        initialize(max_contacts_);
        if (!touch_initialized_) {
            // Fallback to primary mouse if touch injection is unavailable on restricted session.
            if (phase == TouchPhase::Down) {
                return inject_mouse_button(norm_x, norm_y, 0, true);
            }
            if (phase == TouchPhase::Move) {
                return inject_mouse_move(norm_x, norm_y);
            }
            return inject_mouse_button(norm_x, norm_y, 0, false);
        }
    }

    const POINT pt = map_normalized_to_screen(norm_x, norm_y);
    POINTER_TOUCH_INFO info{};
    info.pointerInfo.pointerType = PT_TOUCH;
    info.pointerInfo.pointerId = pointer_id;
    info.pointerInfo.ptPixelLocation = pt;
    info.touchFlags = TOUCH_FLAG_NONE;
    info.touchMask = TOUCH_MASK_CONTACTAREA | TOUCH_MASK_ORIENTATION | TOUCH_MASK_PRESSURE;
    const LONG radius = is_stylus ? 2 : 8;
    info.rcContact = RECT{pt.x - radius, pt.y - radius, pt.x + radius, pt.y + radius};
    info.orientation = 90;
    info.pressure = std::clamp<uint32_t>(pressure_per_mille, 1, 1024);

    if (phase == TouchPhase::Down) {
        info.pointerInfo.pointerFlags = POINTER_FLAG_DOWN | POINTER_FLAG_INRANGE | POINTER_FLAG_INCONTACT;
        active_touches_[pointer_id] = info;
    } else if (phase == TouchPhase::Move) {
        info.pointerInfo.pointerFlags = POINTER_FLAG_UPDATE | POINTER_FLAG_INRANGE | POINTER_FLAG_INCONTACT;
        active_touches_[pointer_id] = info;
    } else {
        info.pointerInfo.pointerFlags = POINTER_FLAG_UP;
        if (phase == TouchPhase::Cancel) {
            info.pointerInfo.pointerFlags |= POINTER_FLAG_CANCELED;
        }
        active_touches_[pointer_id] = info;
    }

    flush_touch_frame(pointer_id);

    if (phase == TouchPhase::Up || phase == TouchPhase::Cancel) {
        active_touches_.erase(pointer_id);
    } else if (phase == TouchPhase::Down) {
        auto it = active_touches_.find(pointer_id);
        if (it != active_touches_.end()) {
            it->second.pointerInfo.pointerFlags =
                POINTER_FLAG_UPDATE | POINTER_FLAG_INRANGE | POINTER_FLAG_INCONTACT;
        }
    }
    return true;
}

void InputInjector::flush_touch_frame(uint32_t updated_pointer_id) {
    if (active_touches_.empty() || !touch_initialized_) {
        return;
    }
    std::vector<POINTER_TOUCH_INFO> contacts;
    contacts.reserve(active_touches_.size());
    for (auto& [id, info] : active_touches_) {
        if (id != updated_pointer_id) {
            info.pointerInfo.pointerFlags =
                POINTER_FLAG_UPDATE | POINTER_FLAG_INRANGE | POINTER_FLAG_INCONTACT;
        }
        contacts.push_back(info);
    }
    InjectTouchInput(static_cast<UINT32>(contacts.size()), contacts.data());
}

}  // namespace qingkong::win
