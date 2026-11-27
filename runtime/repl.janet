# runtime/repl.janet — Corfu-Style Symbol Completion for Live REPL

(import commands :prefix "")
(import config :prefix "")

(var repl/root-env nil)

(defn repl/set-env [env]
  (set repl/root-env env))

(defn- walk-env-symbols [env seen out]
  (var cur env)
  (while cur
    (eachp [k v] cur
      (when (symbol? k)
        (def sname (string k))
        (unless (or (string/has-prefix? "_" sname) (get seen sname))
          (put seen sname true)
          (def meta (if (table? v) v @{}))
          (def val (get meta :value))
          (def kind
            (cond
              (cfunction? val) "cfun"
              (function? val) "fn"
              (get meta :macro) "macro"
              "var"))
          (def doc-str (or (get meta :doc) ""))
          (array/push out {:sym sname :kind kind :doc (if (string? doc-str) doc-str "")}))))
    (set cur (table/getproto cur))))

(defn repl/complete
  "Return Corfu-ready completion candidates [{:sym :kind :doc}] matching `prefix`."
  [prefix]
  (def pfx (or prefix ""))
  (def lo-pfx (string/ascii-lower pfx))
  (def seen @{})
  (def raw @[])

  # Collect runtime + root bindings
  (walk-env-symbols (or repl/root-env (curenv)) seen raw)

  # Add registered M-x commands not already present
  (eachp [cname entry] commands/registry
    (unless (get seen cname)
      (put seen cname true)
      (array/push raw {:sym cname :kind "cmd" :doc (or (entry :desc) "")})))

  # Rank exact prefix matches ahead of substring matches
  (def prefix-hits @[])
  (def sub-hits @[])
  (each item raw
    (def s (item :sym))
    (def slo (string/ascii-lower s))
    (cond
      (or (empty? lo-pfx) (string/has-prefix? lo-pfx slo))
      (array/push prefix-hits item)
      (string/find lo-pfx slo)
      (array/push sub-hits item)))

  (sort prefix-hits (fn [a b] (< (a :sym) (b :sym))))
  (sort sub-hits (fn [a b] (< (a :sym) (b :sym))))
  (def combined @[;prefix-hits ;sub-hits])
  (if (> (length combined) 32)
    (array/slice combined 0 32)
    combined))
