# runtime/plugins/footnote.janet — Link Handling, Citation Peeking & Inline Previews

(import hooks :prefix "")
(import commands :prefix "")
(import config :prefix "")
(import log :prefix "")

(var footnote/last-tex-id nil)
(var footnote/last-hover nil) # {:buf-id :word :bbox}

(defn- cur-buf []
  (when-let [fid (frame/current)
             pid (frame/active-pane fid)]
    (pane/get-buf pid)))

(defn- cleanup-last-tex []
  (when footnote/last-tex-id
    (try (img/free footnote/last-tex-id) ([_ _] nil))
    (set footnote/last-tex-id nil)))

(defn- link-text-at-bbox [buf-id page bbox]
  (when bbox
    (def cx (* 0.5 (+ (bbox 0) (bbox 2))))
    (def cy (* 0.5 (+ (bbox 1) (bbox 3))))
    (when-let [hit (doc/stext-hit buf-id page cx cy)]
      (get hit :word))))

(defn- is-footnote-link? [buf-id page link]
  (def bbox (get link :bbox))
  (def w (if bbox (- (bbox 2) (bbox 0)) 999))
  (def h (if bbox (- (bbox 3) (bbox 1)) 999))
  (def anchor-txt (string/trim (or (link-text-at-bbox buf-id page bbox) "")))
  (or (< h 16)
      (< w 24)
      (string/has-prefix? "[" anchor-txt)
      (and (> (length anchor-txt) 0) (<= (length anchor-txt) 4)
           (all (fn [c] (or (and (>= c 48) (<= c 57)) (= c 42) (= c 91) (= c 93))) anchor-txt))))

(defn footnote/peek-link
  "Preview an internal link target using doc/render-region (PDF) or extracted text (EPUB)."
  [buf-id link &opt anchor-bbox anchor-page]
  (def dest-page (get link :page))
  (def info (doc/info buf-id))
  (def src-page (or anchor-page (get link :src-page) (when info (info :page)) 1))
  (def bbox (or anchor-bbox (get link :bbox) [40 60 120 80]))
  (def pal (theme/palette))
  (defn pango-esc [s]
    (->> (string (or s ""))
         (string/replace-all "&" "&amp;")
         (string/replace-all "<" "&lt;")
         (string/replace-all ">" "&gt;")))
  (if (or (nil? dest-page) (<= dest-page 0))
    (ui/notify :info (string "Link: " (or (link :uri) (link :target) "")) {:timeout-ms 2000})
    (if (and info (not (info :reflowable)))
      (let [dx (or (get link :dest-x) 0.0)
            dy (or (get link :dest-y) 0.0)
            rx0 (max 0.0 (- dx 28.0))
            ry0 (if (> dy 0.0) (max 0.0 (- dy 16.0)) 36.0)
            rx1 (+ rx0 520.0)
            ry1 (+ ry0 220.0)]
        (doc/render-region buf-id dest-page [rx0 ry0 rx1 ry1] 1.8
          (fn [tex-id meta-or-err]
            (cleanup-last-tex)
            (if tex-id
              (do
                (set footnote/last-tex-id tex-id)
                (ui/popover-show buf-id bbox
                  {:page src-page
                   :tex-id tex-id
                   :markup true
                   :text (string "<span foreground=\"" (pal :base06) "\"><b>Page " dest-page "</b></span>  "
                                 "<span foreground=\"" (pal :base04) "\">· double-click to jump</span>")
                   :max-w 620}))
              (let [sr (doc/stext-range buf-id dest-page 0 460)
                    txt (string/trim (or (get sr :text) ""))]
                (ui/popover-show buf-id bbox
                  {:page src-page
                   :markup true
                   :text (string "<span foreground=\"" (pal :base06) "\"><b>Page " dest-page "</b></span>  "
                                 "<span foreground=\"" (pal :base04) "\">· double-click to jump</span>\n\n"
                                 "<span foreground=\"" (pal :base05) "\">"
                                 (pango-esc (if (empty? txt) (string "(" meta-or-err ")") txt))
                                 "</span>")
                   :max-w 620}))))))
      (let [sr (doc/stext-range buf-id dest-page 0 520)
            txt (string/trim (or (get sr :text) ""))]
        (ui/popover-show buf-id bbox
          {:page src-page
           :markup true
           :text (string "<span foreground=\"" (pal :base06) "\"><b>Page " dest-page "</b></span>  "
                         "<span foreground=\"" (pal :base04) "\">· double-click to jump</span>\n\n"
                         "<span foreground=\"" (pal :base05) "\">" (pango-esc txt) "</span>")
           :max-w 620})))))

(defn footnote/find-link-at [buf-id page &opt bbox]
  (def links (doc/links buf-id page))
  (if (empty? links)
    nil
    (if bbox
      (let [cx (* 0.5 (+ (bbox 0) (bbox 2)))
            cy (* 0.5 (+ (bbox 1) (bbox 3)))]
        (or (find (fn [l]
                    (let [b (l :bbox)]
                      (and (>= cx (- (b 0) 6)) (<= cx (+ (b 2) 6))
                           (>= cy (- (b 1) 6)) (<= cy (+ (b 3) 6)))))
                  links)
            (links 0)))
      (find (fn [l] (and (l :page) (> (l :page) 0))) links))))

(hook/add :on-word-hover :footnote-track-hover
  (fn [buf-id word bbox]
    (set footnote/last-hover @{:buf-id buf-id :word word :bbox bbox}))
  {:priority 80})

(hook/add :on-link-click :footnote-click
  (fn [buf-id link]
    (def uri (or (link :uri) (link :target) ""))
    (cond
      (and (link :external) (not (empty? uri)))
      (let [info (doc/info buf-id)
            pg (or (get link :src-page) (when info (info :page)) 1)
            bbox (or (get link :bbox) [40 60 120 80])]
        (ui/popover-show buf-id bbox
          {:page pg
           :text (string uri "\n\nDouble-click to open")
           :max-w 420}))

      (and (link :page) (> (link :page) 0))
      (footnote/peek-link buf-id link)))
  {:priority 40})

(hook/add :on-link-activate :footnote-activate
  (fn [buf-id link]
    (ui/popover-hide)
    (def uri (or (link :uri) (link :target) ""))
    (cond
      (and (link :external) (not (empty? uri)))
      (do
        (ui/notify :info (string "Opening URI: " uri) {:timeout-ms 1500})
        (portal/open-uri uri))

      (and (link :page) (> (link :page) 0))
      (do
        (hook/run :on-jump-record buf-id)
        (doc/goto buf-id (link :page)))))
  {:priority 40})

(defcmd footnote/peek-at-point "Peek internal link or footnote on current page" []
  (when-let [bid (cur-buf)
             info (doc/info bid)]
    (def page (info :page))
    (def hover-bbox (when (and footnote/last-hover (= (footnote/last-hover :buf-id) bid))
                      (footnote/last-hover :bbox)))
    (if-let [link (footnote/find-link-at bid page hover-bbox)]
      (footnote/peek-link bid link (or hover-bbox (link :bbox)) page)
      (ui/notify :info "No internal link found on page" {:timeout-ms 1500}))))
