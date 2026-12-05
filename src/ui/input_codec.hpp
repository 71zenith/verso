#pragma once

#include "ui/overlay.hpp"

#include <gtk/gtk.h>

#include <cctype>
#include <string>

namespace lr {

// Mechanical keyval <-> key-string table shared by normalize_key_event() and
// parse_key_str(). Alias keyvals map onto the same canonical name (e.g. both
// Tab and ISO_Left_Tab normalize to "TAB").
struct SpecialKeyEntry {
  const char *name;
  guint keyval;
  guint alias_keyval; // 0 means "no alias"
};

inline constexpr SpecialKeyEntry kSpecialKeys[] = {
    {"SPC", GDK_KEY_space, 0},
    {"ESC", GDK_KEY_Escape, 0},
    {"RET", GDK_KEY_Return, GDK_KEY_KP_Enter},
    {"TAB", GDK_KEY_Tab, GDK_KEY_ISO_Left_Tab},
    {"BS", GDK_KEY_BackSpace, 0},
    {"DEL", GDK_KEY_Delete, 0},
    {"UP", GDK_KEY_Up, 0},
    {"DOWN", GDK_KEY_Down, 0},
    {"LEFT", GDK_KEY_Left, 0},
    {"RIGHT", GDK_KEY_Right, 0},
    {"HOME", GDK_KEY_Home, 0},
    {"END", GDK_KEY_End, 0},
    {"PGUP", GDK_KEY_Page_Up, 0},
    {"PGDN", GDK_KEY_Page_Down, 0},
};

inline const char *special_key_name(guint keyval) {
  for (const auto &e : kSpecialKeys) {
    if (keyval == e.keyval || (e.alias_keyval != 0 && keyval == e.alias_keyval))
      return e.name;
  }
  return nullptr;
}

inline guint special_keyval_for_name(const std::string &name) {
  for (const auto &e : kSpecialKeys) {
    if (name == e.name)
      return e.keyval;
  }
  return 0;
}

// Completion tokens are ASCII; shared by the REPL entry (frame.cpp) and the
// eval overlay (overlay.cpp).
inline bool is_eval_sym_char(char c) {
  unsigned char u = static_cast<unsigned char>(c);
  return std::isalnum(u) || c == ':' || c == '-' || c == '_' || c == '/' ||
         c == '*' || c == '?' || c == '!' || c == '+' || c == '<' || c == '>' ||
         c == '=';
}

// Single source of truth for OverlayMode <-> Janet keyword names.
struct OverlayModeEntry {
  OverlayMode mode;
  const char *name;
};

inline constexpr OverlayModeEntry kOverlayModes[] = {
    {OverlayMode::None, "none"},
    {OverlayMode::Picker, "picker"},
    {OverlayMode::Search, "search"},
    {OverlayMode::WhichKey, "key-hints"},
    {OverlayMode::Password, "password"},
    {OverlayMode::Eval, "eval"},
    {OverlayMode::Prompt, "prompt"},
};

inline const char *overlay_mode_name(OverlayMode mode) {
  for (const auto &e : kOverlayModes) {
    if (e.mode == mode)
      return e.name;
  }
  return "none";
}

inline OverlayMode overlay_mode_from_name(const std::string &name) {
  for (const auto &e : kOverlayModes) {
    if (name == e.name)
      return e.mode;
  }
  return OverlayMode::Picker; // unknown mode strings select the picker
}

} // namespace lr
