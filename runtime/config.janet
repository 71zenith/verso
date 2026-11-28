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
  "Normalize theme aliases (:verso-dark -> :dark, :verso-light/:mono-light -> :light)."
  [name]
  (def k (keyword (or name :dark)))
  (case k
    :verso-dark :dark
    :verso-light :light
    :mono-light :light
    k))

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
        ([err _fib] (ui/notify :error (string "Option " k " handler error: " err))))))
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
  {:base00 "#121212"
   :base01 "#1c1c1c"
   :base02 "#2a2a2a"
   :base03 "#3e3e3e"
   :base04 "#9a9a9a"
   :base05 "#e6e6e6"
   :base06 "#ffffff"
   :base07 "#00afaf"
   :base08 "#5fd7d7"
   :base09 "#ffaf00"
   :base0A "#ff5f87"
   :base0B "#5fafff"
   :base0C "#cfcfcf"
   :base0D "#5faf5f"
   :base0E "#af87ff"
   :base0F "#b8b8b8"})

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
  (def p (theme/palette theme-kw))
  (def dark (theme/palette :dark))
  (def fs-small (or (get-opt :ui-font-size-small) 11))
  (def fs-row (or (get-opt :ui-font-size-row) 13))
  (def fs-meta-sm (or (get-opt :ui-font-size-meta-small) 11.5))
  (def fs-toast (or (get-opt :ui-font-size-toast) 14))
  (def fs-audio-icon (or (get-opt :ui-audio-icon-size) 18))
  (def sz-meta (or (get-opt :ui-font-size-meta) 12))
  (def fs-counter (max 9 (min 13 (math/round (* sz-meta 0.72)))))

  # All colors live in :root once; rules reference them with var().
  (def pal-keys [:base00 :base01 :base02 :base03 :base04 :base05 :base06 :base07
                 :base08 :base09 :base0A :base0B :base0C :base0D :base0E :base0F])
  (def root-props @{})
  (each k pal-keys
    (put root-props (string "--" k)
         (valid-css-color (get p k) (get config/default-base16 k))))
  (put root-props "--audio-bg" (valid-css-color (get dark :base01) (get config/default-base16 :base01)))
  (put root-props "--audio-chip-bg" "#1c1c1c")
  (put root-props "--audio-border" "#444444")
  (put root-props "--audio-fg" "#e6e6e6")
  (put root-props "--audio-muted" "#b0b0b0")
  (put root-props "--audio-accent" "#ffaf00")
  (put root-props "--audio-hover" "#3a3a3a")
  (put root-props "--audio-hover-fg" "#ffffff")
  (put root-props "--audio-min-h" "48px")
  (put root-props "--audio-btn-w" "36px")
  (put root-props "--audio-btn-h" "34px")
  (put root-props "--audio-play-w" "42px")
  (put root-props "--audio-speed-h" "26px")
  (put root-props "--shadow-popup" "rgba(0,0,0,0.72)")
  (put root-props "--shadow-panel" "rgba(0,0,0,0.78)")
  (put root-props "--shadow-toast" "rgba(0,0,0,0.65)")
  (put root-props "--shadow-audio" "rgba(0,0,0,0.6)")
  (put root-props "--fs-small" (string fs-small "px"))
  (put root-props "--fs-row" (string fs-row "px"))
  (put root-props "--fs-meta-sm" (string fs-meta-sm "px"))
  (put root-props "--fs-toast" (string fs-toast "px"))
  (put root-props "--fs-audio-icon" (string fs-audio-icon "px"))
  (put root-props "--fs-counter" (string fs-counter "px"))
  (def root-order [:base00 :base01 :base02 :base03 :base04 :base05 :base06 :base07
                   :base08 :base09 :base0A :base0B :base0C :base0D :base0E :base0F
                   :audio-bg :audio-chip-bg :audio-border :audio-fg :audio-muted
                   :audio-accent :audio-hover :audio-hover-fg
                   :audio-min-h :audio-btn-w :audio-btn-h :audio-play-w :audio-speed-h
                   :shadow-popup :shadow-panel :shadow-toast :shadow-audio
                   :fs-small :fs-row :fs-meta-sm :fs-toast :fs-audio-icon :fs-counter])
  (def root-css
    (string ":root { "
            (string/join
              (map |(string "--" $ ": " (get root-props (string "--" $)) ";") root-order)
              " ")
            " }\n"))

  # Palette references become variable references; values are declared once above.
  (def b0 "var(--base00)") (def b1 "var(--base01)") (def b2 "var(--base02)") (def b3 "var(--base03)")
  (def b4 "var(--base04)") (def b5 "var(--base05)") (def b6 "var(--base06)") (def b7 "var(--base07)")
  (def b8 "var(--base08)") (def b9 "var(--base09)") (def bA "var(--base0A)") (def bB "var(--base0B)")
  (def bC "var(--base0C)") (def bD "var(--base0D)") (def bE "var(--base0E)") (def bF "var(--base0F)")

  (def sans (css-font-stack (get-opt :ui-font-sans) "\"Google Sans\", \"IBM Plex Sans\", sans-serif" "sans-serif"))
  (def mono (css-font-stack (get-opt :ui-font-mono) "\"Helix Mono\", \"IBM Plex Mono\", monospace" "monospace"))
  (def sc (max 0.7 (min 1.8 (or (get-opt :ui-padding-scale) 1.0))))
  (def sz-title (or (get-opt :ui-font-size-title) 14.5))
  (def sz-body (or (get-opt :ui-font-size-body) 13.5))
  (def sz-mono (or (get-opt :ui-font-size-mono) 12.5))
  (def sz-log (max 10 (min 36 (or (get-opt :ui-log-font-size) 16))))
  (def bar-h (max 24 (or (get-opt :ui-bar-height) 28)))
  (def sw (max 180 (or (get-opt :sidebar-width) 260)))

  (string
    root-css
    "* { border-radius: 0px; outline-width: 0px; outline-style: none; }\n"
    "entry:focus-within, entry:focus-visible, textview:focus-within, textview:focus-visible, button:focus-visible, row:focus-visible, flowboxchild:focus-visible { outline: none; box-shadow: none; }\n"
    "entry selection, textview text selection, label selection { background-color: " b2 "; color: " b6 "; }\n"
    "window.lr-window { background-color: " b0 "; color: " b5 "; font-family: " sans "; font-size: " sz-body "px; }\n"
    ".lr-header-wrap { background-color: " b1 "; border-bottom: 1px solid " b2 "; }\n"
    ".lr-topbar { background-color: " b1 "; padding: " (px (* 4 sc)) " " (px (* 12 sc)) "; min-height: " bar-h "px; }\n"
    ".lr-topbar-title { font-family: " sans "; font-size: " sz-title "px; font-weight: 600; color: " b6 "; }\n"
    ".lr-topbar-chapter { font-family: " sans "; font-size: " sz-meta "px; color: " b4 "; margin-left: 10px; }\n"
    ".lr-sidebar { background-color: " b1 "; border-right: 1px solid " b2 "; min-width: " sw "px; padding: " (px (* 8 sc)) "; }\n"
    ".lr-sidebar scrolledwindow, .lr-sidebar viewport { background-color: " b1 "; }\n"
    ".lr-section-label { font-family: " sans "; font-size: var(--fs-small); font-weight: 600; letter-spacing: 0.08em; color: " b4 "; padding: 2px 4px 6px 4px; margin-bottom: 4px; border-bottom: 1px solid " b2 "; }\n"
    ".lr-sidebar-list { background-color: " b1 "; color: " b5 "; }\n"
    ".lr-sidebar-list row { background-color: " b1 "; font-family: " sans "; padding: " (px (* 4 sc)) " " (px (* 8 sc)) "; color: " b4 "; font-size: var(--fs-row); margin-bottom: 1px; border-left: 2px solid transparent; }\n"
    ".lr-sidebar-list row:hover { background-color: " b2 "; color: " b6 "; }\n"
    ".lr-sidebar-list row:selected { background-color: " b2 "; border-left: 2px solid " b7 "; color: " b6 "; font-weight: 500; }\n"
    ".lr-sidebar-meta { font-family: " mono "; font-size: var(--fs-meta-sm); color: " b4 "; margin-left: 8px; }\n"
    ".lr-pane-focused { border: 1px solid " b3 "; }\n"
    ".lr-pane-unfocused { border: 1px solid " b1 "; }\n"
    "paned > separator { background-color: " b2 "; min-width: 1px; min-height: 1px; }\n"
    ".lr-modeline { background-color: " b1 "; border-top: 1px solid " b2 "; padding: " (px (* 4 sc)) " " (px (* 12 sc)) "; min-height: " (max 24 (- bar-h 2)) "px; }\n"
    ".lr-modeline-label { font-family: " mono "; font-size: " sz-meta "px; color: " b5 "; }\n"
    ".lr-modeline-right { font-family: " mono "; font-size: " sz-meta "px; color: " b4 "; }\n"
    ".lr-repl-drawer, .lr-repl-pane { background-color: " b0 "; padding: " (px (* 14 sc)) " " (px (* 18 sc)) "; }\n"
    ".lr-repl-pane { border-top: none; }\n"
    ".lr-repl-drawer scrolledwindow, .lr-repl-drawer viewport, .lr-repl-pane scrolledwindow, .lr-repl-pane viewport { background-color: transparent; }\n"
    ".lr-repl-history { background-color: transparent; color: " b5 "; border: none; font-family: " mono "; font-size: " sz-mono "px; padding: 0px 0px " (px (* 10 sc)) " 0px; }\n"
    ".lr-repl-history text { background-color: transparent; color: " b5 "; }\n"
    ".lr-repl-prompt-bar { background-color: transparent; border: none; padding: " (px (* 10 sc)) " 0px 2px 0px; margin-top: " (px (* 8 sc)) "; }\n"
    ".lr-repl-prompt-label { font-family: " mono "; font-size: " sz-mono "px; font-weight: 700; color: " b4 "; margin-right: 6px; }\n"
    ".lr-repl-entry { background-color: transparent; color: " b6 "; border: none; box-shadow: none; font-family: " mono "; font-size: " sz-mono "px; min-height: 24px; }\n"
    ".lr-corfu-popup { background-color: " b1 "; border: 1px solid " b3 "; box-shadow: 0 8px 20px var(--shadow-popup); padding: 4px; }\n"
    ".lr-corfu-popup scrolledwindow, .lr-corfu-popup viewport, .lr-corfu-list { background-color: " b1 "; color: " b5 "; }\n"
    ".lr-corfu-list row { background-color: " b1 "; color: " b6 "; padding: 5px 10px; margin-bottom: 1px; }\n"
    ".lr-corfu-list row:hover, .lr-corfu-list row:selected { background-color: " b2 "; color: " b6 "; }\n"
    ".lr-corfu-sym { font-family: " mono "; font-size: " sz-mono "px; font-weight: 500; color: " b6 "; }\n"
    ".lr-corfu-meta { font-family: " sans "; font-size: " sz-meta "px; color: " b4 "; }\n"
    ".lr-corfu-doc-popup { background-color: " b1 "; border: 1px solid " b3 "; box-shadow: 0 8px 20px var(--shadow-popup); padding: 10px 14px; }\n"
    ".lr-corfu-doc-popup scrolledwindow, .lr-corfu-doc-popup viewport { background-color: transparent; }\n"
    ".lr-corfu-doc-title { font-family: " mono "; font-size: " sz-mono "px; font-weight: 700; color: " b6 "; }\n"
    ".lr-corfu-doc-kind { font-family: " sans "; font-size: var(--fs-small); font-weight: 600; color: " b7 "; margin-left: 8px; }\n"
    ".lr-corfu-doc-body { font-family: " sans "; font-size: " sz-meta "px; color: " b5 "; }\n"
    ".lr-overlay-panel { background-color: " b1 "; border: 1px solid " b3 "; box-shadow: 0 12px 32px var(--shadow-panel); padding: " (px (* 10 sc)) " " (px (* 12 sc)) "; min-width: 560px; }\n"
    ".lr-overlay-panel scrolledwindow, .lr-overlay-panel viewport, .lr-overlay-list { background-color: " b1 "; color: " b5 "; }\n"
    ".lr-overlay-header { border-bottom: 1px solid " b2 "; padding-bottom: 6px; margin-bottom: 6px; }\n"
    ".lr-overlay-header-compact { border-bottom: none; padding-bottom: 0px; margin-bottom: 0px; }\n"
    ".lr-overlay-prompt { font-family: " sans "; font-size: " sz-title "px; font-weight: 600; color: " b6 "; margin-right: 8px; }\n"
    ".lr-overlay-entry { background-color: " b0 "; color: " b6 "; border: 1px solid " b2 "; padding: " (px (* 6 sc)) " " (px (* 54 sc)) " " (px (* 6 sc)) " " (px (* 10 sc)) "; font-family: " mono "; font-size: var(--fs-row); }\n"
    ".lr-overlay-entry-no-counter { padding-right: " (px (* 10 sc)) "; }\n"
    ".lr-overlay-entry placeholder { color: " b4 "; opacity: 0.78; }\n"
    ".lr-overlay-counter { font-family: " mono "; font-size: var(--fs-counter); color: " b4 "; margin-left: 6px; }\n"
    ".lr-overlay-list row { background-color: " b1 "; padding: " (px (* 5 sc)) " " (px (* 10 sc)) "; margin-bottom: 1px; border-left: 2px solid transparent; }\n"
    ".lr-overlay-list row:hover, .lr-overlay-list row:selected, .lr-overlay-row-active { background-color: " b2 "; border-left: 2px solid " b6 "; }\n"
    ".lr-overlay-group { font-family: " sans "; font-size: var(--fs-small); font-weight: 600; color: " b4 "; letter-spacing: 0.08em; border-bottom: 1px solid " b2 "; padding: 6px 10px 2px 10px; margin-top: 2px; }\n"
    ".lr-overlay-item-title { font-family: " sans "; font-size: " sz-body "px; font-weight: 500; color: " b6 "; }\n"
    ".lr-overlay-item-sub { font-family: " sans "; font-size: " sz-meta "px; color: " b4 "; }\n"
    ".lr-overlay-item-hint { font-family: " mono "; font-size: 10.5px; color: " b4 "; margin-left: 12px; }\n"
    ".lr-wk-key { font-family: " mono "; font-size: " sz-mono "px; font-weight: 700; color: " b6 "; }\n"
    ".lr-wk-prefix-key { font-family: " mono "; font-size: " sz-mono "px; font-weight: 700; color: " b7 "; }\n"
    ".lr-wk-group { font-family: " sans "; font-size: " sz-mono "px; font-weight: 600; color: " b9 "; }\n"
    ".lr-wk-desc { font-family: " sans "; font-size: " sz-mono "px; color: " b5 "; }\n"
    ".lr-popover-card { background-color: " b1 "; border: 1px solid " b3 "; box-shadow: 0 10px 26px var(--shadow-panel); padding: " (px (* 14 sc)) " " (px (* 18 sc)) "; }\n"
    ".lr-popover-card scrolledwindow, .lr-popover-card viewport { background-color: transparent; }\n"
    ".lr-popover-text { font-family: " sans "; font-size: var(--fs-row); line-height: 1.45; color: " b5 "; }\n"
    ".lr-toast { background-color: " b1 "; border: 1px solid " b3 "; box-shadow: 0 6px 18px var(--shadow-toast); padding: 8px 14px; color: " b5 "; font-family: " sans "; font-size: var(--fs-toast); }\n"
    ".lr-toast-info { border-left: 3px solid " b7 "; }\n"
    ".lr-toast-warn { border-left: 3px solid " b9 "; }\n"
    ".lr-toast-error { border-left: 3px solid " bA "; }\n"
    ".lr-text-scroll, .lr-text-scroll viewport { background-color: " b0 "; color: " b5 "; }\n"
    ".lr-text-view { background-color: " b0 "; color: " b5 "; font-family: " mono "; font-size: " sz-log "px; padding: " (px (* 12 sc)) " " (px (* 16 sc)) "; }\n"
    ".lr-text-view text { background-color: " b0 "; color: " b5 "; }\n"
    ".lr-list-view, .lr-grid-view, .lr-sectioned-grid, .lr-sectioned-list { background-color: " b0 "; color: " b5 "; padding: " (px (* 12 sc)) " " (px (* 16 sc)) "; }\n"
    ".lr-sectioned-grid, .lr-sectioned-list { padding-top: " (px (* 24 sc)) "; }\n"
    ".lr-series-header { border-bottom: 1px solid " b2 "; padding-bottom: " (px (* 6 sc)) "; margin-top: " (px (* 6 sc)) "; }\n"
    ".lr-series-title { font-family: " sans "; font-size: " (+ sz-title 1.5) "px; font-weight: 700; color: " b6 "; }\n"
    ".lr-series-count { font-family: " mono "; font-size: " sz-meta "px; color: " b4 "; }\n"
    ".lr-series-flow { background-color: " b0 "; }\n"
    ".lr-series-flow flowboxchild { padding: 0px; background-color: transparent; }\n"
    ".lr-list-card { background-color: " b1 "; border: 1px solid " b2 "; padding: " (px (* 8 sc)) " " (px (* 10 sc)) "; margin: " (px (* 4 sc)) "; }\n"
    ".lr-list-view row:selected .lr-list-card, .lr-grid-view child:selected .lr-list-card, .lr-series-flow flowboxchild:selected .lr-list-card { background-color: " b2 "; border-color: " b9 "; }\n"
    ".lr-list-title { font-family: " sans "; font-size: " sz-body "px; font-weight: 600; color: " b6 "; }\n"
    ".lr-list-sub { font-family: " sans "; font-size: " sz-meta "px; color: " b4 "; }\n"
    ".lr-list-meta { font-family: " mono "; font-size: var(--fs-meta-sm); color: " b4 "; }\n"
    ".lr-audio-bar { background-color: var(--audio-bg); border: 1px solid var(--audio-border); border-radius: 0px; box-shadow: 0 10px 28px var(--shadow-audio); color: var(--audio-fg); min-height: var(--audio-min-h); padding: " (px (* 6 sc)) " " (px (* 14 sc)) "; }\n"
    ".lr-audio-btn { background-color: transparent; background-image: none; border: none; border-radius: 0px; box-shadow: none; color: var(--audio-fg); font-family: " mono "; font-size: var(--fs-audio-icon); min-width: var(--audio-btn-w); min-height: var(--audio-btn-h); padding: 3px 9px; }\n"
    ".lr-audio-btn:hover { background-color: var(--audio-hover); color: var(--audio-hover-fg); }\n"
    ".lr-audio-btn.lr-audio-play { color: var(--audio-accent); font-weight: 700; min-width: var(--audio-play-w); }\n"
    ".lr-audio-time { color: var(--audio-muted); font-family: " mono "; font-size: var(--fs-row); }\n"
    ".lr-audio-speaker { background-color: var(--audio-chip-bg); border: 1px solid var(--audio-border); border-radius: 0px; color: var(--audio-accent); font-family: " sans "; font-size: var(--fs-row); font-weight: 600; padding: 2px 7px; }\n"
    ".lr-audio-speed { background-color: var(--audio-chip-bg); background-image: none; border: 1px solid var(--audio-border); border-radius: 0px; box-shadow: none; color: var(--audio-fg); font-family: " mono "; font-size: var(--fs-row); min-height: var(--audio-speed-h); padding: 2px 9px; }\n"
    ".lr-audio-speed:hover { background-color: var(--audio-hover); color: var(--audio-hover-fg); }\n"
    ".vr-hide-scrollbars scrollbar { min-width: 0px; min-height: 0px; opacity: 0; margin: 0px; padding: 0px; }\n"
    ".vr-hide-scrollbars scrollbar slider { min-width: 0px; min-height: 0px; }\n"))

(defn theme/apply-to-buffer [buf-id &opt theme-kw]
  (when (= (buf/type buf-id) :document)
    (def info (doc/info buf-id))
    (if (and info (= (info :kind) :comic) (true? (get-opt :comic-disable-recolor true)))
      (do
        (mode/disable buf-id :dark-mode)
        (mode/disable buf-id :sepia-mode)
        (doc/set-recolor buf-id :none))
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
        (doc/set-recolor buf-id rec {:bg (pal :base00) :fg (pal :base05) :contrast contrast})))))

(defcmd theme/load "Load and activate named Base16 theme" [&opt theme-kw quiet]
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
      (ui/load-css css)
      (def pal (theme/palette k))
      (each fid (frame/list)
        (ui/set-progress-colors fid (pal :base02) (pal :base0B) (pal :base07))
        (ui/set-sidebar-width fid (max 180 (or (get-opt :sidebar-width) 260))))
      (overlay/set-width (max 480 (or (get-opt :overlay-width) 620)))
      (overlay/set-marginalia-style (keyword (or (get-opt :marginalia-style) :compact)))
      (each bid (buf/list)
        (theme/apply-to-buffer bid k))
      (hook/run :on-theme-change k)
      (unless quiet
        (ui/notify :info (string "Theme: " (string k)) {:timeout-ms 1500}))
      k)
    (do
      (ui/notify :warn (string "Unknown theme: " k))
      nil)))

(defcmd theme/toggle "Toggle between configured :toggle-themes pair" []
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

(defcmd theme/rotate "Cycle through all registered themes" []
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
                (and (= (buf/type bid) :document)
                     (let [info (doc/info bid)]
                       (and info (info :reflowable)))))
              (buf/list))))
  (each bid targets
    (when-let [info (doc/info bid)]
      (when (info :reflowable)
        (def opts @{:width (max 360 (or (info :viewport-w) def-w))
                    :height (max 480 (or (info :viewport-h) def-h))
                    :font-size fsize
                    :ignore-publisher-css ignore-pub
                    :css css})
        (if cb
          (doc/set-epub-layout bid opts cb)
          (doc/set-epub-layout bid opts))))))

# ---------- Built-in Themes ----------

(define-theme :dark
  (merge config/default-base16 {:recolor :dark}))

(define-theme :light
  {:base00 "#F4F4F4"
   :base01 "#EAEAEA"
   :base02 "#D4D4D4"
   :base03 "#B0B0B0"
   :base04 "#4F4F4F"
   :base05 "#181818"
   :base06 "#000000"
   :base07 "#007A7A"
   :base08 "#006B8F"
   :base09 "#B25900"
   :base0A "#B02048"
   :base0B "#1D5FB8"
   :base0C "#9E2A6B"
   :base0D "#2E7D32"
   :base0E "#6A3FA0"
   :base0F "#0E6B8F"
   :recolor :none})

(define-theme :sepia
  {:base00 "#F4ECD8"
   :base01 "#EBE1C8"
   :base02 "#DDD0B0"
   :base03 "#B5A584"
   :base04 "#5B4A38"
   :base05 "#3B2F23"
   :base06 "#241910"
   :base07 "#007878"
   :base08 "#286E75"
   :base09 "#A65E00"
   :base0A "#A8324C"
   :base0B "#2D5F9A"
   :base0C "#8F3A62"
   :base0D "#3D6E3D"
   :base0E "#6C458E"
   :base0F "#2B6A88"
   :recolor :sepia})

# ---------- All v0.4 Standard Options ----------

(defn- refresh-theme-soon [_] (theme/load (get-opt :theme :dark) true))
(defn- sync-view-opts [_]
  (doc/set-view-opts {:zoom-min (get-opt :zoom-min 0.25)
                      :zoom-max (get-opt :zoom-max 5.0)
                      :wheel-zoom-on-cursor (true? (get-opt :wheel-zoom-on-cursor true))
                      :smooth-scroll (true? (get-opt :smooth-scroll true))
                      :auto-resize-on-window (true? (get-opt :auto-resize-on-window true))}))
(defn- refresh-epub [_] (config/apply-epub-layout))

# 1. Theme & Base16 Colors
(eachp [k v] config/default-base16
  (config/register-opt k v {:doc (string "Base16 color slot " k) :on-change refresh-theme-soon}))
(defopt :theme :dark {:doc "Active theme (:dark, :light, :sepia, or custom)" :on-change (fn [v] (theme/load v true))})
(defopt :toggle-themes [:dark :light] {:doc "Pair of themes cycled by `theme/toggle` (SPC t T)"})
(defopt :dark-mode-contrast 1.0 {:doc "GPU recolor contrast factor (0.5 to 1.5)" :on-change refresh-theme-soon})
(defopt :selection-color "" {:doc "Optional hex color for selection/caret highlights (empty uses theme :base09 amber)"})

# 2. Typography & Spacing
(defopt :ui-font-sans "\"Google Sans\", \"IBM Plex Sans\", sans-serif" {:doc "Sans-serif font stack for UI content" :on-change refresh-theme-soon})
(defopt :ui-font-mono "\"Helix Mono\", \"IBM Plex Mono\", monospace" {:doc "Monospace font stack for technical chrome" :on-change refresh-theme-soon})
(defopt :ui-font-size-title 14.5 {:doc "Header & section title font size (px)" :on-change refresh-theme-soon})
(defopt :ui-font-size-body 13.5 {:doc "Primary UI item & popover font size (px)" :on-change refresh-theme-soon})
(defopt :ui-font-size-meta 12 {:doc "Metadata, modeline & secondary text size (px)" :on-change refresh-theme-soon})
(defopt :ui-font-size-mono 12.5 {:doc "REPL & which-key monospace size (px)" :on-change refresh-theme-soon})
(defopt :ui-log-font-size 16 {:doc "Font size in pixels for *Log* and text buffers" :on-change refresh-theme-soon})
(defopt :ui-font-size-small 11 {:doc "Small UI label font size (section labels, group headers)" :on-change refresh-theme-soon})
(defopt :ui-font-size-row 13 {:doc "Row and popover text font size" :on-change refresh-theme-soon})
(defopt :ui-font-size-meta-small 11.5 {:doc "Small metadata font size" :on-change refresh-theme-soon})
(defopt :ui-font-size-toast 14 {:doc "Toast text font size" :on-change refresh-theme-soon})
(defopt :ui-audio-icon-size 18 {:doc "Audio player button glyph font size" :on-change refresh-theme-soon})
(defopt :ui-padding-scale 1.0 {:doc "Global multiplier for UI padding and spacing" :on-change refresh-theme-soon})
(defopt :ui-bar-height 28 {:doc "Top headerline & bottom modeline min height (px)" :on-change refresh-theme-soon})
(defopt :sidebar-width 260 {:doc "TOC sidebar width in pixels" :on-change refresh-theme-soon})
(defopt :overlay-width 620 {:doc "Default overlay picker width in pixels" :on-change (fn [v] (overlay/set-width (max 480 v)))})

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
(defopt :auto-resize-on-window true {:doc "Refit or scale active documents when window resizes" :on-change sync-view-opts})

# 4b. REPL & Live Config
(defopt :repl-welcome-message "REPL ready." {:doc "Greeting line displayed when a REPL session starts (empty disables banner)"})
(defopt :repl-display :drawer {:doc "REPL presentation mode (:drawer below the modeline, or :window in the current pane)"})
(defopt :repl-height 260 {:doc "Height in pixels of the REPL drawer" :on-change (fn [v] (when (number? v) (each fid (frame/list) (repl/set-height fid (math/round v)))))})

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
(defopt :marginalia-style :compact {:doc "Initial Marginalia density (:full, :compact, :hidden)" :on-change (fn [v] (overlay/set-marginalia-style (keyword v)))})
(defopt :which-key-delay-ms 280 {:doc "Delay before which-key popup appears (ms)" :on-change (fn [v] (set modes/which-key-delay-ms (or v 280)))})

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
  ```# ~/.config/verso/init.janet — verso v0.4 configuration (reloaded via config/reload)
# Call `(set-opt :key value)` to customize defaults cleanly.

# ── 1. Theme & Base16 Colors ──────────────────────────────────────────────────
# (set-opt :theme :dark)                           # :dark | :light | :sepia
# (set-opt :toggle-themes [:dark :light])
# (set-opt :dark-mode-contrast 1.0)                 # 0.5 .. 1.5
# (set-opt :selection-color "")                     # Optional hex highlight color (empty = theme :base09)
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

# ── 2. Typography & Spacing ───────────────────────────────────────────────────
# (set-opt :ui-font-sans "Google Sans")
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

# ── 3. Chrome & Dashboard ─────────────────────────────────────────────────────
# (set-opt :show-headerline true)
# (set-opt :show-modeline true)
# (set-opt :header-progress-mode :book)             # :book | :chapter
# (set-opt :header-progress-ticks true)
# (set-opt :headerline-format :default)
# (set-opt :modeline-format :default)
# (set-opt :startup-view :welcome)                  # :welcome | :library | :calibre | :session
# (set-opt :dashboard-username "")                  # Empty reads $USER from environment
# (set-opt :dashboard-accent-color "")              # Empty uses theme :base0B (#5fafff)

# ── 4. Scrolling, Zoom & Page Layout ──────────────────────────────────────────
# (set-opt :smooth-scroll true)
# (set-opt :scroll-step 96)
# (set-opt :move-screen-ratio 0.5)
# (set-opt :default-fit-mode :best-fit)             # :best-fit | :fit-width | :fit-height | :fit-content | :original
# (set-opt :zoom-step 1.15)
# (set-opt :zoom-min 0.25)
# (set-opt :zoom-max 5.0)
# (set-opt :wheel-zoom-on-cursor true)
# (set-opt :auto-resize-on-window true)

# ── 4b. REPL ──────────────────────────────────────────────────────────────────
# (set-opt :repl-welcome-message "REPL ready.")
# (set-opt :repl-display :drawer)                  # :drawer | :window (:split is an alias)
# (set-opt :repl-height 260)

# ── 5. EPUB Layout ────────────────────────────────────────────────────────────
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

# ── 6. Comics (CBZ) ───────────────────────────────────────────────────────────
# (set-opt :comic-disable-recolor true)
# (set-opt :comic-default-fit-mode :best-fit)

# ── 7. Search & Completion ────────────────────────────────────────────────────
# (set-opt :search-case-mode :smart)                # :smart | :insensitive | :sensitive
# (set-opt :search-regex false)
# (set-opt :search-wrap true)
# (set-opt :search-debounce-ms 200)
# (set-opt :search-highlight-all true)
# (set-opt :marginalia-style :compact)              # :full | :compact | :hidden
# (set-opt :which-key-delay-ms 280)

# ── 8. Workspace Sessions, Auto-Reload & Zen ──────────────────────────────────
# (set-opt :session-auto-restore false)
# (set-opt :session-save-debounce-ms 1500)
# (set-opt :auto-reload true)
# (set-opt :auto-reload-debounce-ms 300)
# (set-opt :zen-fullscreen true)

# ── 9. Plugins, Yomitan, OCR & Analytics ──────────────────────────────────────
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

# ── 10. Discord Rich Presence ─────────────────────────────────────────────────
# (set-opt :discord-rpc-enabled false)
# (set-opt :discord-client-id "")                  # Discord Application Client ID
# (set-opt :discord-show-title true)
# (set-opt :discord-show-chapter true)
# (set-opt :discord-show-page true)
# (set-opt :discord-idle-text "On the dashboard")

# ── 11. Offline Multi-Voice TTS ───────────────────────────────────────────────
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
        (overlay/set-width (max 480 (or (get-opt :overlay-width) 620)))
        (overlay/set-marginalia-style (keyword (or (get-opt :marginalia-style) :compact)))
        (each fid (frame/list)
          (repl/set-height fid (max 140 (math/round (or (get-opt :repl-height) 260)))))
        (config/apply-epub-layout)
        (hook/run :on-header-refresh)
        (ui/notify :info "Reloaded init.janet"))
      ([err _fib]
       (ui/notify :error (string "init.janet error: " err))))
    (ui/notify :info (string "No config file at " p))))

(hook/add :on-doc-resize :epub-auto-reflow
  (fn [bid _w _h _old-w]
    (config/apply-epub-layout bid))
  {:priority 50})
