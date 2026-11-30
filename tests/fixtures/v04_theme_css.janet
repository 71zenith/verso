# Shared Base16 / typography CSS assertions (v0.4 theme surface).
# Spliced into a (do ...) form by both tests/test_core.cpp and
# tests/test_ipc_e2e.sh; defines `css` for any caller-specific assertions.
(assert (= (get-opt :theme/name) :dark))
(def css (config/build-theme-css :dark))
# Inter leads the licensed sans stack; Google Sans remains only as a fallback.
(def inter-at (string/find "\"Inter\"" css))
(def google-at (string/find "\"Google Sans\"" css))
(assert (and inter-at google-at (< inter-at google-at)))
(assert (string/find "Helix Mono" css))
(assert (string/find "--font-mono" css))
(assert (string/find "--base07: #00afaf" css))
(assert (nil? (string/find ".lr-" css)))
