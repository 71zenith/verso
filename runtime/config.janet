# runtime/config.janet — v0.4 Options, Base16 :dark/:light/:sepia Themes, Fonts & init.janet

(import hooks :prefix "")
(import commands :prefix "")
(import modes :prefix "")

(def config/options @{})
(def config/values @{})
(def theme/registry @{})
(def config/color-keys
  [:base00 :base01 :base02 :base03 :base04 :base05 :base06 :base07
   :base08 :base09 :base0A :base0B :base0C :base0D :base0E :base0F])
(def config/user-color-overrides @{})
(var config/default-theme :dark)
(var config/loading-init false)

(defn theme/canonical-name
  "Normalize a theme name to a keyword (defaults to :dark)."
  [name]
  (keyword (or name :dark)))

(defn config/register-opt [name default-val &opt spec]
  (default spec {})
  (def k (keyword name))
  (put config/options k {:name k
                         :default default-val
                         :doc (or (spec :doc) "")
                         :on-change (spec :on-change)})
  (unless (has-key? config/values k)
    (put config/values k default-val))
  k)

(defmacro defopt
  "Declare a user-configurable verso option with default value and optional metadata."
  [name default-val &opt spec]
  (default spec {})
  ~(upscope
     (config/register-opt ,(keyword name) ,default-val ,spec)))

(defn get-opt [name &opt fallback]
  (def k (keyword name))
  (if (has-key? config/values k)
    (get config/values k)
    (if-let [spec (get config/options k)]
      (spec :default)
      fallback)))

(defn- numeric-opt [k fallback-value lo hi]
  (let [v (get-opt k fallback-value)]
    (if (number? v) (max lo (min hi v)) fallback-value)))

(defn set-opt [name val]
  (def k (keyword name))
  (def eff-val (if (= k :theme) (theme/canonical-name val) val))
  (put config/values k eff-val)
  (when (= k :theme)
    (when config/loading-init
      (set config/default-theme eff-val)))
  (when (find |(= $ k) config/color-keys)
    (if (string? eff-val)
      (put config/user-color-overrides k eff-val)
      (put config/user-color-overrides k nil))
    (unless config/loading-init
      (set config/default-theme (theme/canonical-name (get-opt :theme :dark)))))
  (when-let [spec (get config/options k)
             cb (spec :on-change)]
    (when (not config/loading-init)
      (try
        (cb eff-val)
        ([err _fib] (ui/notification/send :error (string "Option " k " handler error: " err))))))
  (unless config/loading-init
    (hook/run :on-opt-change k eff-val))
  eff-val)

(defn config/list-options []
  (def out @[])
  (eachp [k spec] config/options
    (array/push out {:name k
                     :value (get-opt k)
                     :default (spec :default)
                     :doc (spec :doc)}))
  (sort out (fn [a b] (< (string (a :name)) (string (b :name)))))
  out)

# ---------- Base16 Themes ----------

(def config/default-base16
   {:base00 "#121212" :base01 "#1c1c1c" :base02 "#2a2a2a" :base03 "#3e3e3e"
   :base04 "#9a9a9a" :base05 "#e6e6e6" :base06 "#ffffff" :base07 "#00afaf"
   :base08 "#5fd7d7" :base09 "#ffaf00" :base0A "#ff5f87" :base0B "#5fafff"
   :base0C "#cfcfcf" :base0D "#5faf5f" :base0E "#af87ff" :base0F "#b8b8b8"})

(defn theme/register [name spec]
  (def k (keyword name))
  (put theme/registry k spec)
  k)

(defmacro define-theme
  "Define a verso theme using Base16 palette slots and :recolor mode."
  [name spec]
  ~(upscope
     (theme/register ,(keyword name) ,spec)))

(defn theme/palette [&opt theme-kw]
  (def tname (theme/canonical-name (or theme-kw (get-opt :theme :dark))))
  (def base (merge config/default-base16 (or (get theme/registry tname) {})))
  (def pal @{})
  (def apply-user? (= tname config/default-theme))
  (each k config/color-keys
    (def base-v (get base k))
    (def user-v (get config/user-color-overrides k nil))
    # User color overrides redefine whichever mode was configured as the default theme.
    (put pal k (if (and apply-user? (string? user-v)) user-v base-v)))
  (put pal :recolor (or (get base :recolor) :none))
  pal)

(defn- px [val] (string (math/round val) "px"))

(defn- valid-css-color [col fallback]
  (def c (if (string? col) col ""))
  (var ok (and (= (length c) 7) (= (c 0) 35)))
  (when ok
    (for i 1 7
      (def ch (c i))
      (unless (or (and (>= ch 48) (<= ch 57))
                  (and (>= ch 97) (<= ch 102))
                  (and (>= ch 65) (<= ch 70)))
        (set ok false))))
  (if ok c fallback))

(defn- css-font-stack [val default-stack generic]
  (def raw (string/trim (string (or val ""))))
  (cond
    (empty? raw) default-stack
    (or (string/find "," raw) (string/find "\"" raw) (string/find "'" raw)) raw
    (or (= raw "monospace") (= raw "sans-serif") (= raw "serif")) raw
    true (string "\"" raw "\", " generic)))

(var config/last-css "")

(defn config/build-theme-css [&opt theme-kw]
  "Emit only CSS custom properties. Structural rules live in src/ui/theme.css."
  (def p (theme/palette theme-kw))
  (def root-props @{})
  (each k [:base00 :base01 :base02 :base03 :base04 :base05 :base06 :base07
           :base08 :base09 :base0A :base0B :base0C :base0D :base0E :base0F]
    (put root-props (string "--" k)
         (valid-css-color (get p k) (get config/default-base16 k))))
  (each [k slot] @[["--audio-bg" :base01] ["--audio-chip-bg" :base01]
                   ["--audio-border" :base03] ["--audio-fg" :base05]
                   ["--audio-muted" :base04] ["--audio-accent" :base09]
                   ["--audio-hover" :base02] ["--audio-hover-fg" :base06]]
    (put root-props k (valid-css-color (get p slot) (get config/default-base16 slot))))
  (each [k v] @[["--audio-min-h" "48px"] ["--audio-btn-w" "36px"]
                 ["--audio-btn-h" "34px"] ["--audio-play-w" "42px"]
                 ["--audio-speed-h" "26px"]
                 ["--shadow-popup" "rgba(0,0,0,0.72)"] ["--shadow-panel" "rgba(0,0,0,0.78)"]
                 ["--shadow-toast" "rgba(0,0,0,0.65)"] ["--shadow-audio" "rgba(0,0,0,0.6)"]]
    (put root-props k v))
  (each [k opt fallback] @[["--fs-small" :ui-font-size-small 11]
                          ["--fs-row" :ui-font-size-row 13]
                          ["--fs-meta-sm" :ui-font-size-meta-small 11.5]
                          ["--fs-toast" :ui-font-size-toast 14]
                          ["--fs-audio-icon" :ui-audio-icon-size 18]]
    (put root-props k (string (or (get-opt opt) fallback) "px")))
  (def sz-meta (or (get-opt :ui-font-size-meta) 12))
  (put root-props "--fs-counter" (string (max 9 (min 13 (math/round (* sz-meta 0.72)))) "px"))
  (put root-props "--font-sans" (css-font-stack (get-opt :ui-font-sans) "\"Inter\", \"Google Sans\", \"IBM Plex Sans\", sans-serif" "sans-serif"))
  (put root-props "--font-mono" (css-font-stack (get-opt :ui-font-mono) "\"Helix Mono\", \"IBM Plex Mono\", monospace" "monospace"))
  (string ":root { "
          (string/join (map |(string "--" $ ": " (get root-props (string "--" $)) ";")
                            [:base00 :base01 :base02 :base03 :base04 :base05 :base06 :base07
                             :base08 :base09 :base0A :base0B :base0C :base0D :base0E :base0F
                             :audio-bg :audio-chip-bg :audio-border :audio-fg :audio-muted :audio-accent
                             :audio-hover :audio-hover-fg :audio-min-h :audio-btn-w :audio-btn-h
                             :audio-play-w :audio-speed-h :shadow-popup :shadow-panel :shadow-toast
                             :shadow-audio :fs-small :fs-row :fs-meta-sm :fs-toast :fs-audio-icon
                             :fs-counter :font-sans :font-mono])
                       " ")
          " }\n"))

(defn theme/apply-to-buffer [buf-id &opt theme-kw]
  (when (= (buf/state/type buf-id) :document)
    (def info (doc/state/info buf-id))
    (if (and info (= (info :kind) :comic) (true? (get-opt :comic-disable-recolor true)))
      (do
        (mode/disable buf-id :dark-mode)
        (mode/disable buf-id :sepia-mode)
        (doc/recolor/set buf-id :none))
      (let [pal (theme/palette theme-kw)
            rec (or (pal :recolor) :none)
            contrast (or (get-opt :dark-mode-contrast) 1.0)]
        (cond
          (= rec :dark)
          (do (mode/disable buf-id :sepia-mode) (mode/enable buf-id :dark-mode))
          (= rec :sepia)
          (do (mode/disable buf-id :dark-mode) (mode/enable buf-id :sepia-mode))
          true
          (do (mode/disable buf-id :dark-mode) (mode/disable buf-id :sepia-mode)))
        (doc/recolor/set buf-id rec {:bg (pal :base00) :fg (pal :base05) :contrast contrast})))))

(defn theme/load [&opt theme-kw quiet]
  (def k (theme/canonical-name (or theme-kw (get-opt :theme :dark))))
  (if (get theme/registry k)
    (do
      (put config/values :theme k)
      # A theme chosen from the user init file is the configured default: colour
      # overrides must then target this theme, not whichever one shipped as default.
      (when config/loading-init
        (set config/default-theme k))
      (def css (config/build-theme-css k))
      (set config/last-css css)
      (ui/css/load css)
      (def pal (theme/palette k))
      (each fid (frame/window/list)
        (ui/progress/colors-set fid (pal :base02) (pal :base0B) (pal :base07))
        (ui/sidebar/width-set fid (max 180 (or (get-opt :sidebar-width) 260))))
      (overlay/width/set (numeric-opt :overlay-width 620 480 4096))
      (overlay/meta/style-set (keyword (or (get-opt :meta-style) :compact)))
      (each bid (buf/lifecycle/list)
        (theme/apply-to-buffer bid k))
      (hook/run :on-theme-change k)
      (unless quiet
        (ui/notification/send :info (string "Theme: " (string k)) {:timeout-ms 1500}))
      k)
    (do
      (ui/notification/send :warn (string "Unknown theme: " k))
      nil)))

(defn theme/toggle []
  (def raw-pair (get-opt :toggle-themes [:dark :light]))
  (def pair (map theme/canonical-name raw-pair))
  (def cur (theme/canonical-name (get-opt :theme :dark)))
  (def nxt
    (if (empty? pair)
      (if (= cur :dark) :light :dark)
      (do
        (var idx nil)
        (for i 0 (length pair)
          (when (= (pair i) cur)
            (set idx i)))
        (if idx
          (pair (mod (+ idx 1) (length pair)))
          (pair 0)))))
  (theme/load nxt))

(defn theme/rotate []
  (def names (sort (map keyword (keys theme/registry)) |(< (string $0) (string $1))))
  (when (> (length names) 0)
    (def cur (theme/canonical-name (get-opt :theme :dark)))
    (var idx 0)
    (for i 0 (length names)
      (when (= (names i) cur)
        (set idx (+ i 1))))
    (theme/load (names (mod idx (length names))))))

# ---------- EPUB Layout & @font-face Builder ----------

(defn config/build-epub-css []
  (def fpath (or (get-opt :epub-font-path) ""))
  (def ffam (or (get-opt :epub-font-family) "serif"))
  (def fsize (or (get-opt :epub-font-size) 16))
  (def lh (or (get-opt :epub-line-height) 1.5))
  (def mx (or (get-opt :epub-margin-x) "2rem"))
  (def my (or (get-opt :epub-margin-y) "1.5rem"))
  (def talign (or (get-opt :epub-text-align) "left"))
  (def extra (or (get-opt :epub-custom-css) ""))
  (def buf @"")
  (var effective-fam ffam)
  (when (and (string? fpath) (not (empty? (string/trim fpath))))
    (def url-path (if (string/has-prefix? "file://" fpath) fpath (string "file://" fpath)))
    (buffer/push buf
      (string/format "@font-face { font-family: \"verso-epub-custom\"; src: url(\"%s\"); }\n" url-path))
    (set effective-fam (string "\"verso-epub-custom\", " ffam)))
  (buffer/push buf
    (string/format
      "body { font-family: %s !important; font-size: %spx !important; line-height: %s !important; margin: %s %s !important; text-align: %s !important; }\n"
      effective-fam (string fsize) (string lh) my mx talign))
  (when (not (empty? (string/trim extra)))
    (buffer/push buf extra "\n"))
  (string buf))

(defn config/apply-epub-layout [&opt target-bid cb]
  (def css (config/build-epub-css))
  (def fsize (or (get-opt :epub-font-size) 16))
  (def ignore-pub (true? (get-opt :epub-ignore-publisher-css)))
  (def def-w (or (get-opt :epub-page-width) 680))
  (def def-h (or (get-opt :epub-page-height) 900))
  (def targets
    (if target-bid
      @[target-bid]
      (filter (fn [bid]
                (and (= (buf/state/type bid) :document)
                     (let [info (doc/state/info bid)]
                       (and info (info :reflowable)))))
              (buf/lifecycle/list))))
  (each bid targets
    (when-let [info (doc/state/info bid)]
      (when (info :reflowable)
        (def opts @{:width (max 360 (or (info :viewport-w) def-w))
                    :height (max 480 (or (info :viewport-h) def-h))
                    :font-size fsize
                    :ignore-publisher-css ignore-pub
                    :css css})
        (if cb
          (doc/epub/layout-set bid opts cb)
          (doc/epub/layout-set bid opts))))))

# ---------- Built-in Themes ----------

(define-theme :dark
  (merge config/default-base16 {:recolor :dark}))

(define-theme :light
   {:base00 "#F4F4F4" :base01 "#EAEAEA" :base02 "#D4D4D4" :base03 "#B0B0B0"
   :base04 "#4F4F4F" :base05 "#181818" :base06 "#000000" :base07 "#007A7A"
   :base08 "#006B8F" :base09 "#B25900" :base0A "#B02048" :base0B "#1D5FB8"
   :base0C "#9E2A6B" :base0D "#2E7D32" :base0E "#6A3FA0" :base0F "#0E6B8F"
   :recolor :none})

(define-theme :sepia
   {:base00 "#F4ECD8" :base01 "#EBE1C8" :base02 "#DDD0B0"
   :base03 "#B5A584" :base04 "#5B4A38" :base05 "#3B2F23" :base06 "#241910"
   :base07 "#007878" :base08 "#286E75" :base09 "#A65E00" :base0A "#A8324C"
   :base0B "#2D5F9A" :base0C "#8F3A62" :base0D "#3D6E3D" :base0E "#6C458E"
   :base0F "#2B6A88" :recolor :sepia})

# ---------- All v0.4 Standard Options ----------

(defn- refresh-theme-soon [_] (theme/load (get-opt :theme :dark) true))
(defn- sync-view-opts [_]
  (doc/view/opts-set {:zoom-min (get-opt :zoom-min 0.25)
                      :zoom-max (get-opt :zoom-max 5.0)
                      :wheel-zoom-on-cursor (true? (get-opt :wheel-zoom-on-cursor true))
                      :smooth-scroll (true? (get-opt :smooth-scroll true))
}))
(defn- refresh-epub [_] (config/apply-epub-layout))

# 1. Theme & Base16 Colors
(eachp [k v] config/default-base16
  (config/register-opt k v {:doc (string "Base16 color slot " k) :on-change refresh-theme-soon}))
(defopt :theme :dark {:doc "Active theme (:dark, :light, :sepia, or custom)" :on-change (fn [v] (theme/load v true))})
(defopt :toggle-themes [:dark :light] {:doc "Pair of themes used by the internal theme toggle helper"})
(defopt :dark-mode-contrast 1.0 {:doc "GPU recolor contrast factor (0.5 to 1.5)" :on-change refresh-theme-soon})
(defopt :selection-color "" {:doc "Optional hex color for selection/caret highlights (empty uses default amber)"
                             :on-change (fn [v]
                                          (def raw (string/trim (string (or v ""))))
                                          (doc/selection/color-set (if (empty? raw) "#e0b85c47" raw)))})
(defopt :hover-delay-ms 250 {:doc "Word-hover delay before lookup popups (ms)"
                             :on-change (fn [v] (doc/hover/delay-set (max 1 (math/round v))))})
(defopt :ocr-min-drag 6 {:doc "Minimum drag size in pixels for OCR region selection"
                         :on-change (fn [v] (doc/ocr/opts-set {:min-drag (max 1 (math/round v))}))})
(defopt :ocr-fill-color "#ffaf0024" {:doc "OCR region fill color"
                                     :on-change (fn [v] (doc/ocr/opts-set {:fill-color v}))})
(defopt :ocr-border-color "#ffaf00f2" {:doc "OCR region border color"
                                       :on-change (fn [v] (doc/ocr/opts-set {:border-color v}))})

# 2. Typography & Spacing
(defopt :ui-font-sans "\"Inter\", \"Google Sans\", \"IBM Plex Sans\", sans-serif" {:doc "Sans-serif font stack for UI content" :on-change refresh-theme-soon})
(defopt :ui-font-mono "\"Helix Mono\", \"IBM Plex Mono\", monospace" {:doc "Monospace font stack for technical chrome" :on-change refresh-theme-soon})
(defopt :ui-font-size-title 14.5 {:doc "Header & section title font size (px)" :on-change refresh-theme-soon})
(defopt :ui-font-size-body 13.5 {:doc "Primary UI item & popover font size (px)" :on-change refresh-theme-soon})
(defopt :ui-font-size-meta 12 {:doc "Metadata, modeline & secondary text size (px)" :on-change refresh-theme-soon})
(defopt :ui-font-size-mono 12.5 {:doc "REPL & key-hints monospace size (px)" :on-change refresh-theme-soon})
(defopt :ui-log-font-size 16 {:doc "Font size in pixels for *Log* and text buffers" :on-change refresh-theme-soon})
(defopt :ui-font-size-small 11 {:doc "Small UI label font size (section labels, group headers)" :on-change refresh-theme-soon})
(defopt :ui-font-size-row 13 {:doc "Row and popover text font size" :on-change refresh-theme-soon})
(defopt :ui-font-size-meta-small 11.5 {:doc "Small metadata font size" :on-change refresh-theme-soon})
(defopt :ui-font-size-toast 14 {:doc "Toast text font size" :on-change refresh-theme-soon})
(defopt :ui-audio-icon-size 18 {:doc "Audio player button glyph font size" :on-change refresh-theme-soon})
(defopt :ui-padding-scale 1.0 {:doc "Global multiplier for UI padding and spacing" :on-change refresh-theme-soon})
(defopt :ui-bar-height 28 {:doc "Top headerline & bottom modeline min height (px)" :on-change refresh-theme-soon})
(defopt :sidebar-width 260 {:doc "TOC sidebar width in pixels" :on-change refresh-theme-soon})
(defopt :overlay-width 620 {:doc "Default overlay picker width in pixels" :on-change (fn [v] (overlay/width/set (max 480 v)))})

# 3. Chrome & Dashboard
(defopt :show-headerline true {:doc "Show top headerline bar by default" :on-change (fn [_] (hook/run :on-header-refresh))})
(defopt :show-modeline true {:doc "Show bottom modeline bar by default" :on-change (fn [_] (hook/run :on-header-refresh))})
(defopt :header-progress-mode :book {:doc "Header progress bar mode (:book or :chapter)" :on-change (fn [_] (hook/run :on-header-refresh))})
(defopt :header-progress-ticks true {:doc "Show chapter boundary tick marks on progress bar" :on-change (fn [_] (hook/run :on-header-refresh))})
(defopt :headerline-format :default {:doc "Headerline layout preset (:default or custom fn)"})
(defopt :modeline-format :default {:doc "Modeline layout preset (:default or custom fn)"})
(defopt :startup-view :welcome {:doc "Initial buffer on bare startup (:welcome, :library, :calibre, or :session)"})
(defopt :dashboard-username "" {:doc "Override username in *Welcome* dashboard (empty reads $USER)"})
(defopt :dashboard-accent-color "" {:doc "Optional fixed hex accent color for welcome dashboard (empty uses theme :base0B)"})

# 4. Scrolling, Zoom & Page Layout
(defopt :smooth-scroll true {:doc "Enable smooth animated scrolling" :on-change sync-view-opts})
(defopt :scroll-step 96 {:doc "Pixels scrolled per j/k/arrow keypress"})
(defopt :move-screen-ratio 0.5 {:doc "Fraction of viewport scrolled by C-d/C-u"})
(defopt :default-fit-mode :best-fit {:doc "Initial zoom/fit mode (:best-fit, :fit-width, :fit-height, :fit-content, :original)"})
(defopt :zoom-step 1.15 {:doc "Multiplicative factor per zoom-in step"})
(defopt :zoom-min 0.25 {:doc "Minimum zoom scale factor" :on-change sync-view-opts})
(defopt :zoom-max 5.0 {:doc "Maximum zoom scale factor" :on-change sync-view-opts})
(defopt :wheel-zoom-on-cursor true {:doc "Anchor Ctrl+wheel zoom on pointer cursor" :on-change sync-view-opts})

# 4b. REPL & Live Config
(defopt :repl-welcome-message "REPL ready." {:doc "Greeting line displayed when a REPL session starts (empty disables banner)"})
(defopt :repl-popup-ratio 0.7 {:doc "Fraction of the viewport kept for the document when REPL popup opens" :on-change nil})
(defopt :repl-height 260 {:doc "Reserved height in pixels of the REPL popup pane" :on-change (fn [v] (when (number? v) (each fid (frame/window/list) (repl/display/height-set fid (math/round v)))))})

# 5. EPUB Reflow & Typography
(defopt :epub-page-width 680 {:doc "Fallback EPUB reflow width (px)" :on-change refresh-epub})
(defopt :epub-page-height 900 {:doc "Fallback EPUB reflow height (px)" :on-change refresh-epub})
(defopt :epub-font-size 16 {:doc "EPUB base font size (px)" :on-change refresh-epub})
(defopt :epub-font-family "serif" {:doc "EPUB CSS font-family" :on-change refresh-epub})
(defopt :epub-font-path "" {:doc "Path to custom .ttf/.otf font for EPUB @font-face" :on-change refresh-epub})
(defopt :epub-line-height 1.5 {:doc "EPUB CSS line-height" :on-change refresh-epub})
(defopt :epub-margin-x "2rem" {:doc "EPUB CSS horizontal body margin" :on-change refresh-epub})
(defopt :epub-margin-y "1.5rem" {:doc "EPUB CSS vertical body margin" :on-change refresh-epub})
(defopt :epub-text-align "left" {:doc "EPUB CSS text-align (left, justify)" :on-change refresh-epub})
(defopt :epub-ignore-publisher-css false {:doc "Ignore publisher stylesheets in EPUB" :on-change refresh-epub})
(defopt :epub-custom-css "" {:doc "Extra CSS injected into EPUB layout" :on-change refresh-epub})

# 6. Comics (CBZ)
(defopt :comic-disable-recolor true {:doc "Skip dark/sepia GPU recolor for CBZ comic pages"})
(defopt :comic-default-fit-mode :best-fit {:doc "Default fit mode for CBZ comics"})

# 7. Search & Completion
(defopt :search-case-mode :smart {:doc "Search case matching (:smart, :insensitive, :sensitive)"})
(defopt :search-regex false {:doc "Use ECMAScript regex syntax in search queries"})
(defopt :search-wrap true {:doc "Wrap next/prev search navigation around document ends"})
(defopt :search-debounce-ms 200 {:doc "Debounced live search delay (ms)"})
(defopt :search-highlight-all true {:doc "Render all search matches on page"})
(defopt :meta-style :compact {:doc "Initial Detail density (:full, :compact, :hidden)" :on-change (fn [v] (overlay/meta/style-set (keyword v)))})
(defopt :key-hints-delay-ms 280 {:doc "Delay before key-hints popup appears (ms)" :on-change (fn [v] (set modes/key-hints-delay-ms (or v 280)))})

# 8. Session, Reload & Zen
(defopt :session-auto-restore false {:doc "Auto-restore saved workspace session on daemon start"})
(defopt :session-save-debounce-ms 1500 {:doc "Debounce delay before auto-saving workspace session (ms)"})
(defopt :auto-reload true {:doc "Watch open files and auto-reload on external writes"})
(defopt :auto-reload-debounce-ms 300 {:doc "Debounce delay for file auto-reload (ms)"})
(defopt :zen-fullscreen true {:doc "Toggle OS window fullscreen when entering zen-mode"})

# 9. Plugins & Paths (Yomitan-only)
(defopt :calibre-library-path "~/docs/books/kindle" {:doc "Directory containing Calibre metadata.db"})
(defopt :yomitan-dict-dir
  (string (or (os/getenv "XDG_DATA_HOME") (string (or (os/getenv "HOME") "") "/.local/share")) "/verso/yomitan")
  {:doc "Directory for downloaded/imported Yomitan zip dictionaries"})
(defopt :yomitan-auto-download true {:doc "Auto-download default EN + JP Yomitan dictionaries on startup"})
(defopt :yomitan-default-dicts
  @[{:id "jmdict-en"
     :name "JMdict (JA-EN)"
     :filename "JMdict_english_legacy.zip"
     :url "https://github.com/yomidevs/jmdict-yomitan/releases/latest/download/JMdict_english_legacy.zip"}
    {:id "kty-en-en"
     :name "Kaikki (EN-EN)"
     :filename "kty-en-en.zip"
     :url "https://pub-c3d38cca4dc2403b88934c56748f5144.r2.dev/releases/latest/kty-en-en.zip"}]
  {:doc "Default Yomitan dictionaries for automatic startup download"})
(defopt :yomitan-auto-script-route true {:doc "Route Latin vs CJK lookups automatically in Yomitan"})
(defopt :yomitan-max-results 8 {:doc "Maximum dictionary results displayed in popover"})
(defopt :ocr-language "eng" {:doc "Tesseract OCR language code"})
(defopt :dialogue-quote-pairs @[["\"" "\""] ["“" "”"] ["「" "」"] ["『" "』"] ["«" "»"] ["‹" "›"]] {:doc "Quote delimiter pairs for dialogue-highlight-mode"})
(defopt :dialogue-dim-narration false {:doc "Dim non-dialogue narration text in dialogue-highlight-mode"})
(defopt :analytics-min-dwell-sec 5 {:doc "Minimum page dwell time (sec) counted by analytics"})
(defopt :analytics-max-dwell-sec 120 {:doc "Maximum capped page dwell time (sec) in analytics"})
(defopt :default-pages-per-min 1.0 {:doc "Default reading pace before analytics history builds"})
(defopt :magnifier-radius 120 {:doc "Circular magnifier lens radius (px)"})
(defopt :magnifier-zoom 2.5 {:doc "Circular magnifier magnification multiplier"})
(defopt :magnifier-border-width 2.0 {:doc "Circular magnifier outline border width (px)"})
(defopt :magnifier-border-color nil {:doc "Optional fixed hex outline color for circular magnifier (nil uses theme accent)"})

# 10. Discord Rich Presence
(defopt :discord-rpc-enabled false {:doc "Enable Discord Rich Presence IPC client" :on-change (fn [v] (hook/run :on-discord-opt-change :discord-rpc-enabled v))})
(defopt :discord-client-id "" {:doc "Discord Application Client ID for Rich Presence" :on-change (fn [v] (hook/run :on-discord-opt-change :discord-client-id v))})
(defopt :discord-show-title true {:doc "Include document title in Discord Rich Presence" :on-change (fn [v] (hook/run :on-discord-opt-change :discord-show-title v))})
(defopt :discord-show-chapter true {:doc "Include active chapter title in Discord Rich Presence" :on-change (fn [v] (hook/run :on-discord-opt-change :discord-show-chapter v))})
(defopt :discord-show-page true {:doc "Include current page / total in Discord Rich Presence" :on-change (fn [v] (hook/run :on-discord-opt-change :discord-show-page v))})
(defopt :discord-idle-text "On the dashboard" {:doc "Activity status text when no document is open" :on-change (fn [v] (hook/run :on-discord-opt-change :discord-idle-text v))})

# 11. Offline Multi-Voice TTS
(defopt :tts-baker-cmd "verso-bake" {:doc "External CLI command for TTS baking (source checkouts can set uv run --project tools/verso_tts_baker verso-bake)"})
(defopt :tts-audio-dir "" {:doc "Cache directory for baked TTS audio/manifests (empty uses $XDG_CACHE_HOME/verso/tts)"})
(defopt :tts-db-path "" {:doc "Path to the SQLite DB used by the TTS baker (empty uses the default)"})
(defopt :tts-engine :pocket {:doc "TTS synthesis engine (:pocket or :kitten)"})
(defopt :tts-model "" {:doc "Optional TTS engine model override"})
(defopt :tts-attribution-mode :llm {:doc "Speaker attribution mode (:llm, :heuristic, or :narrator-only)"})
(defopt :tts-llm-endpoint "http://127.0.0.1:52625/v1" {:doc "OpenAI-compatible FastFlowLM endpoint for speaker attribution"})
(defopt :tts-llm-model "" {:doc "FastFlowLM model ID override (blank auto-detects)"})
(defopt :tts-decision-model "" {:doc "Optional FLM decision model for second-pass attribution (e.g. d3:mini)"})
(defopt :tts-decision-endpoint "" {:doc "Optional decision endpoint override (empty reuses :tts-llm-endpoint)"})
(defopt :tts-narrator-voice "alba" {:doc "Default narrator voice ID"})
(defopt :tts-default-speed 1.0 {:doc "Default TTS playback speed factor (0.5 .. 3.0)"})
(defopt :tts-pause-dialogue-ms 180 {:doc "Pause duration before/after dialogue turns (ms)"})
(defopt :tts-pause-paragraph-ms 350 {:doc "Pause duration between paragraphs (ms)"})
(defopt :tts-strict-llm false {:doc "Abort instead of heuristic fallback when FastFlowLM fails"})
(defopt :tts-reuse-spans false {:doc "Reuse saved FLM attribution spans instead of re-attributing"})
(defopt :tts-span-cache true {:doc "Cache synthesized per-sentence span audio"})
(defopt :tts-dry-run false {:doc "Segment and attribute only; do not synthesize audio"})
(defopt :tts-force false {:doc "Include chapters that are already baked"})
(defopt :tts-keep-attribution false {:doc "On rebake, keep saved speaker attribution"})
(defopt :tts-fresh-audio false {:doc "On rebake, ignore cached span audio"})
(defopt :tts-voice-pools
  @{:pocket @["alba" "fantine" "cosette" "eponine" "azelma" "marius" "javert" "jean"]
    :kitten @["Eleanor" "Martha" "Serena" "Iris" "Grace" "Edith" "Otis" "Vincent" "Max" "Danny"]}
  {:doc "Voice IDs offered by the cast editor for each engine"})
(defopt :tts-speed-cycle @[1.0 1.25 1.5 1.75 2.0 0.75] {:doc "Playback speeds cycled by SPC a + / SPC a -"})

# ---------- Exhaustive ~/.config/verso/init.janet Template ----------

(defn config/user-init-path []
  (def cfg-home (or (os/getenv "XDG_CONFIG_HOME")
                    (string (or (os/getenv "HOME") "") "/.config")))
  (string cfg-home "/verso/init.janet"))

(def config/default-init-template
  ```
# ~/.config/verso/init.janet — verso v0.4 configuration (reloaded via config/reload)
# Call `(set-opt :key value)` to customize defaults cleanly.
# (set-opt :theme :dark)                           # :dark | :light | :sepia
# (set-opt :toggle-themes [:dark :light])
# (set-opt :dark-mode-contrast 1.0)                 # 0.5 .. 1.5
# (set-opt :selection-color "")                     # Empty = default amber
# (set-opt :hover-delay-ms 250)
# (set-opt :ocr-min-drag 6)
# (set-opt :ocr-fill-color "#ffaf0024")
# (set-opt :ocr-border-color "#ffaf00f2")
# (set-opt :base00 "#121212")                       # Viewport background (overrides default :theme)
# (set-opt :base01 "#1c1c1c")                       # Bars, sidebar, cards, overlays
# (set-opt :base02 "#2a2a2a")                       # Active rows, progress track, dividers
# (set-opt :base03 "#3e3e3e")                       # Borders, muted icons, subtle rules
# (set-opt :base04 "#9a9a9a")                       # Muted / secondary readable text
# (set-opt :base05 "#e6e6e6")                       # Primary foreground text
# (set-opt :base06 "#ffffff")                       # Bright emphasis / active titles
# (set-opt :base07 "#00afaf")                       # Teal accent: active TOC, prefix key, toast
# (set-opt :base08 "#5fd7d7")                       # Cyan accent: secondary counters
# (set-opt :base09 "#ffaf00")                       # Amber accent: CARET, VISUAL, warnings
# (set-opt :base0A "#ff5f87")                       # Red accent: error toasts
# (set-opt :base0B "#5fafff")                       # Blue accent: progress bar, accents
# (set-opt :base0C "#cfcfcf")                       # Soft light grey: minor chrome details
# (set-opt :base0D "#5faf5f")                       # Green accent: subtle positive cues
# (set-opt :base0E "#af87ff")                       # Purple accent: HINT
# (set-opt :base0F "#b8b8b8")                       # Warm grey: secondary counters
# (set-opt :ui-font-sans "Inter")
# (set-opt :ui-font-mono "Helix Mono")
# (set-opt :ui-font-size-title 14.5)
# (set-opt :ui-font-size-body 13.5)
# (set-opt :ui-font-size-meta 12)
# (set-opt :ui-font-size-mono 12.5)
# (set-opt :ui-log-font-size 16)
# (set-opt :ui-font-size-small 11)                   # Section labels, group headers
# (set-opt :ui-font-size-row 13)                     # Rows and popover text
# (set-opt :ui-font-size-meta-small 11.5)            # Small metadata
# (set-opt :ui-font-size-toast 14)                   # Toast text
# (set-opt :ui-audio-icon-size 18)                   # Audio player button glyphs
# (set-opt :ui-padding-scale 1.0)
# (set-opt :ui-bar-height 28)
# (set-opt :sidebar-width 260)
# (set-opt :overlay-width 620)
# (set-opt :show-headerline true)
# (set-opt :show-modeline true)
# (set-opt :header-progress-mode :book)             # :book | :chapter
# (set-opt :header-progress-ticks true)
# (set-opt :headerline-format :default)
# (set-opt :modeline-format :default)
# (set-opt :startup-view :welcome)                  # :welcome | :library | :calibre | :session
# (set-opt :dashboard-username "")                  # Empty reads $USER from environment
# (set-opt :dashboard-accent-color "")              # Empty uses theme :base0B (#5fafff)
# (set-opt :smooth-scroll true)
# (set-opt :scroll-step 96)
# (set-opt :move-screen-ratio 0.5)
# (set-opt :default-fit-mode :best-fit)             # :best-fit | :fit-width | :fit-height | :fit-content | :original
# (set-opt :zoom-step 1.15)
# (set-opt :zoom-min 0.25)
# (set-opt :zoom-max 5.0)
# (set-opt :wheel-zoom-on-cursor true)
# (set-opt :repl-welcome-message "REPL ready.")
# (set-opt :repl-height 260)
# (set-opt :epub-page-width 680)
# (set-opt :epub-page-height 900)
# (set-opt :epub-font-size 16)
# (set-opt :epub-font-family "serif")
# (set-opt :epub-font-path "")                      # Path to .ttf / .otf font file
# (set-opt :epub-line-height 1.5)
# (set-opt :epub-margin-x "2rem")
# (set-opt :epub-margin-y "1.5rem")
# (set-opt :epub-text-align "left")
# (set-opt :epub-ignore-publisher-css false)
# (set-opt :epub-custom-css "")
# (set-opt :comic-disable-recolor true)
# (set-opt :comic-default-fit-mode :best-fit)
# (set-opt :search-case-mode :smart)                # :smart | :insensitive | :sensitive
# (set-opt :search-regex false)
# (set-opt :search-wrap true)
# (set-opt :search-debounce-ms 200)
# (set-opt :search-highlight-all true)
# (set-opt :meta-style :compact)              # :full | :compact | :hidden
# (set-opt :key-hints-delay-ms 280)
# (set-opt :session-auto-restore false)
# (set-opt :session-save-debounce-ms 1500)
# (set-opt :auto-reload true)
# (set-opt :auto-reload-debounce-ms 300)
# (set-opt :zen-fullscreen true)
# (set-opt :calibre-library-path "~/docs/books/kindle")   # Directory containing metadata.db
# (set-opt :yomitan-dict-dir "~/.local/share/verso/yomitan")
# (set-opt :yomitan-auto-download true)
# (set-opt :yomitan-default-dicts @[
#   {:id "jmdict-en" :name "JMdict (JA-EN)" :filename "JMdict_english_legacy.zip"
#    :url "https://github.com/yomidevs/jmdict-yomitan/releases/latest/download/JMdict_english_legacy.zip"}
#   {:id "kty-en-en" :name "Kaikki (EN-EN)" :filename "kty-en-en.zip"
#    :url "https://pub-c3d38cca4dc2403b88934c56748f5144.r2.dev/releases/latest/kty-en-en.zip"}])
# (set-opt :yomitan-auto-script-route true)
# (set-opt :yomitan-max-results 8)
# (set-opt :ocr-language "eng")
# (set-opt :dialogue-quote-pairs @[["\"" "\""] ["“" "”"] ["「" "」"] ["『" "』"] ["«" "»"] ["‹" "›"]])
# (set-opt :dialogue-dim-narration false)
# (set-opt :analytics-min-dwell-sec 5)
# (set-opt :analytics-max-dwell-sec 120)
# (set-opt :default-pages-per-min 1.0)
# (set-opt :magnifier-radius 120)                   # Circular lens radius (px)
# (set-opt :magnifier-zoom 2.5)                     # Circular lens zoom multiplier
# (set-opt :magnifier-border-width 2.0)             # Circular lens ring width (px)
# (set-opt :magnifier-border-color nil)             # Hex color or nil for theme accent
# (set-opt :discord-rpc-enabled false)
# (set-opt :discord-client-id "")                  # Discord Application Client ID
# (set-opt :discord-show-title true)
# (set-opt :discord-show-chapter true)
# (set-opt :discord-show-page true)
# (set-opt :discord-idle-text "On the dashboard")
# (set-opt :tts-baker-cmd "verso-bake")
# (set-opt :tts-audio-dir "")                      # Empty uses $XDG_CACHE_HOME/verso/tts
# (set-opt :tts-db-path "")                        # Empty uses the default SQLite DB
# (set-opt :tts-engine :pocket)                    # :pocket | :kitten
# (set-opt :tts-model "")
# (set-opt :tts-attribution-mode :llm)             # :llm | :heuristic | :narrator-only
# (set-opt :tts-llm-endpoint "http://127.0.0.1:52625/v1")
# (set-opt :tts-llm-model "")
# (set-opt :tts-decision-model "")                 # Optional FLM decision model (e.g. "d3:mini")
# (set-opt :tts-decision-endpoint "")              # Optional decision endpoint (empty uses :tts-llm-endpoint)
# (set-opt :tts-narrator-voice "alba")
# (set-opt :tts-default-speed 1.0)                 # 0.5 .. 3.0
# (set-opt :tts-pause-dialogue-ms 180)
# (set-opt :tts-pause-paragraph-ms 350)
# (set-opt :tts-strict-llm false)
# (set-opt :tts-reuse-spans false)
# (set-opt :tts-span-cache true)
# (set-opt :tts-dry-run false)
# (set-opt :tts-force false)
# (set-opt :tts-keep-attribution false)
# (set-opt :tts-fresh-audio false)
# (set-opt :tts-voice-pools @{:pocket @["alba" "fantine"] :kitten @["Eleanor" "Serena"]})
# (set-opt :tts-speed-cycle @[1.0 1.25 1.5 1.75 2.0 0.75])
```)

(defn- mkdir-p [dir]
  (var cur (if (string/has-prefix? "/" dir) "/" ""))
  (each p (string/split "/" dir)
    (unless (empty? p)
      (set cur (cond (= cur "/") (string "/" p) (empty? cur) p (string cur "/" p)))
      (unless (os/stat cur)
        (try (os/mkdir cur) ([_ _] nil))))))

(defn config/ensure-default-init [&opt target-path]
  (def path (or target-path (config/user-init-path)))
  (when (nil? (os/stat path))
    (def slash-idx (last (or (string/find-all "/" path) @[])))
    (when slash-idx
      (mkdir-p (string/slice path 0 slash-idx)))
    (let [body (if (string/has-suffix? "\n" config/default-init-template)
                 config/default-init-template
                 (string config/default-init-template "\n"))]
      (spit path body))
    true))

(defn config/eval-user-init [path]
  (table/clear config/user-color-overrides)
  (table/clear config/values)
  (each [k spec] (pairs config/options)
    (put config/values k (spec :default)))
  (set config/default-theme :dark)
  (set config/loading-init true)
  (defer (set config/loading-init false)
    (dofile path)))

(defcmd config/reload "Reload user ~/.config/verso/init.janet" []
  (def p (config/user-init-path))
  (if (= :file ((or (os/stat p) {}) :mode))
    (try
      (do
        (config/eval-user-init p)
        (theme/load (get-opt :theme :dark) true)
        (sync-view-opts nil)
        (overlay/width/set (numeric-opt :overlay-width 620 480 4096))
        (overlay/meta/style-set (keyword (or (get-opt :meta-style) :compact)))
        (each fid (frame/window/list)
          (repl/display/height-set fid (max 140 (math/round (or (get-opt :repl-height) 260)))))
        (config/apply-epub-layout)
        (hook/run :on-header-refresh)
        (ui/notification/send :info "Reloaded init.janet"))
      ([err _fib]
       (ui/notification/send :error (string "init.janet error: " err))))
    (ui/notification/send :info (string "No config file at " p))))
