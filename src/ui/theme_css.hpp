#pragma once

namespace lr {

// Default dark theme: sans/mono hierarchy, compact spacing, square corners.
inline constexpr const char *kDefaultThemeCss = R"CSS(
* {
  border-radius: 0px;
  outline-width: 0px;
  outline-style: none;
}

entry:focus,
entry:focus-within,
entry:focus-visible,
textview:focus,
textview:focus-within,
textview:focus-visible,
button:focus-visible,
row:focus-visible,
flowboxchild:focus-visible {
  outline: none;
  box-shadow: none;
}

entry selection,
textview text selection,
label selection {
  background-color: #2c2c2c;
  color: #ffffff;
}

window.lr-window {
  background-color: #121212;
  color: #e6e6e6;
  font-family: "Inter", "Google Sans", "IBM Plex Sans", sans-serif;
  font-size: 13.5px;
}

.lr-header-wrap {
  background-color: #1c1c1c;
  border-bottom: 1px solid #2c2c2c;
}

.lr-topbar {
  background-color: #1c1c1c;
  padding: 4px 12px;
  min-height: 24px;
}

.lr-topbar-title {
  color: #ffffff;
  font-family: "Inter", "Google Sans", "IBM Plex Sans", sans-serif;
  font-size: 13.5px;
  font-weight: 600;
}

.lr-topbar-chapter {
  color: #9a9a9a;
  font-family: "Inter", "Google Sans", "IBM Plex Sans", sans-serif;
  font-size: 12.5px;
  font-weight: 400;
}

.lr-sidebar {
  background-color: #1c1c1c;
  border-right: 1px solid #2c2c2c;
  padding: 8px;
}

.lr-section-label {
  color: #9a9a9a;
  font-family: "Inter", "Google Sans", "IBM Plex Sans", sans-serif;
  font-size: 11px;
  font-weight: 600;
  letter-spacing: 0.08em;
  padding: 2px 4px 6px 4px;
  border-bottom: 1px solid #2c2c2c;
  margin-bottom: 4px;
}

.lr-sidebar-list {
  background-color: transparent;
}

.lr-sidebar-list row {
  padding: 4px 8px;
  margin-bottom: 1px;
  color: #d4d4d4;
  border-left: 2px solid transparent;
  font-family: "Inter", "Google Sans", "IBM Plex Sans", sans-serif;
  font-size: 13px;
}

.lr-sidebar-list row:hover {
  background-color: #242424;
  color: #ffffff;
}

.lr-sidebar-list row:selected {
  background-color: #2c2c2c;
  border-left: 2px solid #00afaf;
  color: #ffffff;
  font-weight: 500;
}

.lr-sidebar-meta {
  color: #888888;
  font-family: "Helix Mono", "IBM Plex Mono", monospace;
  font-size: 11.5px;
  margin-left: 8px;
}

.lr-pane-focused {
  border: 1px solid #383838;
}

.lr-pane-unfocused {
  border: 1px solid #1e1e1e;
}

.lr-pane-focused scrollbar,
.lr-pane-unfocused scrollbar {
  background-color: #141414;
}

.lr-modeline {
  background-color: #1c1c1c;
  border-top: 1px solid #2c2c2c;
  padding: 4px 12px;
  min-height: 24px;
}

.lr-modeline-label {
  color: #e6e6e6;
  font-family: "Helix Mono", "IBM Plex Mono", monospace;
  font-size: 12px;
}

.lr-modeline-right {
  color: #9a9a9a;
  font-family: "Helix Mono", "IBM Plex Mono", monospace;
  font-size: 12px;
}

.lr-repl-history {
  background-color: transparent;
  border: none;
  color: #e6e6e6;
  font-family: "Helix Mono", "IBM Plex Mono", monospace;
  font-size: 12.5px;
  padding: 0px 0px 10px 0px;
}

.lr-repl-history text {
  background-color: transparent;
  color: #e6e6e6;
}

.lr-repl-prompt-bar {
  background-color: transparent;
  border: none;
  padding: 10px 0px 2px 0px;
  margin-top: 8px;
}

.lr-repl-prompt-label {
  color: #9a9a9a;
  font-family: "Helix Mono", "IBM Plex Mono", monospace;
  font-size: 12.5px;
  font-weight: 700;
  margin-right: 6px;
}

.lr-repl-entry {
  background-color: transparent;
  color: #ffffff;
  border: none;
  box-shadow: none;
  font-family: "Helix Mono", "IBM Plex Mono", monospace;
  font-size: 12.5px;
  min-height: 24px;
}

.lr-completion-popup {
  background-color: #1c1c1c;
  border: 1px solid #383838;
  box-shadow: 0 8px 20px rgba(0, 0, 0, 0.7);
  padding: 4px;
}

.lr-completion-popup scrolledwindow,
.lr-completion-popup viewport,
.lr-completion-list {
  background-color: #1c1c1c;
}

.lr-completion-list row {
  background-color: #1c1c1c;
  padding: 4px 8px;
  color: #e6e6e6;
}

.lr-completion-list row:hover {
  background-color: #242424;
  color: #ffffff;
}

.lr-completion-list row:selected {
  background-color: #2c2c2c;
  color: #ffffff;
}

.lr-completion-sym {
  font-family: "Helix Mono", "IBM Plex Mono", monospace;
  font-size: 12.5px;
  font-weight: 600;
  color: #ffffff;
}

.lr-completion-doc-popup {
  background-color: #181818;
  border: 1px solid #383838;
  box-shadow: 0 8px 22px rgba(0, 0, 0, 0.76);
  padding: 8px 10px;
}

.lr-completion-doc-title {
  font-family: "Helix Mono", "IBM Plex Mono", monospace;
  font-size: 12px;
  font-weight: 700;
  color: #00afaf;
}

.lr-completion-doc-body {
  font-family: "Inter", "Google Sans", "IBM Plex Sans", sans-serif;
  font-size: 12.5px;
  color: #e6e6e6;
}

.lr-overlay-panel {
  background-color: #181818;
  border: 1px solid #383838;
  box-shadow: 0 12px 32px rgba(0, 0, 0, 0.78);
  padding: 10px 12px;
  min-width: 560px;
}

.lr-overlay-header {
  border-bottom: 1px solid #2c2c2c;
  padding-bottom: 6px;
  margin-bottom: 6px;
}

.lr-overlay-header-compact {
  border-bottom: none;
  padding-bottom: 0px;
  margin-bottom: 0px;
}

.lr-overlay-prompt {
  color: #ffffff;
  font-family: "Inter", "Google Sans", "IBM Plex Sans", sans-serif;
  font-size: 14px;
  font-weight: 600;
  margin-right: 8px;
}

.lr-overlay-entry {
  background-color: #121212;
  color: #ffffff;
  border: 1px solid #2c2c2c;
  padding: 6px 68px 6px 10px;
  font-family: "Helix Mono", "IBM Plex Mono", monospace;
  font-size: 13px;
}

.lr-overlay-entry-no-counter {
  padding-right: 10px;
}

.lr-overlay-entry placeholder {
  color: #9a9a9a;
  opacity: 0.78;
}

.lr-overlay-counter {
  color: #9a9a9a;
  font-family: "Helix Mono", "IBM Plex Mono", monospace;
  font-size: 9.5px;
}

.lr-overlay-panel scrolledwindow,
.lr-overlay-panel viewport,
.lr-overlay-list {
  background-color: #181818;
}

.lr-overlay-list row {
  background-color: #181818;
  color: #e6e6e6;
  padding: 5px 10px;
  margin-bottom: 1px;
  border-left: 2px solid transparent;
}

.lr-overlay-list row:selected {
  background-color: #2c2c2c;
  border-left: 2px solid #ffffff;
}

.lr-overlay-group {
  color: #9a9a9a;
  font-family: "Inter", "Google Sans", "IBM Plex Sans", sans-serif;
  font-size: 11px;
  font-weight: 600;
  letter-spacing: 0.08em;
  padding: 6px 10px 2px 10px;
  margin-top: 2px;
  border-bottom: 1px solid #252525;
}

.lr-overlay-item-title {
  color: #ffffff;
  font-family: "Inter", "Google Sans", "IBM Plex Sans", sans-serif;
  font-size: 13.5px;
  font-weight: 500;
}

.lr-overlay-item-sub {
  color: #9a9a9a;
  font-family: "Inter", "Google Sans", "IBM Plex Sans", sans-serif;
  font-size: 12px;
}

.lr-overlay-item-hint {
  color: #9a9a9a;
  font-family: "Helix Mono", "IBM Plex Mono", monospace;
  font-size: 11.5px;
  margin-left: 12px;
}

.lr-wk-key {
  color: #ffffff;
  font-family: "Helix Mono", "IBM Plex Mono", monospace;
  font-size: 12.5px;
  font-weight: 700;
  min-width: 44px;
}

.lr-wk-prefix-key {
  color: #00afaf;
  font-family: "Helix Mono", "IBM Plex Mono", monospace;
  font-size: 12.5px;
  font-weight: 700;
  min-width: 44px;
}

.lr-wk-group {
  color: #e0a030;
  font-family: "Inter", "Google Sans", "IBM Plex Sans", sans-serif;
  font-size: 12.5px;
  font-weight: 600;
}

.lr-wk-desc {
  color: #cfcfcf;
  font-family: "Inter", "Google Sans", "IBM Plex Sans", sans-serif;
  font-size: 12.5px;
}

.lr-popover-card {
  background-color: #181818;
  border: 1px solid #383838;
  box-shadow: 0 10px 26px rgba(0, 0, 0, 0.78);
  padding: 10px 12px;
}

.lr-popover-text {
  color: #e6e6e6;
  font-family: "Inter", "Google Sans", "IBM Plex Sans", sans-serif;
  font-size: 13px;
}

.lr-toast {
  background-color: #1c1c1c;
  border: 1px solid #383838;
  border-left: 3px solid #9a9a9a;
  box-shadow: 0 6px 18px rgba(0, 0, 0, 0.65);
  padding: 8px 14px;
  color: #e6e6e6;
  font-family: "Inter", "Google Sans", "IBM Plex Sans", sans-serif;
  font-size: 14px;
}

.lr-toast-info {
  border-left-color: #00afaf;
}

.lr-toast-warn {
  border-left-color: #ffd75f;
}

.lr-toast-error {
  border-left-color: #ff5f5f;
}

.lr-text-scroll,
.lr-text-scroll viewport {
  background-color: #121212;
  color: #e6e6e6;
}

.lr-text-view {
  background-color: #121212;
  color: #e6e6e6;
  font-family: "Helix Mono", "IBM Plex Mono", monospace;
  font-size: 16px;
  padding: 12px 16px;
}

.lr-text-view text {
  background-color: #121212;
  color: #e6e6e6;
}

.lr-list-view,
.lr-grid-view,
.lr-sectioned-grid,
.lr-sectioned-list {
  background-color: #121212;
  color: #e6e6e6;
  padding: 12px 16px;
}

.lr-sectioned-grid {
  padding-top: 28px;
}

.lr-series-header {
  border-bottom: 1px solid #2c2c2c;
  padding-bottom: 6px;
  margin-top: 6px;
}

.lr-series-title {
  color: #ffffff;
  font-family: "Inter", "Google Sans", "IBM Plex Sans", sans-serif;
  font-size: 16px;
  font-weight: 700;
}

.lr-series-count {
  color: #9a9a9a;
  font-family: "Helix Mono", "IBM Plex Mono", monospace;
  font-size: 12px;
}

.lr-series-flow {
  background-color: #121212;
}

.lr-series-flow flowboxchild {
  padding: 0px;
  background-color: transparent;
}

.lr-list-card {
  background-color: #1c1c1c;
  border: 1px solid #2c2c2c;
  padding: 8px 10px;
  margin: 4px;
}

.lr-list-view row:selected .lr-list-card,
.lr-grid-view child:selected .lr-list-card,
.lr-series-flow flowboxchild:selected .lr-list-card {
  background-color: #282828;
  border-color: #ffaf00;
}

.lr-list-title {
  color: #ffffff;
  font-family: "Inter", "Google Sans", "IBM Plex Sans", sans-serif;
  font-size: 13.5px;
  font-weight: 600;
}

.lr-list-sub {
  color: #9a9a9a;
  font-family: "Inter", "Google Sans", "IBM Plex Sans", sans-serif;
  font-size: 12px;
}

.lr-list-meta {
  color: #888888;
  font-family: "Helix Mono", "IBM Plex Mono", monospace;
  font-size: 11.5px;
}

/* Floating audio player */
.lr-audio-bar {
  background-color: #1c1c1c;
  border: 1px solid #444444;
  border-radius: 0px;
  box-shadow: 0 10px 28px rgba(0,0,0,0.6);
  color: #e6e6e6;
  min-height: 48px;
  padding: 6px 14px;
}

.lr-audio-btn {
  background-color: transparent;
  background-image: none;
  border: none;
  border-radius: 0px;
  box-shadow: none;
  color: #e6e6e6;
  font-family: "Helix Mono", "IBM Plex Mono", monospace;
  font-size: 18px;
  min-width: 36px;
  min-height: 34px;
  padding: 3px 9px;
}

.lr-audio-btn:hover {
  background-color: #3a3a3a;
  color: #ffffff;
}

.lr-audio-btn.lr-audio-play {
  color: #5fafff;
  font-weight: 700;
  min-width: 42px;
}

.lr-audio-time {
  color: #b0b0b0;
  font-family: "Helix Mono", "IBM Plex Mono", monospace;
  font-size: 13px;
}

.lr-audio-speaker {
  background-color: #1c1c1c;
  border: 1px solid #444444;
  border-radius: 0px;
  color: #5fafff;
  font-family: "Inter", "Google Sans", "IBM Plex Sans", sans-serif;
  font-size: 13px;
  font-weight: 600;
  padding: 2px 7px;
}

.lr-audio-speed {
  background-color: #1c1c1c;
  background-image: none;
  border: 1px solid #444444;
  border-radius: 0px;
  box-shadow: none;
  color: #e6e6e6;
  font-family: "Helix Mono", "IBM Plex Mono", monospace;
  font-size: 13px;
  min-height: 26px;
  padding: 2px 9px;
}

.lr-audio-speed:hover {
  background-color: #3a3a3a;
  color: #ffffff;
}

/* Monochrome-first scrollbars */
scrollbar slider {
  background-color: #2c2c2c;
  min-width: 5px;
  min-height: 5px;
}

scrollbar slider:hover {
  background-color: #484848;
}
)CSS";

} // namespace lr
