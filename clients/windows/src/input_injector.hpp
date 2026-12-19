#pragma once

#include <windows.h>

#include <array>
#include <cstddef>
#include <cstdint>
#include <unordered_map>

namespace qingkong::win {

// QKTP Channel 0x30 InputEvent binary opcodes (shared across macOS/iPadOS/Windows/Android).
enum class InputEventKind : uint8_t {
    MouseMove     = 1,
    MouseButton   = 2,
    MouseWheel    = 3,
    MouseRelative = 4,
    KeyEvent      = 5,
    UnicodeChar   = 6,
    TouchPoint    = 7,
};

enum class TouchPhase : uint8_t {
    Down   = 0,
    Move   = 1,
    Up     = 2,
    Cancel = 3,
};

// Injects remote mouse, wheel, keyboard scancode/Unicode, and touch/pen events
// mapped into the target display bounds.
class InputInjector {
public:
    InputInjector() = default;
    ~InputInjector();

    InputInjector(const InputInjector&) = delete;
    InputInjector& operator=(const InputInjector&) = delete;

    bool initialize(uint32_t max_touch_contacts = 10);
    void set_target_display_bounds(RECT bounds) noexcept;
    void release_all();

    // Parses and injects a raw QKTP 0x30 InputEvent binary packet.
    bool handle_packet(const uint8_t* data, size_t len);

    bool inject_mouse_move(float norm_x, float norm_y);
    bool inject_mouse_button(float norm_x, float norm_y, uint8_t button, bool down);
    bool inject_mouse_wheel(float norm_x, float norm_y, int16_t dx, int16_t dy);
    bool inject_mouse_relative(int16_t dx, int16_t dy);
    bool inject_key_scancode(uint16_t vkey, uint8_t scancode, bool down, bool extended);
    bool inject_unicode_char(uint16_t utf16_code_unit, bool down);
    bool inject_touch_point(uint32_t pointer_id,
                            TouchPhase phase,
                            bool is_stylus,
                            uint16_t pressure_per_mille,
                            float norm_x,
                            float norm_y);

private:
    POINT map_normalized_to_screen(float norm_x, float norm_y) const noexcept;
    void map_screen_to_virtual_desktop(POINT pt, LONG& out_abs_x, LONG& out_abs_y) const noexcept;
    void flush_touch_frame(uint32_t updated_pointer_id);

    RECT target_bounds_{0, 0, 1920, 1080};
    bool touch_initialized_ = false;
    uint32_t max_contacts_ = 10;
    uint32_t last_move_seq_ = 0;
    bool has_move_seq_ = false;

    std::unordered_map<uint32_t, POINTER_TOUCH_INFO> active_touches_;
};

}  // namespace qingkong::win
