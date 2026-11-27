# runtime/welcome.janet — Minimal Centered *Welcome* Canvas Dashboard

(import hooks :prefix "")
(import commands :prefix "")
(import config :prefix "")

(var welcome/buf-id nil)

(defn- pango-escape [s]
  (->> (string (or s ""))
       (string/replace-all "&" "&amp;")
       (string/replace-all "<" "&lt;")
       (string/replace-all ">" "&gt;")
       (string/replace-all "\"" "&quot;")))

(defn welcome/draw [&opt bid]
  (def target (or bid welcome/buf-id))
  (when (and target (= (buf/type target) :canvas))
    (def sz (canvas/size target))
    (def cw (max 700 (get sz :w 1280)))
    (def ch (max 420 (get sz :h 760)))
    (def pal (theme/palette))
    (def uname (or (get-opt :dashboard-username) (os/getenv "USER") "reader"))
    (def accent (or (get-opt :dashboard-accent-color) (pal :base0B) "#5fafff"))
    (def sans (or (get-opt :ui-font-sans) "Google Sans, IBM Plex Sans, sans-serif"))
    (def mono (or (get-opt :ui-font-mono) "Helix Mono, IBM Plex Mono, monospace"))

    (def cx (* cw 0.5))
    (def cy (- (* ch 0.5) 36))

    (def greeting-markup
      (string "<span foreground=\"" (pal :base05) "\">Hello, </span>"
              "<span foreground=\"" (pango-escape accent) "\">" (pango-escape uname) "</span>"))
    (def hints-markup
      (string "<span foreground=\"" (pal :base0E) "\">SPC f f</span>"
              "<span foreground=\"" (pal :base03) "\">  Open    </span>"
              "<span foreground=\"" (pal :base0E) "\">SPC f l</span>"
              "<span foreground=\"" (pal :base03) "\">  Library    </span>"
              "<span foreground=\"" (pal :base0E) "\">M-x</span>"
              "<span foreground=\"" (pal :base03) "\">  Commands</span>"))

    (def ops
      @[[:clear (pal :base00)]
        [:text cx cy greeting-markup
         {:size 32 :font sans :bold true :markup true :align :center :color (pal :base05)}]
        [:text cx (+ cy 54) hints-markup
         {:size 13 :font mono :markup true :align :center :color (pal :base04)}]])
    (canvas/draw target ops)))

(defn welcome/ensure-buffer []
  (def alive? (and welcome/buf-id (find |(= $ welcome/buf-id) (buf/list))))
  (unless alive?
    (set welcome/buf-id (buf/create :canvas {:title "*Welcome*" :internal true})))
  (welcome/draw welcome/buf-id)
  welcome/buf-id)

(defcmd welcome/open "Open minimal *Welcome* dashboard" []
  (def bid (welcome/ensure-buffer))
  (when-let [fid (frame/current)
             pid (frame/active-pane fid)]
    (pane/set-buf pid bid))
  (welcome/draw bid)
  bid)

(hook/add :on-canvas-resize :welcome-resize
  (fn [bid _w _h]
    (when (= bid welcome/buf-id)
      (welcome/draw bid)))
  {:priority 40})

(hook/add :on-buf-switch :welcome-switch
  (fn [bid]
    (when (= bid welcome/buf-id)
      (welcome/draw bid)))
  {:priority 40})

(hook/add :on-theme-change :welcome-theme
  (fn [_t] (welcome/draw))
  {:priority 60})

(hook/add :on-opt-change :welcome-opts
  (fn [k _v]
    (when (or (= k :dashboard-username) (= k :dashboard-accent-color) (= k :ui-font-sans) (= k :ui-font-mono))
      (welcome/draw)))
  {:priority 60})
