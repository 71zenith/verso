#pragma once

namespace lr {

// Default Base16 :verso-dark theme with Sans/Mono typography hierarchy and generous spacing
inline constexpr const char *kDefaultThemeCss = R"CSS(
* {
  border-radius: 0px;
}

window.lr-window {
  background-color: #121212;
  color: #eeeeee;
  font-family: "Google Sans", "IBM Plex Sans", sans-serif;
  font-size: 14px;
}

.lr-header-wrap {
  background-color: #262626;
  border-bottom: 1px solid #3a3a3a;
}

.lr-topbar {
  background-color: #262626;
  padding: 8px 16px;
  min-height: 38px;
}

.lr-topbar-lambda {
  font-family: "Helix Mono", "IBM Plex Mono", monospace;
  font-size: 16px;
  font-weight: 700;
  color: #00afaf;
  margin-right: 12px;
}

.lr-topbar-title {
  font-family: "Google Sans", "IBM Plex Sans", sans-serif;
  font-size: 16px;
  font-weight: 500;
  color: #ffffff;
}

.lr-topbar-chapter {
  font-family: "Google Sans", "IBM Plex Sans", sans-serif;
  font-size: 13px;
  font-weight: 400;
  color: #5fd7d7;
  margin-left: 12px;
}

.lr-sidebar {
  background-color: #262626;
  border-right: 1px solid #3a3a3a;
  min-width: 300px;
  padding: 14px;
}

.lr-section-label {
  font-family: "Helix Mono", "IBM Plex Mono", monospace;
  font-size: 12px;
  font-weight: 600;
  letter-spacing: 0.08em;
  color: #00afaf;
  padding: 4px 10px 10px 10px;
  margin-bottom: 6px;
  border-bottom: 1px solid #3a3a3a;
}

.lr-sidebar-list {
  background-color: transparent;
  color: #eeeeee;
}

.lr-sidebar-list row {
  font-family: "Google Sans", "IBM Plex Sans", sans-serif;
  padding: 7px 10px;
  color: #e4e4e4;
  font-size: 14px;
  margin-bottom: 2px;
}

.lr-sidebar-list row:hover {
  background-color: #3a3a3a;
}

.lr-sidebar-list row:selected {
  background-color: #3a3a3a;
  border-left: 3px solid #00afaf;
  color: #ffffff;
  font-weight: 500;
}

.lr-sidebar-meta {
  font-family: "Helix Mono", "IBM Plex Mono", monospace;
  font-size: 12px;
  color: #87d7ff;
  margin-left: 12px;
}

.lr-pane-focused {
  border: 1px solid #4e4e4e;
}

.lr-pane-unfocused {
  border: 1px solid #262626;
}

paned > separator {
  background-color: #3a3a3a;
  min-width: 1px;
  min-height: 1px;
}

.lr-modeline {
  background-color: #262626;
  border-top: 1px solid #3a3a3a;
  padding: 8px 16px;
  min-height: 36px;
}

.lr-modeline-label {
  font-family: "Helix Mono", "IBM Plex Mono", monospace;
  font-size: 12.5px;
  color: #e4e4e4;
}

.lr-modeline-right {
  font-family: "Helix Mono", "IBM Plex Mono", monospace;
  font-size: 12.5px;
  color: #eeeeee;
}

.lr-repl-drawer {
  background-color: #262626;
  border-top: 1px solid #3a3a3a;
  padding: 4px 0px;
}

.lr-repl-history {
  background-color: #121212;
  color: #eeeeee;
  font-family: "Helix Mono", "IBM Plex Mono", monospace;
  font-size: 13.5px;
  padding: 12px 16px;
}

.lr-repl-history text {
  background-color: #121212;
  color: #eeeeee;
}

.lr-repl-prompt-bar {
  background-color: #262626;
  border-top: 1px solid #3a3a3a;
  padding: 12px 16px;
}

.lr-repl-prompt-label {
  font-family: "Helix Mono", "IBM Plex Mono", monospace;
  font-size: 13.5px;
  font-weight: 700;
  color: #af87ff;
  margin-right: 10px;
}

.lr-repl-entry {
  background-color: #121212;
  color: #eeeeee;
  border: 1px solid #4e4e4e;
  box-shadow: none;
  font-family: "Helix Mono", "IBM Plex Mono", monospace;
  font-size: 13.5px;
  padding: 8px 12px;
}

.lr-corfu-popup {
  background-color: #262626;
  border: 1px solid #4e4e4e;
  box-shadow: 0 10px 28px rgba(0, 0, 0, 0.72);
  padding: 10px 12px;
}

.lr-corfu-list {
  background-color: transparent;
}

.lr-corfu-list row {
  padding: 7px 12px;
  margin-bottom: 2px;
}

.lr-corfu-list row:selected {
  background-color: #3a3a3a;
}

.lr-corfu-sym {
  font-family: "Helix Mono", "IBM Plex Mono", monospace;
  font-size: 13.5px;
  font-weight: 600;
  color: #af87ff;
}

.lr-corfu-meta {
  font-family: "Google Sans", "IBM Plex Sans", sans-serif;
  font-size: 12.5px;
  color: #e4e4e4;
}

.lr-overlay-panel {
  background-color: #262626;
  border: 1px solid #4e4e4e;
  box-shadow: 0 14px 36px rgba(0, 0, 0, 0.78);
  padding: 16px 20px;
  min-width: 680px;
}

.lr-overlay-header {
  border-bottom: 1px solid #3a3a3a;
  padding-bottom: 12px;
  margin-bottom: 10px;
}

.lr-overlay-prompt {
  font-family: "Helix Mono", "IBM Plex Mono", monospace;
  font-size: 16px;
  font-weight: 700;
  color: #00afaf;
  margin-right: 12px;
}

.lr-overlay-entry {
  background-color: #121212;
  color: #ffffff;
  border: 1px solid #4e4e4e;
  padding: 10px 14px;
  font-family: "Google Sans", "IBM Plex Sans", sans-serif;
  font-size: 14px;
}

.lr-overlay-counter {
  font-family: "Helix Mono", "IBM Plex Mono", monospace;
  font-size: 12.5px;
  color: #87d7ff;
  margin-left: 12px;
}

.lr-overlay-list {
  background-color: transparent;
}

.lr-overlay-list row {
  padding: 8px 14px;
  margin-bottom: 2px;
}

.lr-overlay-list row:selected,
.lr-overlay-row-active {
  background-color: #3a3a3a;
}

.lr-overlay-group {
  font-family: "Helix Mono", "IBM Plex Mono", monospace;
  font-size: 12px;
  font-weight: 700;
  color: #5fd7d7;
  letter-spacing: 0.06em;
  border-bottom: 1px solid #3a3a3a;
  padding-top: 8px;
  padding-bottom: 4px;
  margin-top: 4px;
}

.lr-overlay-item-title {
  font-family: "Google Sans", "IBM Plex Sans", sans-serif;
  font-size: 14px;
  font-weight: 500;
  color: #eeeeee;
}

.lr-overlay-item-sub {
  font-family: "Google Sans", "IBM Plex Sans", sans-serif;
  font-size: 12.5px;
  color: #e4e4e4;
}

.lr-overlay-item-hint {
  font-family: "Helix Mono", "IBM Plex Mono", monospace;
  font-size: 12px;
  color: #af87ff;
  margin-left: 16px;
}

.lr-wk-key {
  font-family: "Helix Mono", "IBM Plex Mono", monospace;
  font-size: 13.5px;
  font-weight: 700;
  color: #af87ff;
}

.lr-wk-prefix-key {
  font-family: "Helix Mono", "IBM Plex Mono", monospace;
  font-size: 13.5px;
  font-weight: 700;
  color: #ff5f87;
}

.lr-wk-group {
  font-family: "Google Sans", "IBM Plex Sans", sans-serif;
  font-size: 13.5px;
  font-weight: 500;
  color: #5fd7d7;
}

.lr-wk-desc {
  font-family: "Google Sans", "IBM Plex Sans", sans-serif;
  font-size: 13.5px;
  color: #eeeeee;
}

.lr-popover-card {
  background-color: #262626;
  border: 1px solid #4e4e4e;
  box-shadow: 0 12px 32px rgba(0, 0, 0, 0.76);
  padding: 14px 18px;
}

.lr-popover-text {
  font-family: "Google Sans", "IBM Plex Sans", sans-serif;
  font-size: 14px;
  line-height: 1.45;
  color: #eeeeee;
}

.lr-toast {
  background-color: #262626;
  border: 1px solid #4e4e4e;
  box-shadow: 0 8px 22px rgba(0, 0, 0, 0.68);
  padding: 10px 16px;
  color: #eeeeee;
  font-family: "Google Sans", "IBM Plex Sans", sans-serif;
  font-size: 13px;
}

.lr-toast-info {
  border-left: 3px solid #5faf5f;
}

.lr-toast-warn {
  border-left: 3px solid #ffaf00;
}

.lr-toast-error {
  border-left: 3px solid #ff5f87;
}

.lr-text-view {
  background-color: #121212;
  color: #eeeeee;
  font-family: "Helix Mono", "IBM Plex Mono", monospace;
  font-size: 13.5px;
  padding: 20px;
}

.lr-text-view text {
  background-color: #121212;
  color: #eeeeee;
}

.lr-list-view,
.lr-grid-view {
  background-color: #121212;
  color: #eeeeee;
  padding: 24px;
}

.lr-list-card {
  background-color: #262626;
  border: 1px solid #3a3a3a;
  padding: 12px;
  margin: 9px;
}

.lr-list-view row:selected .lr-list-card,
.lr-grid-view child:selected .lr-list-card {
  background-color: #3a3a3a;
  border-color: #00afaf;
}

.lr-list-title {
  font-family: "Google Sans", "IBM Plex Sans", sans-serif;
  font-size: 14px;
  font-weight: 500;
  color: #ffffff;
}

.lr-list-sub {
  font-family: "Google Sans", "IBM Plex Sans", sans-serif;
  font-size: 12.5px;
  color: #e4e4e4;
}

.lr-list-meta {
  font-family: "Helix Mono", "IBM Plex Mono", monospace;
  font-size: 12px;
  color: #87d7ff;
}

.vr-hide-scrollbars scrollbar {
  min-width: 0px;
  min-height: 0px;
  opacity: 0;
  margin: 0px;
  padding: 0px;
}

.vr-hide-scrollbars scrollbar slider {
  min-width: 0px;
  min-height: 0px;
}
)CSS";

} // namespace lr
