# runtime/ui/init.janet — Compatibility re-export of runtime/ui/chrome.janet
# for frozen plugins and user configs importing `ui` directly.

(import ui/chrome :prefix "" :export true)
