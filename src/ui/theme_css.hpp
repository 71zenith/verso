#pragma once
// Shared CSS declarations are emitted via macros so the generated stylesheet is byte-identical.
#define LR_CSS_D(prop, value) "  " prop ": " value ";\n"
#define LR_CSS_SANS LR_CSS_D("font-family", "\"Inter\", \"Google Sans\", \"IBM Plex Sans\", sans-serif")
#define LR_CSS_MONO LR_CSS_D("font-family", "\"Helix Mono\", \"IBM Plex Mono\", monospace")
#define LR_CSS_B0 LR_CSS_D("color", "#9a9a9a") LR_CSS_SANS LR_CSS_D("font-size", "11px") LR_CSS_D("font-weight", "600") LR_CSS_D("letter-spacing", "0.08em")
#define LR_CSS_B1 LR_CSS_D("color", "#ffffff") LR_CSS_SANS LR_CSS_D("font-size", "13.5px") LR_CSS_D("font-weight", "600")
#define LR_CSS_B2 LR_CSS_MONO LR_CSS_D("font-size", "12.5px") LR_CSS_D("font-weight", "700") LR_CSS_D("min-width", "44px")
#define LR_CSS_B3 LR_CSS_D("border-radius", "0px") LR_CSS_D("box-shadow", "none") LR_CSS_D("color", "#e6e6e6") LR_CSS_MONO
#define LR_CSS_B4 LR_CSS_D("color", "#888888") LR_CSS_MONO LR_CSS_D("font-size", "11.5px")
#define LR_CSS_B5 LR_CSS_D("color", "#9a9a9a") LR_CSS_MONO LR_CSS_D("font-size", "12px")
#define LR_CSS_B6 LR_CSS_D("color", "#9a9a9a") LR_CSS_SANS LR_CSS_D("font-size", "12px")
#define LR_CSS_B7 LR_CSS_D("background-color", "#1c1c1c") LR_CSS_D("border", "1px solid #444444") LR_CSS_D("border-radius", "0px")
#define LR_CSS_B8 LR_CSS_D("background-color", "#121212") LR_CSS_D("color", "#e6e6e6")
#define LR_CSS_B9 LR_CSS_SANS LR_CSS_D("font-size", "12.5px")
#define LR_CSS_B10 LR_CSS_SANS LR_CSS_D("font-size", "13px")
#define LR_CSS_B11 LR_CSS_D("background-color", "#181818") LR_CSS_D("border", "1px solid #383838")
#define LR_CSS_B12 LR_CSS_D("background-color", "#2c2c2c") LR_CSS_D("color", "#ffffff")
#define LR_CSS_B13 LR_CSS_D("padding", "4px 12px") LR_CSS_D("min-height", "24px")
#define LR_CSS_B14 LR_CSS_D("background-color", "#242424") LR_CSS_D("color", "#ffffff")
#define LR_CSS_B15 LR_CSS_D("background-color", "transparent") LR_CSS_D("border", "none")
#define LR_CSS_B16 LR_CSS_D("background-color", "#1c1c1c") LR_CSS_D("border", "1px solid #383838")
#define LR_CSS_B17 LR_CSS_D("border-bottom", "1px solid #2c2c2c") LR_CSS_D("padding-bottom", "6px")
#define LR_CSS_B18 LR_CSS_SANS LR_CSS_D("font-size", "14px")
#define LR_CSS_B19 LR_CSS_D("background-color", "#3a3a3a") LR_CSS_D("color", "#ffffff")
#define LR_CSS_RULE(sel, body) sel " {\n" body "}\n\n"
#define LR_CSS_LAST(sel, body) sel " {\n" body "}\n"

namespace lr {

// Default dark theme: sans/mono hierarchy, compact spacing, square corners.
inline constexpr const char *kDefaultThemeCss =
    "\n"
    LR_CSS_RULE("*",LR_CSS_D("border-radius", "0px") LR_CSS_D("outline-width", "0px")
        LR_CSS_D("outline-style", "none"))
    LR_CSS_RULE("entry:focus,\nentry:focus-within,\nentry:focus-visible,\ntextview:focus,\ntextview:focus-within,\ntextview:focus-visible,\nbutton:focus-visible,\nrow:focus-visible,\nflowboxchild:focus-visible",
        LR_CSS_D("outline", "none") LR_CSS_D("box-shadow", "none"))
    LR_CSS_RULE("entry selection,\ntextview text selection,\nlabel selection",LR_CSS_B12)
    LR_CSS_RULE("window.lr-window",LR_CSS_B8 LR_CSS_SANS LR_CSS_D("font-size", "13.5px"))
    LR_CSS_RULE(".lr-header-wrap",LR_CSS_D("background-color", "#1c1c1c")
        LR_CSS_D("border-bottom", "1px solid #2c2c2c"))
    LR_CSS_RULE(".lr-topbar",LR_CSS_D("background-color", "#1c1c1c") LR_CSS_B13)
    LR_CSS_RULE(".lr-topbar-title",LR_CSS_B1)
    LR_CSS_RULE(".lr-topbar-chapter",LR_CSS_D("color", "#9a9a9a") LR_CSS_B9 LR_CSS_D("font-weight", "400"))
    LR_CSS_RULE(".lr-sidebar",LR_CSS_D("background-color", "#1c1c1c")
        LR_CSS_D("border-right", "1px solid #2c2c2c") LR_CSS_D("padding", "8px"))
    LR_CSS_RULE(".lr-section-label",LR_CSS_B0 LR_CSS_D("padding", "2px 4px 6px 4px")
        LR_CSS_D("border-bottom", "1px solid #2c2c2c") LR_CSS_D("margin-bottom", "4px"))
    LR_CSS_RULE(".lr-sidebar-list",LR_CSS_D("background-color", "transparent"))
    LR_CSS_RULE(".lr-sidebar-list row",LR_CSS_D("padding", "4px 8px") LR_CSS_D("margin-bottom", "1px")
        LR_CSS_D("color", "#d4d4d4") LR_CSS_D("border-left", "2px solid transparent") LR_CSS_B10)
    LR_CSS_RULE(".lr-sidebar-list row:hover",LR_CSS_B14)
    LR_CSS_RULE(".lr-sidebar-list row:selected",LR_CSS_D("background-color", "#2c2c2c")
        LR_CSS_D("border-left", "2px solid #00afaf") LR_CSS_D("color", "#ffffff")
        LR_CSS_D("font-weight", "500"))
    LR_CSS_RULE(".lr-sidebar-meta",LR_CSS_B4 LR_CSS_D("margin-left", "8px"))
    LR_CSS_RULE(".lr-pane-focused",LR_CSS_D("border", "1px solid #383838"))
    LR_CSS_RULE(".lr-pane-unfocused",LR_CSS_D("border", "1px solid #1e1e1e"))
    LR_CSS_RULE(".lr-pane-focused scrollbar,\n.lr-pane-unfocused scrollbar",
        LR_CSS_D("background-color", "#141414"))
    LR_CSS_RULE(".lr-modeline",LR_CSS_D("background-color", "#1c1c1c")
        LR_CSS_D("border-top", "1px solid #2c2c2c") LR_CSS_B13)
    LR_CSS_RULE(".lr-modeline-label",LR_CSS_D("color", "#e6e6e6") LR_CSS_MONO LR_CSS_D("font-size", "12px"))
    LR_CSS_RULE(".lr-modeline-right",LR_CSS_B5)
    LR_CSS_RULE(".lr-repl-history",LR_CSS_B15 LR_CSS_D("color", "#e6e6e6") LR_CSS_MONO
        LR_CSS_D("font-size", "12.5px") LR_CSS_D("padding", "0px 0px 10px 0px"))
    LR_CSS_RULE(".lr-repl-history text",LR_CSS_D("background-color", "transparent")
        LR_CSS_D("color", "#e6e6e6"))
    LR_CSS_RULE(".lr-repl-prompt-bar",LR_CSS_B15 LR_CSS_D("padding", "10px 0px 2px 0px")
        LR_CSS_D("margin-top", "8px"))
    LR_CSS_RULE(".lr-repl-prompt-label",LR_CSS_D("color", "#9a9a9a") LR_CSS_MONO
        LR_CSS_D("font-size", "12.5px") LR_CSS_D("font-weight", "700") LR_CSS_D("margin-right", "6px"))
    LR_CSS_RULE(".lr-repl-entry",LR_CSS_D("background-color", "transparent") LR_CSS_D("color", "#ffffff")
        LR_CSS_D("border", "none") LR_CSS_D("box-shadow", "none") LR_CSS_MONO LR_CSS_D("font-size", "12.5px")
        LR_CSS_D("min-height", "24px"))
    LR_CSS_RULE(".lr-completion-popup",LR_CSS_B16 LR_CSS_D("box-shadow", "0 8px 20px rgba(0, 0, 0, 0.7)")
        LR_CSS_D("padding", "4px"))
    LR_CSS_RULE(".lr-completion-popup scrolledwindow,\n.lr-completion-popup viewport,\n.lr-completion-list",
        LR_CSS_D("background-color", "#1c1c1c"))
    LR_CSS_RULE(".lr-completion-list row",LR_CSS_D("background-color", "#1c1c1c")
        LR_CSS_D("padding", "4px 8px") LR_CSS_D("color", "#e6e6e6"))
    LR_CSS_RULE(".lr-completion-list row:hover",LR_CSS_B14)
    LR_CSS_RULE(".lr-completion-list row:selected",LR_CSS_B12)
    LR_CSS_RULE(".lr-completion-sym",LR_CSS_MONO LR_CSS_D("font-size", "12.5px") LR_CSS_D("font-weight", "600")
        LR_CSS_D("color", "#ffffff"))
    LR_CSS_RULE(".lr-completion-doc-popup",LR_CSS_B11 LR_CSS_D("box-shadow", "0 8px 22px rgba(0, 0, 0, 0.76)")
        LR_CSS_D("padding", "8px 10px"))
    LR_CSS_RULE(".lr-completion-doc-title",LR_CSS_MONO LR_CSS_D("font-size", "12px")
        LR_CSS_D("font-weight", "700") LR_CSS_D("color", "#00afaf"))
    LR_CSS_RULE(".lr-completion-doc-body",LR_CSS_B9 LR_CSS_D("color", "#e6e6e6"))
    LR_CSS_RULE(".lr-overlay-panel",LR_CSS_B11 LR_CSS_D("box-shadow", "0 12px 32px rgba(0, 0, 0, 0.78)")
        LR_CSS_D("padding", "10px 12px") LR_CSS_D("min-width", "560px"))
    LR_CSS_RULE(".lr-overlay-header",LR_CSS_B17 LR_CSS_D("margin-bottom", "6px"))
    LR_CSS_RULE(".lr-overlay-header-compact",LR_CSS_D("border-bottom", "none")
        LR_CSS_D("padding-bottom", "0px") LR_CSS_D("margin-bottom", "0px"))
    LR_CSS_RULE(".lr-overlay-prompt",LR_CSS_D("color", "#ffffff") LR_CSS_B18 LR_CSS_D("font-weight", "600")
        LR_CSS_D("margin-right", "8px"))
    LR_CSS_RULE(".lr-overlay-entry",LR_CSS_D("background-color", "#121212") LR_CSS_D("color", "#ffffff")
        LR_CSS_D("border", "1px solid #2c2c2c") LR_CSS_D("padding", "6px 68px 6px 10px") LR_CSS_MONO
        LR_CSS_D("font-size", "13px"))
    LR_CSS_RULE(".lr-overlay-entry-no-counter",LR_CSS_D("padding-right", "10px"))
    LR_CSS_RULE(".lr-overlay-entry placeholder",LR_CSS_D("color", "#9a9a9a") LR_CSS_D("opacity", "0.78"))
    LR_CSS_RULE(".lr-overlay-counter",LR_CSS_D("color", "#9a9a9a") LR_CSS_MONO LR_CSS_D("font-size", "9.5px"))
    LR_CSS_RULE(".lr-overlay-panel scrolledwindow,\n.lr-overlay-panel viewport,\n.lr-overlay-list",
        LR_CSS_D("background-color", "#181818"))
    LR_CSS_RULE(".lr-overlay-list row",LR_CSS_D("background-color", "#181818") LR_CSS_D("color", "#e6e6e6")
        LR_CSS_D("padding", "5px 10px") LR_CSS_D("margin-bottom", "1px")
        LR_CSS_D("border-left", "2px solid transparent"))
    LR_CSS_RULE(".lr-overlay-list row:selected",LR_CSS_D("background-color", "#2c2c2c")
        LR_CSS_D("border-left", "2px solid #ffffff"))
    LR_CSS_RULE(".lr-overlay-group",LR_CSS_B0 LR_CSS_D("padding", "6px 10px 2px 10px")
        LR_CSS_D("margin-top", "2px") LR_CSS_D("border-bottom", "1px solid #252525"))
    LR_CSS_RULE(".lr-overlay-item-title",LR_CSS_D("color", "#ffffff") LR_CSS_SANS
        LR_CSS_D("font-size", "13.5px") LR_CSS_D("font-weight", "500"))
    LR_CSS_RULE(".lr-overlay-item-sub",LR_CSS_B6)
    LR_CSS_RULE(".lr-overlay-item-hint",LR_CSS_D("color", "#9a9a9a") LR_CSS_MONO
        LR_CSS_D("font-size", "11.5px") LR_CSS_D("margin-left", "12px"))
    LR_CSS_RULE(".lr-wk-key",LR_CSS_D("color", "#ffffff") LR_CSS_B2)
    LR_CSS_RULE(".lr-wk-prefix-key",LR_CSS_D("color", "#00afaf") LR_CSS_B2)
    LR_CSS_RULE(".lr-wk-group",LR_CSS_D("color", "#e0a030") LR_CSS_B9 LR_CSS_D("font-weight", "600"))
    LR_CSS_RULE(".lr-wk-desc",LR_CSS_D("color", "#cfcfcf") LR_CSS_B9)
    LR_CSS_RULE(".lr-popover-card",LR_CSS_B11 LR_CSS_D("box-shadow", "0 10px 26px rgba(0, 0, 0, 0.78)")
        LR_CSS_D("padding", "10px 12px"))
    LR_CSS_RULE(".lr-popover-text",LR_CSS_D("color", "#e6e6e6") LR_CSS_B10)
    LR_CSS_RULE(".lr-toast",LR_CSS_B16 LR_CSS_D("border-left", "3px solid #9a9a9a")
        LR_CSS_D("box-shadow", "0 6px 18px rgba(0, 0, 0, 0.65)") LR_CSS_D("padding", "8px 14px")
        LR_CSS_D("color", "#e6e6e6") LR_CSS_B18)
    LR_CSS_RULE(".lr-toast-info",LR_CSS_D("border-left-color", "#00afaf"))
    LR_CSS_RULE(".lr-toast-warn",LR_CSS_D("border-left-color", "#ffd75f"))
    LR_CSS_RULE(".lr-toast-error",LR_CSS_D("border-left-color", "#ff5f5f"))
    LR_CSS_RULE(".lr-text-scroll,\n.lr-text-scroll viewport",LR_CSS_B8)
    LR_CSS_RULE(".lr-text-view",LR_CSS_B8 LR_CSS_MONO LR_CSS_D("font-size", "16px")
        LR_CSS_D("padding", "12px 16px"))
    LR_CSS_RULE(".lr-text-view text",LR_CSS_B8)
    LR_CSS_RULE(".lr-list-view,\n.lr-grid-view,\n.lr-sectioned-grid,\n.lr-sectioned-list",LR_CSS_B8
        LR_CSS_D("padding", "12px 16px"))
    LR_CSS_RULE(".lr-sectioned-grid",LR_CSS_D("padding-top", "28px"))
    LR_CSS_RULE(".lr-series-header",LR_CSS_B17 LR_CSS_D("margin-top", "6px"))
    LR_CSS_RULE(".lr-series-title",LR_CSS_D("color", "#ffffff") LR_CSS_SANS LR_CSS_D("font-size", "16px")
        LR_CSS_D("font-weight", "700"))
    LR_CSS_RULE(".lr-series-count",LR_CSS_B5)
    LR_CSS_RULE(".lr-series-flow",LR_CSS_D("background-color", "#121212"))
    LR_CSS_RULE(".lr-series-flow flowboxchild",LR_CSS_D("padding", "0px")
        LR_CSS_D("background-color", "transparent"))
    LR_CSS_RULE(".lr-list-card",LR_CSS_D("background-color", "#1c1c1c") LR_CSS_D("border", "1px solid #2c2c2c")
        LR_CSS_D("padding", "8px 10px") LR_CSS_D("margin", "4px"))
    LR_CSS_RULE(".lr-list-view row:selected .lr-list-card,\n.lr-grid-view child:selected .lr-list-card,\n.lr-series-flow flowboxchild:selected .lr-list-card",
        LR_CSS_D("background-color", "#282828") LR_CSS_D("border-color", "#ffaf00"))
    LR_CSS_RULE(".lr-list-title",LR_CSS_B1)
    LR_CSS_RULE(".lr-list-sub",LR_CSS_B6)
    LR_CSS_RULE(".lr-list-meta",LR_CSS_B4)
    "/* Floating audio player */\n"
    "/* Floating audio player */"
    ".lr-audio-bar {"
    "  background-color: #1c1c1c;"
    "  border: 1px solid #444444;"
    "  border-radius: 12px;"
    "  box-shadow: 0 10px 28px rgba(0,0,0,0.6);"
    "  color: #e6e6e6;"
    "  min-height: 48px;"
    "  padding: 6px 14px;"
    "}"
    ""
    ".lr-audio-btn {"
    "  background-color: transparent;"
    "  background-image: none;"
    "  border: none;"
    "  border-radius: 6px;"
    "  box-shadow: none;"
    "  color: #e6e6e6;"
    "  font-family: \"Helix Mono\", \"IBM Plex Mono\", monospace;"
    "  font-size: 18px;"
    "  min-width: 36px;"
    "  min-height: 34px;"
    "  padding: 3px 9px;"
    "}"
    ""
    ".lr-audio-btn:hover {"
    "  background-color: #3a3a3a;"
    "  color: #ffffff;"
    "}"
    ""
    ".lr-audio-btn.lr-audio-play {"
    "  color: #5fafff;"
    "  font-weight: 700;"
    "  min-width: 42px;"
    "}"
    ""
    ".lr-audio-time {"
    "  color: #b0b0b0;"
    "  font-family: \"Helix Mono\", \"IBM Plex Mono\", monospace;"
    "  font-size: 13px;"
    "}"
    ""
    ".lr-audio-speaker {"
    "  background-color: #1c1c1c;"
    "  border: 1px solid #444444;"
    "  border-radius: 5px;"
    "  color: #5fafff;"
    "  font-family: \"Google Sans\", \"IBM Plex Sans\", sans-serif;"
    "  font-size: 13px;"
    "  font-weight: 600;"
    "  padding: 2px 7px;"
    "}"
    ""
    ".lr-audio-speed {"
    "  background-color: #1c1c1c;"
    "  background-image: none;"
    "  border: 1px solid #444444;"
    "  border-radius: 5px;"
    "  box-shadow: none;"
    "  color: #e6e6e6;"
    "  font-family: \"Helix Mono\", \"IBM Plex Mono\", monospace;"
    "  font-size: 13px;"
    "  min-height: 26px;"
    "  padding: 2px 9px;"
    "}"
    ""
    ".lr-audio-speed:hover {"
    "  background-color: #3a3a3a;"
    "  color: #ffffff;"
    "}"
    ""
    "/* Monochrome-first scrollbars */\n"
    LR_CSS_RULE("scrollbar slider",LR_CSS_D("background-color", "#2c2c2c") LR_CSS_D("min-width", "5px")
        LR_CSS_D("min-height", "5px"))
    LR_CSS_LAST("scrollbar slider:hover",LR_CSS_D("background-color", "#484848"))
    ;

} // namespace lr
#undef LR_CSS_D
#undef LR_CSS_SANS
#undef LR_CSS_MONO
#undef LR_CSS_B0
#undef LR_CSS_B1
#undef LR_CSS_B2
#undef LR_CSS_B3
#undef LR_CSS_B4
#undef LR_CSS_B5
#undef LR_CSS_B6
#undef LR_CSS_B7
#undef LR_CSS_B8
#undef LR_CSS_B9
#undef LR_CSS_B10
#undef LR_CSS_B11
#undef LR_CSS_B12
#undef LR_CSS_B13
#undef LR_CSS_B14
#undef LR_CSS_B15
#undef LR_CSS_B16
#undef LR_CSS_B17
#undef LR_CSS_B18
#undef LR_CSS_B19
#undef LR_CSS_RULE
#undef LR_CSS_LAST
