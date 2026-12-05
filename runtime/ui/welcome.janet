# runtime/ui/welcome.janet — Minimal Centered *Welcome* Canvas Dashboard

(import core/hooks :prefix "")
(import core/commands :prefix "")
(import core/config :prefix "")
(import core/util :prefix "")

(var welcome/buf-id nil)
(def welcome/accent-slots [:base07 :base08 :base09 :base0A :base0B :base0D :base0E])
(var welcome/last-accent-slot nil)
(var welcome/current-accent nil)
(var welcome/rng (math/rng (string (os/time) ":" (os/clock))))

(defn- clean-font-name [s fallback] (def raw (->> (string (or s "")) (string/replace-all "\"" "")
                (string/replace-all "'" "") (string/trim))) (if (empty? raw) fallback raw))

(defn welcome/resolve-username
  "Resolve the greeting username from `:ui/startup/dashboard-username` or environment variables."
  []
  (def opt (get-opt :ui/startup/dashboard-username ""))
  (def clean-opt (if (string? opt) (string/trim opt) "")) (if (not (empty? clean-opt)) clean-opt
    (or (let [u (os/getenv "USER")] (when (and (string? u) (not (empty? u))) u))
        (let [u (os/getenv "LOGNAME")] (when (and (string? u) (not (empty? u))) u))
        (let [u (os/getenv "USERNAME")] (when (and (string? u) (not (empty? u))) u)) "reader")))

(defn welcome/pick-next-accent
  "Choose the next theme accent color (or custom `:ui/startup/dashboard-accent-color`) for the `*Welcome*` canvas."
  []
  (def pal (theme/palette))
  (def custom (let [c (get-opt :ui/startup/dashboard-accent-color "")] (if (string? c) (string/trim c) "")))
  (if (not (empty? custom)) (do (set welcome/current-accent custom) custom) (do
      (def cands (filter |(not= $ welcome/last-accent-slot) welcome/accent-slots))
      (def idx (math/rng-int welcome/rng (length cands))) (def slot (get cands idx (welcome/accent-slots 0)))
      (set welcome/last-accent-slot slot) (def col (get pal slot "#5fafff")) (set welcome/current-accent col)
      col)))

(defn welcome/draw
  "Render the centered `*Welcome*` dashboard greeting onto canvas buffer BID."
  [&opt bid]
  (def target (or bid welcome/buf-id))
  (when (and target (= (buf/state/type target) :canvas)) (def sz (canvas/view/size target))
    (def cw (max 700 (get sz :w 1280))) (def ch (max 420 (get sz :h 760))) (def pal (theme/palette))
    (def uname (welcome/resolve-username))
    (def custom-accent (let [c (get-opt :ui/startup/dashboard-accent-color "")]
                         (if (string? c) (string/trim c) ""))) (def accent (cond
        (not (empty? custom-accent)) custom-accent (string? welcome/current-accent) welcome/current-accent
        true (welcome/pick-next-accent)))
    (def sans (clean-font-name (get-opt :ui/typography/font-sans) "Inter, IBM Plex Sans, sans-serif"))
    (def mono (clean-font-name (get-opt :ui/typography/font-mono) "Helix Mono, IBM Plex Mono, monospace"))

    (def cx (* cw 0.5)) (def cy (- (* ch 0.5) 32))

    (def greeting-markup (string "<span foreground=\"" (pal :base05) "\">Hello, </span>"
              "<span foreground=\"" (util/pango-escape accent) "\">" (util/pango-escape uname) "</span>"))

    (def ops @[[:clear (pal :base00)] [:text cx cy greeting-markup
         {:size 60 :font sans :bold true :markup true :align :center :color (pal :base05)}]])
    (canvas/render/draw target ops)))

(defn welcome/ensure-buffer
  "Ensure the `*Welcome*` canvas buffer exists, draw it, and return its buffer id."
  []
  (def alive? (util/buf-alive? welcome/buf-id)) (unless alive?
    (set welcome/buf-id (buf/lifecycle/create :canvas {:title "*Welcome*" :internal true})))
  (welcome/draw welcome/buf-id) welcome/buf-id)

(defcmd welcome/open "Open minimal *Welcome* dashboard" [] (def bid (welcome/ensure-buffer))
  # :on-buf-switch advances the accent once when the buffer actually becomes
  # current; calling pick-next-accent here as well advanced it twice.
  (when-let [fid (frame/window/current) pid (frame/focus/pane fid)] (pane/buffer/set pid bid)) bid)

(hook/add :on-canvas-resize :welcome-resize (fn [bid _w _h] (when (= bid welcome/buf-id) (welcome/draw bid)))
  {:priority 40})

(hook/add :on-buf-switch :welcome-switch (fn [bid] (when (= bid welcome/buf-id) (welcome/pick-next-accent)
      (welcome/draw bid))) {:priority 40})

(hook/add :on-theme-change :welcome-theme (fn [_t] (when welcome/last-accent-slot
      (set welcome/current-accent (get (theme/palette) welcome/last-accent-slot (get (theme/palette) :base0B))))
    (welcome/draw)) {:priority 60})

(hook/add :on-opt-change :welcome-opts (fn [k _v]
    (when (or (= k :ui/startup/dashboard-username) (= k :ui/startup/dashboard-accent-color) (= k :ui/typography/font-sans) (= k :ui/typography/font-mono))
      (welcome/draw))) {:priority 60})
