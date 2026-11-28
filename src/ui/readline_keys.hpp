#pragma once

#include "ui/app.hpp"

#include <gtk/gtk.h>

#include <algorithm>
#include <cctype>
#include <string>

namespace lr {

namespace detail {

inline size_t utf8_char_to_byte(const std::string &s, int char_pos) {
    glong len = g_utf8_strlen(s.c_str(), static_cast<gssize>(s.size()));
    int clamped = std::clamp(char_pos, 0, static_cast<int>(len));
    const char *p = g_utf8_offset_to_pointer(s.c_str(), clamped);
    return static_cast<size_t>(p - s.c_str());
}

inline int utf8_byte_to_char(const std::string &s, size_t byte_off) {
    size_t clamped = std::min(byte_off, s.size());
    return static_cast<int>(g_utf8_pointer_to_offset(s.c_str(), s.c_str() + clamped));
}

inline bool is_word_codepoint(gunichar uc) {
    return g_unichar_isalnum(uc) || uc == '_';
}

inline size_t word_backward_byte(const std::string &s, size_t pos_byte, bool whitespace_delim) {
    const char *base = s.c_str();
    const char *cur = base + std::min(pos_byte, s.size());
    if (whitespace_delim) {
        while (cur > base) {
            const char *prev = g_utf8_find_prev_char(base, cur);
            if (!prev) break;
            if (!g_unichar_isspace(g_utf8_get_char(prev))) break;
            cur = prev;
        }
        while (cur > base) {
            const char *prev = g_utf8_find_prev_char(base, cur);
            if (!prev) break;
            if (g_unichar_isspace(g_utf8_get_char(prev))) break;
            cur = prev;
        }
    } else {
        while (cur > base) {
            const char *prev = g_utf8_find_prev_char(base, cur);
            if (!prev) break;
            if (is_word_codepoint(g_utf8_get_char(prev))) break;
            cur = prev;
        }
        while (cur > base) {
            const char *prev = g_utf8_find_prev_char(base, cur);
            if (!prev) break;
            if (!is_word_codepoint(g_utf8_get_char(prev))) break;
            cur = prev;
        }
    }
    return static_cast<size_t>(cur - base);
}

inline size_t word_forward_byte(const std::string &s, size_t pos_byte) {
    const char *base = s.c_str();
    const char *end = base + s.size();
    const char *cur = base + std::min(pos_byte, s.size());
    while (cur < end && !is_word_codepoint(g_utf8_get_char(cur))) {
        cur = g_utf8_next_char(cur);
    }
    while (cur < end && is_word_codepoint(g_utf8_get_char(cur))) {
        cur = g_utf8_next_char(cur);
    }
    return static_cast<size_t>(cur - base);
}

inline void replace_entry_span(GtkEditable *ed,
                               const std::string &cur_text,
                               size_t start_byte,
                               size_t end_byte,
                               const std::string &replacement,
                               int new_cursor_char,
                               std::string *kill_ring = nullptr) {
    start_byte = std::min(start_byte, cur_text.size());
    end_byte = std::clamp(end_byte, start_byte, cur_text.size());
    if (kill_ring && end_byte > start_byte) {
        *kill_ring = cur_text.substr(start_byte, end_byte - start_byte);
    }
    std::string next = cur_text.substr(0, start_byte) + replacement + cur_text.substr(end_byte);
    gtk_editable_set_text(ed, next.c_str());
    int clamped = std::max(0, new_cursor_char);
    gtk_editable_set_position(ed, clamped);
    gtk_editable_select_region(ed, clamped, clamped);
}

} // namespace detail

inline bool handle_readline_entry_key(GtkEntry *entry,
                                      guint keyval,
                                      GdkModifierType state,
                                      std::string &kill_ring,
                                      bool allow_clipboard_out = true) {
    if (!entry) return false;
    GtkEditable *ed = GTK_EDITABLE(entry);
    if (!gtk_entry_get_visibility(entry)) {
        allow_clipboard_out = false;
    }

    bool ctrl = (state & GDK_CONTROL_MASK) != 0;
    bool alt = (state & GDK_ALT_MASK) != 0;
    if (!ctrl && !alt) return false;

    const char *raw = gtk_editable_get_text(ed);
    std::string s = raw ? raw : "";
    int char_len = static_cast<int>(g_utf8_strlen(s.c_str(), static_cast<gssize>(s.size())));
    int char_pos = std::clamp(gtk_editable_get_position(ed), 0, char_len);
    size_t pos_byte = detail::utf8_char_to_byte(s, char_pos);

    int sel_a = 0, sel_b = 0;
    bool has_sel = gtk_editable_get_selection_bounds(ed, &sel_a, &sel_b) == TRUE && sel_a != sel_b;
    if (sel_a > sel_b) std::swap(sel_a, sel_b);
    size_t sel_start_byte = has_sel ? detail::utf8_char_to_byte(s, sel_a) : pos_byte;
    size_t sel_end_byte = has_sel ? detail::utf8_char_to_byte(s, sel_b) : pos_byte;

    if (ctrl && !alt) {
        switch (keyval) {
        case GDK_KEY_a:
        case GDK_KEY_A:
            gtk_editable_set_position(ed, 0);
            gtk_editable_select_region(ed, 0, 0);
            return true;
        case GDK_KEY_e:
        case GDK_KEY_E:
            gtk_editable_set_position(ed, char_len);
            gtk_editable_select_region(ed, char_len, char_len);
            return true;
        case GDK_KEY_b:
        case GDK_KEY_B: {
            int p = std::max(0, char_pos - 1);
            gtk_editable_set_position(ed, p);
            gtk_editable_select_region(ed, p, p);
            return true;
        }
        case GDK_KEY_f:
        case GDK_KEY_F: {
            int p = std::min(char_len, char_pos + 1);
            gtk_editable_set_position(ed, p);
            gtk_editable_select_region(ed, p, p);
            return true;
        }
        case GDK_KEY_h:
        case GDK_KEY_H:
            if (has_sel) {
                detail::replace_entry_span(ed, s, sel_start_byte, sel_end_byte, "", sel_a);
            } else if (pos_byte > 0) {
                const char *prev = g_utf8_find_prev_char(s.c_str(), s.c_str() + pos_byte);
                size_t pb = prev ? static_cast<size_t>(prev - s.c_str()) : 0;
                detail::replace_entry_span(ed, s, pb, pos_byte, "", std::max(0, char_pos - 1));
            }
            return true;
        case GDK_KEY_d:
        case GDK_KEY_D:
            if (has_sel) {
                detail::replace_entry_span(ed, s, sel_start_byte, sel_end_byte, "", sel_a);
            } else if (pos_byte < s.size()) {
                const char *nxt = g_utf8_next_char(s.c_str() + pos_byte);
                size_t nb = nxt ? static_cast<size_t>(nxt - s.c_str()) : s.size();
                detail::replace_entry_span(ed, s, pos_byte, nb, "", char_pos);
            }
            return true;
        case GDK_KEY_k:
        case GDK_KEY_K:
            detail::replace_entry_span(ed, s, pos_byte, s.size(), "", char_pos, &kill_ring);
            return true;
        case GDK_KEY_u:
        case GDK_KEY_U:
            detail::replace_entry_span(ed, s, 0, pos_byte, "", 0, &kill_ring);
            return true;
        case GDK_KEY_w:
        case GDK_KEY_W: {
            size_t ws = detail::word_backward_byte(s, pos_byte, true);
            int wc = detail::utf8_byte_to_char(s, ws);
            detail::replace_entry_span(ed, s, ws, pos_byte, "", wc, &kill_ring);
            return true;
        }
        case GDK_KEY_t:
        case GDK_KEY_T: {
            if (char_len < 2 || char_pos == 0) return true;
            int idx_a = (char_pos >= char_len) ? (char_len - 2) : (char_pos - 1);
            int idx_b = idx_a + 1;
            size_t a0 = detail::utf8_char_to_byte(s, idx_a);
            size_t b0 = detail::utf8_char_to_byte(s, idx_b);
            size_t b1 = detail::utf8_char_to_byte(s, idx_b + 1);
            std::string swapped = s.substr(b0, b1 - b0) + s.substr(a0, b0 - a0);
            detail::replace_entry_span(ed, s, a0, b1, swapped, std::min(char_len, idx_b + 1));
            return true;
        }
        case GDK_KEY_y:
        case GDK_KEY_Y:
            if (!kill_ring.empty()) {
                size_t a = has_sel ? sel_start_byte : pos_byte;
                size_t b = has_sel ? sel_end_byte : pos_byte;
                int base_c = has_sel ? sel_a : char_pos;
                int ins_chars = static_cast<int>(g_utf8_strlen(kill_ring.c_str(), static_cast<gssize>(kill_ring.size())));
                detail::replace_entry_span(ed, s, a, b, kill_ring, base_c + ins_chars);
            }
            return true;
        case GDK_KEY_c:
        case GDK_KEY_C:
            if (!allow_clipboard_out) return false;
            if (has_sel) {
                App::instance().clipboard_set(s.substr(sel_start_byte, sel_end_byte - sel_start_byte));
            } else if (!s.empty()) {
                App::instance().clipboard_set(s);
            }
            return true;
        case GDK_KEY_x:
        case GDK_KEY_X:
            if (!allow_clipboard_out) return false;
            if (has_sel) {
                App::instance().clipboard_set(s.substr(sel_start_byte, sel_end_byte - sel_start_byte));
                detail::replace_entry_span(ed, s, sel_start_byte, sel_end_byte, "", sel_a);
            } else if (!s.empty()) {
                App::instance().clipboard_set(s);
                detail::replace_entry_span(ed, s, 0, s.size(), "", 0);
            }
            return true;
        case GDK_KEY_v:
        case GDK_KEY_V: {
            std::string clip = App::instance().clipboard_get_sync();
            for (char &ch : clip) {
                if (ch == '\r' || ch == '\n') ch = ' ';
            }
            if (!clip.empty()) {
                size_t a = has_sel ? sel_start_byte : pos_byte;
                size_t b = has_sel ? sel_end_byte : pos_byte;
                int base_c = has_sel ? sel_a : char_pos;
                int ins_chars = static_cast<int>(g_utf8_strlen(clip.c_str(), static_cast<gssize>(clip.size())));
                detail::replace_entry_span(ed, s, a, b, clip, base_c + ins_chars);
            }
            return true;
        }
        default:
            break;
        }
    }

    if (alt && !ctrl) {
        switch (keyval) {
        case GDK_KEY_b:
        case GDK_KEY_B: {
            size_t wb = detail::word_backward_byte(s, pos_byte, false);
            int wc = detail::utf8_byte_to_char(s, wb);
            gtk_editable_set_position(ed, wc);
            gtk_editable_select_region(ed, wc, wc);
            return true;
        }
        case GDK_KEY_f:
        case GDK_KEY_F: {
            size_t wf = detail::word_forward_byte(s, pos_byte);
            int wc = detail::utf8_byte_to_char(s, wf);
            gtk_editable_set_position(ed, wc);
            gtk_editable_select_region(ed, wc, wc);
            return true;
        }
        case GDK_KEY_d:
        case GDK_KEY_D: {
            size_t wf = detail::word_forward_byte(s, pos_byte);
            detail::replace_entry_span(ed, s, pos_byte, wf, "", char_pos, &kill_ring);
            return true;
        }
        case GDK_KEY_BackSpace: {
            size_t wb = detail::word_backward_byte(s, pos_byte, false);
            int wc = detail::utf8_byte_to_char(s, wb);
            detail::replace_entry_span(ed, s, wb, pos_byte, "", wc, &kill_ring);
            return true;
        }
        default:
            break;
        }
    }

    return false;
}

} // namespace lr
