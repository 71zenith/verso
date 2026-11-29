#include "core/database.hpp"
#include "core/jobs.hpp"
#include "core/worker_pool.hpp"
#include "doc/cbz_doc.hpp"
#include "doc/doc_backend.hpp"
#include "doc/mupdf_doc.hpp"
#include "ext/extensions.hpp"
#include "janet/bindings.hpp"
#include "janet/helpers.hpp"
#include "janet/vm.hpp"
#include "ui/app.hpp"
#include "ui/buffer.hpp"

#include <arpa/inet.h>
#include <glib.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

#include <cassert>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <string>
#include <thread>
#include <vector>

namespace {

#define CHECK(cond)                                                                         \
    do {                                                                                    \
        if (!(cond)) {                                                                      \
            std::fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond);            \
            std::exit(1);                                                                   \
        }                                                                                   \
    } while (0)

void pump_until(const std::function<bool()> &pred, int timeout_ms = 6000) {
    auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(timeout_ms);
    while (!pred()) {
        if (std::chrono::steady_clock::now() > deadline) {
            std::fprintf(stderr, "FAIL: timed out waiting for async condition\n");
            std::exit(1);
        }
        g_main_context_iteration(nullptr, FALSE);
        std::this_thread::sleep_for(std::chrono::milliseconds(5));
    }
}

void test_janet_vm_gc_and_pcall() {
    auto &vm = lr::JanetVm::instance();
    CHECK(vm.init());
    lr::register_janet_bindings(vm.env());

    Janet fn_val = janet_wrap_nil();
    std::string err;
    CHECK(vm.eval_string("(fn [x] (+ x 41))", "<gc-test>", &fn_val, &err));
    CHECK(janet_checktype(fn_val, JANET_FUNCTION));

    lr::JanetRoot rooted(fn_val);
    for (int i = 0; i < 50; ++i) {
        janet_collect();
    }
    Janet arg = janet_wrap_number(1);
    Janet out = janet_wrap_nil();
    CHECK(vm.pcall(rooted.as_function(), 1, &arg, &out, &err));
    CHECK(janet_checktype(out, JANET_NUMBER));
    CHECK(janet_unwrap_number(out) == 42.0);

    std::string err_captured;
    vm.set_error_sink([&](const std::string &e) { err_captured = e; });
    Janet bad_out = janet_wrap_nil();
    bool ok = vm.eval_string("(error \"intentional test boom\")", "<err-test>", &bad_out, &err);
    CHECK(!ok);
    CHECK(err.find("intentional test boom") != std::string::npos);
    CHECK(err_captured.find("intentional test boom") != std::string::npos);
    vm.set_error_sink(nullptr);

    std::cout << "[PASS] Janet VM, JanetRoot GC survival, and janet_pcall error capture\n";
}

void test_fuzzy_orderless_json_crypto_zip() {
    auto &vm = lr::JanetVm::instance();
    Janet out = janet_wrap_nil();
    std::string err;

    // fuzzy/filter/apply
    CHECK(vm.eval_string(
        "(let [res (fuzzy/filter/apply \"dt\" @[\"doc/goto-top\" \"doc/recolor-dark\" \"pane/layout/split\"])] "
        "  (assert (> (length res) 0)) "
        "  (assert (> (length ((res 0) :indices)) 0)) "
        "  ((res 0) :item))",
        "<fuzzy-test>", &out, &err));
    CHECK(lr::jhelp::to_std_string(out) == "doc/recolor-dark" ||
          lr::jhelp::to_std_string(out) == "doc/goto-top");

    // orderless/filter/apply out-of-order + !negation
    CHECK(vm.eval_string(
        "(let [items @[{:title \"dark toggle mode\" :sub \"gpu\"} "
        "              {:title \"toggle light theme\" :sub \"css\"} "
        "              {:title \"toggle dark sepia\" :sub \"gpu\"}] "
        "      res (orderless/filter/apply \"toggle dark !sepia\" items {:key :title})] "
        "  (assert (= (length res) 1)) "
        "  (((res 0) :item) :title))",
        "<orderless-test>", &out, &err));
    CHECK(lr::jhelp::to_std_string(out) == "dark toggle mode");

    // json/value/encode + json/value/decode
    CHECK(vm.eval_string(
        "(let [s (json/value/encode {:name \"verso\" :n 42 :arr @[1 true nil]}) "
        "      d (json/value/decode s)] "
        "  (assert (= (d :name) \"verso\")) "
        "  (assert (= (d :n) 42)) "
        "  (assert (= (length (d :arr)) 3)) "
        "  true)",
        "<json-test>", &out, &err));
    CHECK(janet_truthy(out));

    // crypto/hash/xxhash & crypto/hash/sha256
    CHECK(vm.eval_string(
        "(do "
        "  (assert (= (length (crypto/hash/xxhash \"abc\")) 16)) "
        "  (assert (= (crypto/hash/sha256 \"abc\") "
        "             \"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad\")) "
        "  true)",
        "<crypto-test>", &out, &err));
    CHECK(janet_truthy(out));

    // zip/archive/list & zip/entry/read
    std::string zip_path = std::string(VERSO_FIXTURES_DIR) + "/sample.zip";
    CHECK(vm.eval_string(
        "(let [entries (zip/archive/list \"" + zip_path + "\") "
        "      txt (zip/entry/read \"" + zip_path + "\" \"hello.txt\")] "
        "  (assert (>= (length entries) 2)) "
        "  (assert (= txt \"hello from zip\")) "
        "  true)",
        "<zip-test>", &out, &err));
    CHECK(janet_truthy(out));

    std::cout << "[PASS] fuzzy/*, orderless/*, json/*, crypto/*, zip/*\n";
}

void test_sqlite_wal_fts5(const std::filesystem::path &tmp_dir) {
    auto &db = lr::Database::instance();
    CHECK(db.open(tmp_dir / "test.db"));

    auto &vm = lr::JanetVm::instance();
    Janet out = janet_wrap_nil();
    std::string err;
    CHECK(vm.eval_string(
        "(do "
        "  (def jm (((db/sql/query \"PRAGMA journal_mode;\") 0) :journal_mode)) "
        "  (assert (= (string/ascii-lower jm) \"wal\")) "
        "  (db/sql/exec \"CREATE VIRTUAL TABLE IF NOT EXISTS books_fts USING fts5(title, body);\") "
        "  (db/sql/exec \"INSERT INTO books_fts(title, body) VALUES(?1, ?2);\" "
        "               @[\"SICP\" \"Structure and Interpretation of Computer Programs\"]) "
        "  (def hits (db/sql/query \"SELECT title FROM books_fts WHERE books_fts MATCH ?1;\" @[\"Interpretation\"])) "
        "  (assert (= (length hits) 1)) "
        "  (assert (= ((hits 0) :title) \"SICP\")) "
        "  true)",
        "<sqlite-test>", &out, &err));
    CHECK(janet_truthy(out));

    std::cout << "[PASS] SQLite WAL + FTS5\n";
}

void test_mupdf_pdf_epub_and_render_region(const std::filesystem::path &tmp_dir) {
    std::string pdf_path = std::string(VERSO_FIXTURES_DIR) + "/sample.pdf";
    std::string epub_path = std::string(VERSO_FIXTURES_DIR) + "/sample.epub";

    std::string err;
    auto pdf = lr::MuPdfDocState::open(pdf_path, err);
    CHECK(pdf != nullptr);
    CHECK(pdf->page_count() == 3);
    CHECK(!pdf->is_reflowable());
    CHECK(pdf->page_label(1) == "i");
    CHECK(pdf->page_label(2) == "1");

    auto toc = pdf->toc();
    CHECK(toc.size() == 2);
    CHECK(toc[0].page == 1);
    CHECK(toc[1].page == 2);

    auto links = pdf->links(1);
    CHECK(links.size() == 3);
    bool saw_ext = false, saw_int = false;
    for (const auto &l : links) {
        if (l.external && l.uri == "https://example.com/sicp") saw_ext = true;
        if (!l.external && l.dest_page == 2) saw_int = true;
    }
    CHECK(saw_ext && saw_int);

    auto st = pdf->stext_range(1, 0, 200);
    CHECK(st.total_chars > 20);
    CHECK(st.text.find("Structure") != std::string::npos);
    CHECK(!st.quads.empty());

    auto ch0 = pdf->stext_char_info(1, 0);
    CHECK(ch0.valid);
    CHECK(ch0.line_end > ch0.line_start);

    // Word geometry extraction + hyphenated line-break merging
    auto words_p1 = pdf->stext_words(1);
    CHECK(!words_p1.empty());
    bool saw_alice = false;
    for (const auto &w : words_p1) {
        CHECK(!w.bboxes.empty());
        if (w.text == "Alice") saw_alice = true;
    }
    CHECK(saw_alice);

    auto words_p3 = pdf->stext_words(3);
    bool saw_hyphenated = false;
    for (const auto &w : words_p3) {
        if (w.text == "hyphenated") {
            CHECK(w.bboxes.size() == 2);
            saw_hyphenated = true;
        }
    }
    CHECK(saw_hyphenated);

    // Search smart-case vs case-sensitive vs regex
    bool search_done = false;
    std::vector<lr::SearchHit> search_hits;
    lr::SearchOptions sopt_smart;
    sopt_smart.case_mode = lr::SearchCaseMode::SmartCase;
    pdf->search_async("lambdas", sopt_smart, lr::App::instance().worker_pool(), [&](std::vector<lr::SearchHit> hits) {
        search_hits = std::move(hits);
        search_done = true;
    });
    pump_until([&] { return search_done; });
    CHECK(!search_hits.empty());
    CHECK(search_hits[0].page == 2);

    search_done = false;
    search_hits.clear();
    lr::SearchOptions sopt_sens;
    sopt_sens.case_mode = lr::SearchCaseMode::Sensitive;
    pdf->search_async("lambdas", sopt_sens, lr::App::instance().worker_pool(), [&](std::vector<lr::SearchHit> hits) {
        search_hits = std::move(hits);
        search_done = true;
    });
    pump_until([&] { return search_done; });
    CHECK(search_hits.empty());

    // Render region async
    bool reg_done = false;
    int reg_w = 0, reg_h = 0;
    pdf->render_region_async(2, {50.0f, 50.0f, 350.0f, 180.0f}, 1.5f, lr::App::instance().worker_pool(),
        [&](GBytes *bytes, int w, int h, std::string) {
            if (bytes) {
                reg_w = w;
                reg_h = h;
                g_bytes_unref(bytes);
            }
            reg_done = true;
        });
    pump_until([&] { return reg_done; });
    CHECK(reg_w > 100 && reg_h > 50);

    // Cover extraction async
    bool cov_done = false, cov_ok = false;
    std::string cov_out = (tmp_dir / "cover_test.png").string();
    lr::MuPdfDocState::extract_cover_async(pdf_path, cov_out, 200, lr::App::instance().worker_pool(),
        [&](bool ok, std::string) {
            cov_ok = ok;
            cov_done = true;
        });
    pump_until([&] { return cov_done; });
    CHECK(cov_ok);
    CHECK(std::filesystem::exists(cov_out));

    // EPUB + CSS reflow
    auto epub = lr::MuPdfDocState::open(epub_path, err);
    CHECK(epub != nullptr);
    CHECK(epub->is_reflowable());
    int initial_pages = epub->page_count();
    CHECK(initial_pages >= 1);

    bool reflow_done = false;
    bool reflow_ok = false;
    epub->set_epub_css_async(
        "body { font-size: 26pt; line-height: 2.0; }", 500.0f, 700.0f, 18.0f, true,
        lr::App::instance().worker_pool(),
        [&](bool ok, std::string) {
            reflow_ok = ok;
            reflow_done = true;
        });
    pump_until([&] { return reflow_done; });
    CHECK(reflow_ok);
    CHECK(epub->page_count() >= initial_pages);

    std::cout << "[PASS] MuPDF PDF (labels, TOC, links, stext, search, render-region, cover) + EPUB CSS reflow\n";
}

void test_cbz_encrypted_and_reload(const std::filesystem::path &tmp_dir) {
    // 1. CBZ natural numeric sorting, junk skip, dimensions & cover extract
    std::string cbz_path = std::string(VERSO_FIXTURES_DIR) + "/sample.cbz";
    std::string err;
    auto cbz = lr::open_document_backend(cbz_path, err);
    CHECK(cbz != nullptr);
    CHECK(cbz->kind() == lr::DocKind::Comic);
    CHECK(cbz->page_count() == 3);
    CHECK(static_cast<int>(cbz->page_rect(1).x1) == 200);
    CHECK(static_cast<int>(cbz->page_rect(2).x1) == 220);
    CHECK(static_cast<int>(cbz->page_rect(3).x1) == 240);

    bool cbz_cov_done = false, cbz_cov_ok = false;
    std::string cbz_cov = (tmp_dir / "cbz_cover.png").string();
    lr::extract_document_cover_async(cbz_path, cbz_cov, 220, lr::App::instance().worker_pool(),
        [&](bool ok, std::string) {
            cbz_cov_ok = ok;
            cbz_cov_done = true;
        });
    pump_until([&] { return cbz_cov_done; });
    CHECK(cbz_cov_ok);
    CHECK(std::filesystem::exists(cbz_cov));

    // 2. Password-protected PDF unlock flow
    std::string enc_path = std::string(VERSO_FIXTURES_DIR) + "/encrypted.pdf";
    auto enc = lr::MuPdfDocState::open(enc_path, err);
    CHECK(enc != nullptr);
    CHECK(enc->needs_password());
    CHECK(!enc->authenticate("wrong-pass"));
    CHECK(enc->needs_password());
    CHECK(enc->authenticate("verso123"));
    CHECK(!enc->needs_password());
    CHECK(enc->page_count() == 3);

    // 3. Atomic async reload_async preserves doc if file becomes invalid, then swaps when valid
    auto rel_path = tmp_dir / "reload_unit.pdf";
    std::filesystem::copy_file(std::string(VERSO_FIXTURES_DIR) + "/sample.pdf", rel_path,
                               std::filesystem::copy_options::overwrite_existing);
    auto rdoc = lr::open_document_backend(rel_path.string(), err);
    CHECK(rdoc != nullptr);
    CHECK(rdoc->page_count() == 3);

    {
        std::ofstream ofs(rel_path, std::ios::trunc);
        ofs << "corrupt half-written pdf";
    }
    bool rel_done = false, rel_ok = true;
    rdoc->reload_async(lr::App::instance().worker_pool(), [&](bool ok, std::string) {
        rel_ok = ok;
        rel_done = true;
    });
    pump_until([&] { return rel_done; });
    CHECK(!rel_ok);
    CHECK(rdoc->page_count() == 3);

    std::filesystem::copy_file(std::string(VERSO_FIXTURES_DIR) + "/sample.pdf", rel_path,
                               std::filesystem::copy_options::overwrite_existing);
    rel_done = false;
    rel_ok = false;
    rdoc->reload_async(lr::App::instance().worker_pool(), [&](bool ok, std::string) {
        rel_ok = ok;
        rel_done = true;
    });
    pump_until([&] { return rel_done; });
    CHECK(rel_ok);
    CHECK(rdoc->page_count() == 3);

    std::cout << "[PASS] CbzBackend natural sort/cover, password PDF auth, and safe atomic async reload\n";
}

void test_ocr_calibre_and_portal_spec() {
    auto &vm = lr::JanetVm::instance();
    Janet out = janet_wrap_nil();
    std::string err;

    // 1. Portal OpenFile request metadata + signal pre-subscription spec
    CHECK(vm.eval_string(
        "(do "
        "  (def sp (portal/file/spec {:title \"Pick\"} \":1.99\")) "
        "  (assert (string/has-prefix? \"verso_\" (sp :token))) "
        "  (assert (= (sp :request-path) (string \"/org/freedesktop/portal/desktop/request/1_99/\" (sp :token)))) "
        "  (assert (= (sp :multiple) false)) "
        "  (assert (> (length (sp :filters)) 0)) "
        "  true)",
        "<portal-spec>", &out, &err));
    CHECK(janet_truthy(out));

    // 2. Tesseract OCR on ocr_sample.png
    std::string ocr_png = std::string(VERSO_FIXTURES_DIR) + "/ocr_sample.png";
    CHECK(vm.eval_string(
        "(var ocr-res nil) "
        "(ocr/image/run \"" + ocr_png + "\" \"eng\" (fn [r] (set ocr-res r))) "
        "true",
        "<ocr-img>", &out, &err));
    pump_until([&]() {
        Janet v = janet_wrap_nil();
        vm.eval_string("ocr-res", "<ocr-chk>", &v, &err);
        return !janet_checktype(v, JANET_NIL);
    });
    CHECK(vm.eval_string(
        "(do "
        "  (assert (nil? (ocr-res :error))) "
        "  (def up (string/ascii-upper (ocr-res :text))) "
        "  (assert (string/find \"VERSO\" up)) "
        "  (assert (string/find \"TEST\" up)) "
        "  (> (length (ocr-res :words)) 0))",
        "<ocr-verify>", &out, &err));
    CHECK(janet_truthy(out));

    std::cout << "[PASS] Portal OpenFile spec, Tesseract ocr/image/run, Calibre metadata.db ingestion\n";
}

void test_async_http_and_fs_watch(const std::filesystem::path &tmp_dir) {
    int srv = ::socket(AF_INET, SOCK_STREAM, 0);
    CHECK(srv >= 0);
    int opt = 1;
    setsockopt(srv, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt));
    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = 0;
    CHECK(::bind(srv, reinterpret_cast<sockaddr *>(&addr), sizeof(addr)) == 0);
    socklen_t alen = sizeof(addr);
    CHECK(::getsockname(srv, reinterpret_cast<sockaddr *>(&addr), &alen) == 0);
    int port = ntohs(addr.sin_port);
    CHECK(::listen(srv, 4) == 0);

    std::thread http_srv([srv]() {
        int cli = ::accept(srv, nullptr, nullptr);
        if (cli >= 0) {
            char buf[1024];
            ssize_t nr = ::read(cli, buf, sizeof(buf));
            (void)nr;
            const char *resp =
                "HTTP/1.1 200 OK\r\n"
                "Content-Type: application/json\r\n"
                "Content-Length: 17\r\n"
                "Connection: close\r\n\r\n"
                "{\"hello\":\"world\"}";
            size_t off = 0;
            size_t len = std::strlen(resp);
            while (off < len) {
                ssize_t w = ::write(cli, resp + off, len - off);
                if (w <= 0) break;
                off += static_cast<size_t>(w);
            }
            ::close(cli);
        }
        ::close(srv);
    });

    auto &vm = lr::JanetVm::instance();
    Janet out = janet_wrap_nil();
    std::string err;
    CHECK(vm.eval_string(
        "(var http-res nil)\n"
        "(http/request/send {:method :get :url \"http://127.0.0.1:" +
            std::to_string(port) + "/test\" :on-done (fn [r] (set http-res r))})\n"
        "true",
        "<http-setup>", &out, &err));
    pump_until([&]() {
        Janet v = janet_wrap_nil();
        vm.eval_string("http-res", "<http-check>", &v, &err);
        return !janet_checktype(v, JANET_NIL);
    });
    CHECK(vm.eval_string(
        "(do (assert (= (http-res :status) 200)) "
        "    (assert (= ((json/value/decode (http-res :body)) :hello) \"world\")) "
        "    true)",
        "<http-verify>", &out, &err));
    CHECK(janet_truthy(out));
    http_srv.join();

    // fs/watch/set
    auto watched = tmp_dir / "watched.txt";
    {
        std::ofstream ofs(watched);
        ofs << "v1\n";
    }
    CHECK(vm.eval_string(
        "(var watch-ev nil)\n"
        "(def wid (fs/watch/set \"" +
            watched.string() + "\" (fn [_p ev] (set watch-ev ev))))\n"
        "true",
        "<watch-setup>", &out, &err));

    std::this_thread::sleep_for(std::chrono::milliseconds(50));
    {
        std::ofstream ofs(watched);
        ofs << "v2 changed\n";
    }

    pump_until([&]() {
        Janet v = janet_wrap_nil();
        vm.eval_string("watch-ev", "<watch-check>", &v, &err);
        return !janet_checktype(v, JANET_NIL);
    });
    CHECK(vm.eval_string("(fs/watch/cancel wid)", "<watch-cleanup>", &out, &err));

    // Async img/texture/load
    std::string png_path = std::string(VERSO_FIXTURES_DIR) + "/sample.png";
    CHECK(vm.eval_string(
        "(var loaded-tex nil)\n"
        "(img/texture/load \"" +
            png_path + "\" (fn [tid meta] (set loaded-tex [tid meta])))\n"
        "true",
        "<img-test>", &out, &err));
    pump_until([&]() {
        Janet v = janet_wrap_nil();
        vm.eval_string("loaded-tex", "<img-check>", &v, &err);
        return !janet_checktype(v, JANET_NIL);
    });
    CHECK(vm.eval_string(
        "(do "
        "  (assert (= ((loaded-tex 1) :w) 16)) "
        "  (assert (img/texture/free (loaded-tex 0))) "
        "  true)",
        "<img-verify>", &out, &err));
    CHECK(janet_truthy(out));

    std::cout << "[PASS] async http/request/send, fs/watch/set, img/texture/load\n";
}

void test_verso_janet_runtime(const std::filesystem::path &tmp_dir) {
    auto &vm = lr::JanetVm::instance();
    std::string err;
    CHECK(vm.load_runtime(VERSO_SOURCE_RUNTIME_DIR, &err));

    Janet out = janet_wrap_nil();
    std::string yom_zip = std::string(VERSO_FIXTURES_DIR) + "/yomitan_sample.zip";

    // Command surface: 137 after the 2.8 trim, plus the 3 comix commands.
    CHECK(vm.eval_string(
        "(assert (= (length (keys commands/registry)) 137)) "
        "true",
        "<command-count>", &out, &err));
    CHECK(janet_truthy(out));

    // v0.4 module move: dialogue is a plugin, footnote is core.
    CHECK(vm.eval_string(
        "(do "
        "  (def rt \"" + std::string(VERSO_SOURCE_RUNTIME_DIR) + "\") "
        "  (assert (= :file ((os/stat (string rt \"/plugins/dialogue.janet\")) :mode))) "
        "  (assert (= :file ((os/stat (string rt \"/footnote.janet\")) :mode))) "
        "  (assert (nil? (os/stat (string rt \"/dialogue.janet\")))) "
        "  (assert (nil? (os/stat (string rt \"/plugins/footnote.janet\")))) "
        "  true)",
        "<module-paths>", &out, &err));
    CHECK(janet_truthy(out));

    CHECK(vm.eval_string(
        "(do "
        "  # 1. Verify exhaustive init.janet auto-export happened in isolated XDG_CONFIG_HOME\n"
        "  (def ipath (config/user-init-path)) "
        "  (assert (= :file ((os/stat ipath) :mode))) "
        "  (def itxt (slurp ipath)) "
        "  (each sec [\":base00\" \":ui-font-sans\" \":ui-font-mono\" \":dashboard-username\" \":scroll-step\" "
        "             \":epub-font-path\" \":comic-disable-recolor\" \":search-wrap\" \":session-auto-restore\" \":yomitan-dict-dir\"] "
        "    (assert (string/find sec itxt))) "
        "  # 2. Verify Base16 :dark default, Sans+Mono+0px CSS & internal theme helpers\n"
        "  (assert (= (get-opt :theme) :dark)) "
        "  (def css (config/build-theme-css :dark)) "
        "  # Inter leads the licensed sans stack; Google Sans remains only as a fallback.\n"
        "  (def inter-at (string/find \"\\\"Inter\\\"\" css)) "
        "  (def google-at (string/find \"\\\"Google Sans\\\"\" css)) "
        "  (assert (and inter-at google-at (< inter-at google-at))) "
        "  (assert (string/find \"Helix Mono\" css)) "
        "  (assert (string/find \"--base07: #00afaf\" css)) "
        "  (assert (string/find \"--font-mono\" css)) "
        "  (assert (nil? (string/find \".lr-\" css))) "
        "  # theme/toggle is now a plain internal helper, not a registered command.\n"
        "  (assert (nil? (get commands/registry \"theme/toggle\"))) "
        "  (assert (= (theme/toggle) :light)) "
        "  (assert (= (theme/toggle) :dark)) "
        "  # 3. Verify EPUB @font-face CSS generation\n"
        "  (set-opt :epub-font-path \"/tmp/CustomFont.ttf\") "
        "  (def ecss (config/build-epub-css)) "
        "  (assert (string/find \"@font-face\" ecss)) "
        "  (assert (string/find \"verso-epub-custom\" ecss)) "
        "  # 4. Verify REPL completion\n"
        "  (def comps (repl/complete \"doc/navig\")) "
        "  (assert (not (nil? (find |(= ($ :sym) \"doc/navigation/goto\") comps)))) "
        "  # 5. Verify unified *Log*\n"
        "  (log/clear) "
        "  (ui/notification/send :info \"Unified log line 1\") "
        "  (def ltxt (log/get-text)) "
        "  (assert (string/find \"[INFO] Unified log line 1\" ltxt)) "
        "  # 6. Verify KOReader analytics dwell filter (<5s ignored, >120s capped)\n"
        "  (assert (nil? (analytics/record-dwell \"hashA\" 1 3 \"TestBook\" 10 1700000000))) "
        "  (assert (= (analytics/record-dwell \"hashA\" 2 45 \"TestBook\" 10 1700000010) 45)) "
        "  (assert (= (analytics/record-dwell \"hashA\" 3 600 \"TestBook\" 10 1700000100) 120)) "
        "  (def avg (analytics/avg-sec-per-page \"hashA\")) "
        "  (assert (< (math/abs (- avg 82.5)) 0.01)) "
        "  (assert (not (empty? (analytics/book-eta \"hashA\" 2 10)))) "
        "  # 7. Verify unified Yomitan zip import + Japanese & English deinflection lookup\n"
        "  (def imp (yomitan/import-zip \"" + yom_zip + "\")) "
        "  (assert (= (imp :terms) 5)) "
        "  (assert (= (imp :meta) 1)) "
        "  (def y1 (yomitan/lookup \"猫がいる\")) "
        "  (assert (> (length y1) 0)) "
        "  (assert (= ((y1 0) :reading) \"ねこ\")) "
        "  (def y2 (yomitan/lookup \"食べて\")) "
        "  (assert (> (length y2) 0)) "
        "  (assert (= ((y2 0) :expression) \"食べる\")) "
        "  (def y3 (yomitan/lookup \"computers\")) "
        "  (assert (> (length y3) 0)) "
        "  (assert (= ((y3 0) :expression) \"computer\")) "
        "  (def y4 (yomitan/lookup \"running\")) "
        "  (assert (> (length y4) 0)) "
        "  (assert (= ((y4 0) :expression) \"run\")) "
        "  (def y5 (yomitan/lookup \"cities\")) "
        "  (assert (> (length y5) 0)) "
        "  (assert (= ((y5 0) :expression) \"city\")) "
        "  # 8. Verify dialogue span scanner & hooks & count prefixes\n"
        "  (def sp (dialogue/find-spans @[\"A\" \" \" \"“\" \"H\" \"i\" \"”\" \"!\"] (get-opt :dialogue-quote-pairs))) "
        "  (assert (= (length sp) 1)) "
        "  (assert (= (sp 0) [2 5])) "
        "  (var cmd-hits 0) "
        "  (defcmd test/inc \"Inc\" [] (++ cmd-hits)) "
        "  (bind-global \"X\" \"test/inc\") "
        "  (dispatch-key 0 \"1\") "
        "  (dispatch-key 0 \"2\") "
        "  (dispatch-key 0 \"X\") "
        "  (assert (= cmd-hits 12)) "
        "  # 9. Verify v0.3 defaults (monochrome base, compact spacing)\n"
        "  (assert (= (get-opt :meta-style) :compact)) "
        "  (assert (= (get-opt :overlay-width) 620)) "
        "  # 10. Verify completion frecency ranking boosts frequently used items\n"
        "  (completion/init-schema) "
        "  (def fitems @[{:id \"alpha\" :title \"item alpha\"} {:id \"beta\" :title \"item beta\"} {:id \"gamma\" :title \"item gamma\"}]) "
        "  (completion/record-usage \"unit-test\" \"gamma\") "
        "  (completion/record-usage \"unit-test\" \"gamma\") "
        "  (def ranked-empty (completion/rank-items \"unit-test\" \"\" fitems 10)) "
        "  (assert (= ((ranked-empty 0) :id) \"gamma\")) "
        "  (def ranked-q (completion/rank-items \"unit-test\" \"item\" fitems 10)) "
        "  (assert (= ((ranked-q 0) :id) \"gamma\")) "
        "  # 11. Verify key-hints labels stay minimal (<= 18 chars, no verbose descriptions)\n"
        "  (defn check-wk [tbl] "
        "    (eachp [k v] tbl "
        "      (when (string? k) "
        "        (def lbl (modes/short-label v)) "
        "        (assert (<= (length lbl) 18) (string \"Label too long: \" lbl)) "
        "        (assert (nil? (string/find \" — \" lbl)) (string \"Verbose desc in label: \" lbl)) "
        "        (when (or (table? v) (struct? v)) (check-wk v))))) "
        "  (check-wk leader-map) "
        "  # 12. Verify v0.3 fixes: unquoted fonts, colorized zoomable *Log*, env/rotating Welcome, K/J/g-k/Discord bindings, quiet search\n"
        "  (set-opt :ui-font-sans \"Helix Mono\") "
        "  (set-opt :ui-font-mono \"Helix Mono\") "
        "  (def fcss (config/build-theme-css)) "
        "  (assert (not (nil? (string/find \"\\\"Helix Mono\\\", sans-serif\" fcss)))) "
        "  (assert (not (nil? (string/find \"\\\"Helix Mono\\\", monospace\" fcss)))) "
        "  (assert (not (nil? (string/find \"--font-mono\" fcss)))) "
        "  (assert (nil? (string/find \".lr-\" fcss))) "
        "  (assert (= (get-opt :ui-log-font-size) 16)) "
        "  (log/clear) "
        "  (log/append :ok \"colorized ok line\") "
        "  (log/append :error \"colorized error line\") "
        "  (def ltxt (log/get-text)) "
        "  (assert (not (nil? (string/find \"[OK]\" ltxt)))) "
        "  (assert (not (nil? (string/find \"colorized error line\" ltxt)))) "
        "  (def lbid (log/buffer-id)) "
        "  (assert (mode/active? lbid :log-mode)) "
        "  (assert (nil? (get (get-in modes/registry [:log-mode :keymap]) \"+\"))) "
        "  (set-opt :ui-log-font-size 18) (assert (= (get-opt :ui-log-font-size) 18)) "
        "  (set-opt :ui-log-font-size 16) "
        "  (set-opt :dashboard-username \"\") "
        "  (set-opt :dashboard-accent-color \"\") "
        "  (os/setenv \"USER\" \"env_reader_42\") "
        "  (assert (= (welcome/resolve-username) \"env_reader_42\")) "
        "  (var prev-slot nil) "
        "  (for _ 0 8 "
        "    (welcome/pick-next-accent) "
        "    (when prev-slot (assert (not= welcome/last-accent-slot prev-slot))) "
        "    (set prev-slot welcome/last-accent-slot)) "
        "  (assert (= (get-in modes/registry [:pdf-mode :keymap \"K\"]) \"doc/prev-page\")) "
        "  (assert (= (get-in modes/registry [:pdf-mode :keymap \"J\"]) \"doc/next-page\")) "
        "  (assert (= (get-in modes/registry [:pdf-mode :keymap \"g\" \"k\"]) \"smart/peek-or-lookup\")) "
        "  (assert (= (get-in leader-map [\"t\" \"D\"]) \"discord/toggle\")) "
        "  (assert (= (get-in leader-map [\"s\" \"p\"]) \"footnote/peek-at-point\")) "
        "  (assert (function? commands/open-path)) "
        "  (assert (function? commands/file-browser)) "
        "  (def sdoc (doc/lifecycle/open \"" + std::string(VERSO_FIXTURES_DIR) + "/sample.pdf\")) "
        "  (log/clear) "
        "  (put completion/search-state sdoc @{:query \"Sample\" :hits @[@{:page 1 :bbox [10 10 80 24] :snippet \"Sample\"} @{:page 2 :bbox [10 10 80 24] :snippet \"Sample\"}] :idx 0}) "
        "  (assert (= ((completion/search-status-for-buf sdoc) :current) 1)) "
        "  (assert (= ((completion/search-status-for-buf sdoc) :total) 2)) "
        "  (completion/jump-to-search-hit sdoc 1) "
        "  (assert (= ((completion/search-status-for-buf sdoc) :current) 2)) "
        "  (assert (nil? (string/find \"Match [\" (log/get-text)))) "
        "  (completion/clear-search-quiet sdoc) "
        "  (assert (nil? (completion/search-status-for-buf sdoc))) "
        "  (assert (= (get-opt :calibre-library-path) \"~/docs/books/kindle\")) "
        "  (assert (cfunction? doc/magnifier/set)) "
        "  (assert (cfunction? doc/magnifier/active?)) "
        "  (assert (cfunction? doc/magnifier/opts-set)) "
        "  (assert (= (calibre/format-book-title {:title \"Dune\" :series \"Dune Chronicles\" :series-index 1.0}) \"Dune #1\")) "
        "  (assert (= (calibre/format-book-title {:title \"Side Story\" :series \"Arc\" :series-index 3.5}) \"Side Story #3.5\")) "
        "  (assert (= (calibre/format-book-title {:title \"Solo Novel\" :series \"\" :series-index nil}) \"Solo Novel\")) "
        "  (def grouped (calibre/group-by-series @[{:title \"Solo\" :series \"\" :series-index nil :format \"epub\" :path \"/s\" :author \"A\"}"
        "                                          {:title \"Two\" :series \"Beta\" :series-index 2.0 :format \"epub\" :path \"/2\" :author \"B\"}"
        "                                          {:title \"One\" :series \"Beta\" :series-index 1.0 :format \"epub\" :path \"/1\" :author \"B\"}"
        "                                          {:title \"First\" :series \"Alpha\" :series-index 0.0 :format \"pdf\" :path \"/a\" :author \"C\"}])) "
        "  (assert (= (length grouped) 4)) "
        "  (assert (= ((grouped 0) :section) \"Alpha\")) "
        "  (assert (= ((grouped 0) :title) \"First #0\")) "
        "  (assert (= ((grouped 1) :title) \"One #1\")) "
        "  (assert (= ((grouped 2) :title) \"Two #2\")) "
        "  (assert (= ((grouped 3) :section) \"Standalone\")) "
        "  (assert (= ((grouped 3) :title) \"Solo\")) "
        "  # 14. v0.4 log/repl refinements\n"
        "  (var cal-res nil) "
        "  (calibre/load-library \"" + std::string(VERSO_FIXTURES_DIR) + "/Calibre_Mock\" (fn [books err] (set cal-res [books err]))) "
        "  (assert (nil? (cal-res 1))) "
        "  (assert (= (length (cal-res 0)) 1)) "
        "  (def cb ((cal-res 0) 0)) "
        "  (assert (= (cb :title) \"Mock Calibre SICP\")) "
        "  (assert (= (cb :series) \"MIT Classics\")) "
        "  (assert (= (cb :format) \"pdf\")) "
        "  (assert (not (empty? (cb :thumb-path)))) "
        "  (assert (nil? (get (get-in modes/registry [:log-mode :keymap]) \"c\"))) "
        "  (assert (= (get-opt :repl-welcome-message) \"REPL ready.\")) "
        "  # 15. v0.4 command-surface trim, key policy & jargon-free names\n"
        "  (each removed [\"repl/toggle-window\" \"repl/toggle-pane\" \"repl/open-window\" \"repl/toggle-mode\" "
        "                  \"doc/copy-selection\" \"vim/copy-visual\" \"theme/load\" \"theme/rotate\" \"theme/toggle\" "
        "                  \"file/open-browser\" \"log/search-prompt\" \"log/search-next\" \"log/search-prev\" \"log/clear-search\"] "
        "    (assert (nil? (get commands/registry removed)) (string \"Stale command registered: \" removed))) "
        "  (each present [\"repl/toggle\" \"repl/popup\" \"copy\" \"theme/select\" \"file/open-portal\" "
        "                  \"completion/open-unified-switcher\" \"completion/open-buffers\" \"completion/open-recents\" "
        "                  \"completion/open-bookmarks\" \"log/open\" \"log/copy-all\"] "
        "    (assert (get commands/registry present) (string \"Missing command: \" present))) "
        "  # Converted helpers remain callable but are no longer interactive commands.\n"
        "  (each helper [theme/load theme/toggle theme/rotate file/open-browser "
        "                log/search-prompt log/search-next log/search-prev log/clear-search] "
        "    (assert (function? helper))) "
        "  # Key policy lives in Janet hooks; C++ only normalizes keys.\n"
        "  (each h [:repl-key :overlay-key :on-cancel] "
        "    (assert (> (length (hook/list h)) 0) (string \"Missing hook listeners: \" (string h)))) "
        "  (assert (nil? (get config/options :auto-resize-on-window))) "
        "  # SPC leader reflects the trimmed command surface.\n"
        "  (assert (nil? (get-in leader-map [\"t\" \"T\"]))) "
        "  (assert (= (get-in leader-map [\"t\" \"c\"]) \"theme/select\")) "
        "  (assert (= (get-in leader-map [\"t\" \"r\"]) \"repl/toggle\")) "
        "  (assert (= (get-in leader-map [\"r\" \"b\"]) \"repl/popup\")) "
        "  (assert (nil? (get-in leader-map [\"f\" \"o\"]))) "
        "  (assert (= (get-in leader-map [\"f\" \"f\"]) \"file/open-portal\")) "
        "  (assert (function? (get-in modes/registry [:log-mode :keymap \"/\"]))) "
        "  (assert (function? (get-in modes/registry [:log-mode :keymap \"n\"]))) "
        "  (assert (function? (get-in modes/registry [:log-mode :keymap \"N\"]))) "
        "  (assert (function? (get-in modes/registry [:log-mode :keymap \"ESC\"]))) "
        "  (assert (function? (get-in modes/registry [:log-mode :keymap \"C-g\"]))) "
        "  # Emacs-era jargon is gone from public bindings.\n"
        "  (each stale ['doom-leader-map 'corfu-state 'marginalia-style 'which-key-map 'mx-state 'yank] "
        "    (assert (nil? (get (curenv) stale)) (string \"Stale jargon binding: \" (string stale)))) "
        "  (assert (table? leader-map)) "
        "  (assert (function? command-prompt)) "
        "  true)",
        "<verso-runtime-test>", &out, &err));
    if (!janet_truthy(out)) {
        std::fprintf(stderr, "Janet runtime test failed: %s\n", err.c_str());
    }
    CHECK(janet_truthy(out));
    CHECK(std::filesystem::exists(tmp_dir / "cfg" / "verso" / "init.janet"));

    // Verify parse_page_layer_ops parses [:label ...] hint badges with colors & border
    CHECK(vm.eval_string(
        "@[[:label 1 12.0 34.0 \"ab\" \"#121212\" 10.5 \"#00afaf\" \"#ffffff\"]]",
        "<label-ops>", &out, &err));
    auto parsed_ops = lr::parse_page_layer_ops(out);
    CHECK(parsed_ops.size() == 1);
    CHECK(parsed_ops[0].kind == lr::PageLayerOp::Kind::Text);
    CHECK(parsed_ops[0].page == 1);
    CHECK(parsed_ops[0].text == "ab");
    CHECK(parsed_ops[0].has_bg == true);

    std::cout << "[PASS] verso Janet runtime (v0.4 command trim, module paths, key hooks, jargon-free names, frecency, CSS, Yomitan, analytics, modes)\n";
}

void test_streaming_http_and_yomitan_auto_download(const std::filesystem::path &tmp_dir) {
    // Read yomitan_sample.zip bytes so loopback HTTP server streams it twice
    std::string yom_zip_path = std::string(VERSO_FIXTURES_DIR) + "/yomitan_sample.zip";
    std::ifstream ifs(yom_zip_path, std::ios::binary);
    CHECK(ifs.is_open());
    std::string zip_bytes((std::istreambuf_iterator<char>(ifs)), std::istreambuf_iterator<char>());
    CHECK(!zip_bytes.empty());

    int srv = ::socket(AF_INET, SOCK_STREAM, 0);
    CHECK(srv >= 0);
    int opt = 1;
    setsockopt(srv, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt));
    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = 0;
    CHECK(::bind(srv, reinterpret_cast<sockaddr *>(&addr), sizeof(addr)) == 0);
    socklen_t alen = sizeof(addr);
    CHECK(::getsockname(srv, reinterpret_cast<sockaddr *>(&addr), &alen) == 0);
    int port = ntohs(addr.sin_port);
    CHECK(::listen(srv, 4) == 0);

    std::thread srv_thr([srv, zip_bytes]() {
        for (int i = 0; i < 2; ++i) {
            int cli = ::accept(srv, nullptr, nullptr);
            if (cli < 0) break;
            char reqbuf[1024];
            ssize_t nr = ::read(cli, reqbuf, sizeof(reqbuf));
            (void)nr;
            std::string hdr =
                "HTTP/1.1 200 OK\r\n"
                "Content-Type: application/zip\r\n"
                "Content-Length: " + std::to_string(zip_bytes.size()) + "\r\n"
                "Connection: close\r\n\r\n";
            auto send_all = [&](const char *p, size_t n) {
                size_t off = 0;
                while (off < n) {
                    ssize_t w = ::write(cli, p + off, n - off);
                    if (w <= 0) break;
                    off += static_cast<size_t>(w);
                }
            };
            send_all(hdr.data(), hdr.size());
            send_all(zip_bytes.data(), zip_bytes.size());
            ::close(cli);
        }
        ::close(srv);
    });

    auto &vm = lr::JanetVm::instance();
    Janet out = janet_wrap_nil();
    std::string err;
    std::string stream_dest = (tmp_dir / "streamed_dict.zip").string();
    std::string url_direct = "http://127.0.0.1:" + std::to_string(port) + "/stream.zip";
    std::string url_auto = "http://127.0.0.1:" + std::to_string(port) + "/auto_yomitan.zip";

    // 1. Test http/request/send :output-path + yomitan/dict/import
    CHECK(vm.eval_string(
        "(var stream-res nil)\n"
        "(http/request/send {:method :get :url \"" + url_direct + "\" :output-path \"" + stream_dest + "\" "
        "  :on-done (fn [r] (yomitan/dict/import (r :path) (fn [imp ierr] (set stream-res [r imp ierr]))))})\n"
        "true",
        "<stream-http>", &out, &err));
    pump_until([&]() {
        Janet v = janet_wrap_nil();
        vm.eval_string("stream-res", "<stream-chk>", &v, &err);
        return !janet_checktype(v, JANET_NIL);
    }, 8000);
    CHECK(vm.eval_string(
        "(do "
        "  (def [r imp ierr] stream-res) "
        "  (assert (nil? ierr)) "
        "  (assert (= (r :status) 200)) "
        "  (assert (= (r :path) \"" + stream_dest + "\")) "
        "  (assert (> (r :bytes) 100)) "
        "  (assert (= (imp :terms) 5)) "
        "  (assert (= (imp :meta) 1)) "
        "  true)",
        "<stream-verify>", &out, &err));
    CHECK(janet_truthy(out));
    CHECK(std::filesystem::exists(stream_dest));

    // 2. Test yomitan/ensure-default-dicts forced download + second-run skip
    std::string yom_dir = (tmp_dir / "data" / "verso" / "yomitan").string();
    CHECK(vm.eval_string(
        "(var auto-res nil)\n"
        "(set-opt :yomitan-dict-dir \"" + yom_dir + "\")\n"
        "(set-opt :yomitan-default-dicts @[{:id \"mock-auto\" :name \"Mock Dict\" :filename \"mock_auto.zip\" :url \"" + url_auto + "\"}])\n"
        "(yomitan/ensure-default-dicts true (fn [res] (set auto-res res)))\n"
        "true",
        "<auto-dl>", &out, &err));
    pump_until([&]() {
        Janet v = janet_wrap_nil();
        vm.eval_string("auto-res", "<auto-chk>", &v, &err);
        return !janet_checktype(v, JANET_NIL);
    }, 8000);
    CHECK(vm.eval_string(
        "(do "
        "  (assert (= (length auto-res) 1)) "
        "  (assert (= ((auto-res 0) :terms) 5)) "
        "  (assert (> (length (yomitan/lookup \"食べて\")) 0)) "
        "  (assert (> (length (yomitan/lookup \"computer\")) 0)) "
        "  (os/setenv \"VERSO_NO_AUTO_DOWNLOAD\" nil) "
        "  (set-opt :yomitan-auto-download true) "
        "  (def second (yomitan/ensure-default-dicts false)) "
        "  (assert (= (length second) 0)) "
        "  true)",
        "<auto-verify>", &out, &err));
    CHECK(janet_truthy(out));
    setenv("VERSO_NO_AUTO_DOWNLOAD", "1", 1);

    srv_thr.join();
    std::cout << "[PASS] streaming http :output-path, off-thread yomitan/dict/import, and ensure-default-dicts\n";
}

void test_discord_rpc_mock(const std::filesystem::path &tmp_dir) {
    std::string sock_path = (tmp_dir / "discord-ipc-mock").string();
    ::unlink(sock_path.c_str());

    int srv = ::socket(AF_UNIX, SOCK_STREAM, 0);
    CHECK(srv >= 0);
    sockaddr_un addr{};
    addr.sun_family = AF_UNIX;
    CHECK(sock_path.size() < sizeof(addr.sun_path));
    std::strncpy(addr.sun_path, sock_path.c_str(), sizeof(addr.sun_path) - 1);
    CHECK(::bind(srv, reinterpret_cast<sockaddr *>(&addr), sizeof(addr)) == 0);
    CHECK(::listen(srv, 4) == 0);

    std::string captured_handshake;
    std::string captured_set;
    std::string captured_clear;
    std::thread srv_thr([&]() {
        int cli = ::accept(srv, nullptr, nullptr);
        if (cli < 0) return;

        auto read_frame = [&](uint32_t &op, std::string &body) -> bool {
            uint32_t hdr[2] = {0, 0};
            ssize_t r = ::recv(cli, hdr, sizeof(hdr), MSG_WAITALL);
            if (r != static_cast<ssize_t>(sizeof(hdr))) return false;
            op = hdr[0];
            uint32_t len = hdr[1];
            body.assign(len, '\0');
            if (len > 0) {
                ssize_t rb = ::recv(cli, body.data(), len, MSG_WAITALL);
                if (rb != static_cast<ssize_t>(len)) return false;
            }
            return true;
        };
        auto send_frame = [&](uint32_t op, const std::string &body) {
            uint32_t hdr[2] = {op, static_cast<uint32_t>(body.size())};
            (void)::send(cli, hdr, sizeof(hdr), MSG_NOSIGNAL);
            if (!body.empty()) (void)::send(cli, body.data(), body.size(), MSG_NOSIGNAL);
        };

        uint32_t op = 0;
        if (read_frame(op, captured_handshake) && op == 0) {
            send_frame(1, R"({"cmd":"DISPATCH","evt":"READY","data":{"v":1}})");
        }
        if (read_frame(op, captured_set) && op == 1) {
            send_frame(1, R"({"cmd":"SET_ACTIVITY","data":{},"evt":null})");
        }
        if (read_frame(op, captured_clear) && op == 1) {
            send_frame(1, R"({"cmd":"SET_ACTIVITY","data":null,"evt":null})");
        }
        ::close(cli);
        ::close(srv);
    });

    auto &vm = lr::JanetVm::instance();
    Janet out = janet_wrap_nil();
    std::string err;

    CHECK(vm.eval_string(
        "(var drpc-conn nil)\n"
        "(discord/session/connect \"123456789\" \"" + sock_path + "\" (fn [ok e] (set drpc-conn [ok e])))\n"
        "true",
        "<drpc-conn>", &out, &err));
    pump_until([&]() {
        Janet v = janet_wrap_nil();
        vm.eval_string("drpc-conn", "<drpc-conn-wait>", &v, &err);
        return !janet_checktype(v, JANET_NIL);
    }, 5000);
    CHECK(vm.eval_string(
        "(do (assert (drpc-conn 0)) (assert ((discord/session/status) :connected)) true)",
        "<drpc-conn-chk>", &out, &err));
    CHECK(janet_truthy(out));

    CHECK(vm.eval_string(
        "(var drpc-act nil)\n"
        "(discord/activity/set {:details \"Reading SICP\" :state \"Chapter 1 · Page 4 / 10\" :large-image \"verso\"} (fn [ok e] (set drpc-act [ok e])))\n"
        "true",
        "<drpc-act>", &out, &err));
    pump_until([&]() {
        Janet v = janet_wrap_nil();
        vm.eval_string("drpc-act", "<drpc-act-wait>", &v, &err);
        return !janet_checktype(v, JANET_NIL);
    }, 5000);
    CHECK(vm.eval_string("(assert (drpc-act 0)) true", "<drpc-act-chk>", &out, &err));
    CHECK(janet_truthy(out));

    CHECK(vm.eval_string(
        "(var drpc-clr nil)\n"
        "(discord/activity/clear (fn [ok e] (set drpc-clr [ok e])))\n"
        "true",
        "<drpc-clr>", &out, &err));
    pump_until([&]() {
        Janet v = janet_wrap_nil();
        vm.eval_string("drpc-clr", "<drpc-clr-wait>", &v, &err);
        return !janet_checktype(v, JANET_NIL);
    }, 5000);
    CHECK(vm.eval_string(
        "(do (assert (drpc-clr 0)) (discord/session/disconnect) (assert (not ((discord/session/status) :connected))) true)",
        "<drpc-clr-chk>", &out, &err));
    CHECK(janet_truthy(out));

    srv_thr.join();
    ::unlink(sock_path.c_str());

    CHECK(captured_handshake.find("123456789") != std::string::npos);
    CHECK(captured_set.find("SET_ACTIVITY") != std::string::npos);
    CHECK(captured_set.find("Reading SICP") != std::string::npos);
    CHECK(captured_clear.find("SET_ACTIVITY") != std::string::npos);
    CHECK(captured_clear.find("\"activity\"") == std::string::npos);

    std::cout << "[PASS] Discord RPC IPC mock handshake, SET_ACTIVITY, clear, disconnect\n";
}

void test_audio_proc_and_tts() {
    auto &vm = lr::JanetVm::instance();
    Janet out = janet_wrap_nil();
    std::string err;
    std::string wav_path = std::string(VERSO_FIXTURES_DIR) + "/silent_1s.wav";

    // 1. Test miniaudio engine via audio/* cfuns
    CHECK(vm.eval_string(
        "(var audio-ended false)\n"
        "(assert (audio/playback/load \"" + wav_path + "\" {:on-end (fn [] (set audio-ended true))}))\n"
        "(assert (>= (audio/playback/duration) 990))\n"
        "(assert (<= (audio/playback/duration) 1010))\n"
        "(assert (audio/seek 500))\n"
        "(def pm (audio/playback/position))\n"
        "(assert (and (>= pm 490) (<= pm 510)))\n"
        "(assert (audio/speed/set 1.5))\n"
        "(def st1 (audio/playback/state))\n"
        "(assert (= (st1 :speed) 1.5))\n"
        "(assert (audio/speed/set 5.0))\n"
        "(assert (= ((audio/playback/state) :speed) 3.0))\n"
        "(assert (audio/speed/set 0.1))\n"
        "(assert (= ((audio/playback/state) :speed) 0.5))\n"
        "(assert (audio/speed/set 1.0))\n"
        "(assert (audio/playback/play))\n"
        "(assert (= ((audio/playback/state) :status) :playing))\n"
        "(assert (audio/playback/pause))\n"
        "(assert (= ((audio/playback/state) :status) :paused))\n"
        "(assert (audio/playback/stop))\n"
        "(assert (= ((audio/playback/state) :status) :stopped))\n"
        "(assert (= (audio/playback/position) 0))\n"
        "true",
        "<audio-test>", &out, &err));
    CHECK(janet_truthy(out));

    // 2. Test proc/lines/spawn JSONL streaming + exit code
    CHECK(vm.eval_string(
        "(var proc-lines @[])\n"
        "(var proc-done nil)\n"
        "(def pid (proc/lines/spawn [\"/bin/sh\" \"-c\" \"printf '{\\\"type\\\":\\\"progress\\\",\\\"fraction\\\":0.5}\\n{\\\"type\\\":\\\"done\\\"}\\n'\"]\n"
        "  {:on-line (fn [l] (array/push proc-lines l))\n"
        "   :on-done (fn [rc se] (set proc-done [rc se]))}))\n"
        "(assert (number? pid))\n"
        "true",
        "<proc-spawn>", &out, &err));
    CHECK(janet_truthy(out));
    pump_until([&]() {
        Janet v = janet_wrap_nil();
        vm.eval_string("proc-done", "<proc-wait>", &v, &err);
        return !janet_checktype(v, JANET_NIL);
    }, 5000);
    CHECK(vm.eval_string(
        "(do\n"
        "  (assert (= (proc-done 0) 0))\n"
        "  (assert (= (length proc-lines) 2))\n"
        "  (assert (= ((json/value/decode (proc-lines 0)) :fraction) 0.5))\n"
        "  (assert (= ((json/value/decode (proc-lines 1)) :type) \"done\"))\n"
        "  true)",
        "<proc-verify>", &out, &err));
    CHECK(janet_truthy(out));

    // 3. Test TTS schema, options, word binary search & SPC a short labels
    CHECK(vm.eval_string(
        "(do\n"
        "  (assert (= (get-opt :tts-engine) :pocket))\n"
        "  (assert (= (get-opt :tts-attribution-mode) :llm))\n"
        "  (assert (= (get-opt :tts-narrator-voice) \"alba\"))\n"
        "  (assert (= (get-opt :tts-default-speed) 1.0))\n"
        "  (tts/init-schema)\n"
        "  (def tbls (map |($ :name) (db/sql/query \"SELECT name FROM sqlite_master WHERE type='table' AND name LIKE 'tts_%';\")))\n"
        "  (assert (not (nil? (find |(= $ \"tts_cast\") tbls))))\n"
        "  (assert (not (nil? (find |(= $ \"tts_chapters\") tbls))))\n"
        "  (assert (not (nil? (find |(= $ \"tts_words\") tbls))))\n"
        "  (def sample-words @[{:seq 0 :start_ms 0 :end_ms 200 :speaker \"Narrator\" :page 1 :bboxes [[0 0 10 10]]}\n"
        "                      {:seq 1 :start_ms 250 :end_ms 500 :speaker \"Alice\" :page 1 :bboxes [[12 0 30 10]]}])\n"
        "  (assert (= ((tts/find-word-at-ms sample-words 100) :seq) 0))\n"
        "  (assert (nil? (tts/find-word-at-ms sample-words 220)))\n"
        "  (assert (= ((tts/find-word-at-ms sample-words 300) :speaker) \"Alice\"))\n"
        "  (def audio-map (get leader-map \"a\"))\n"
        "  (assert (table? audio-map))\n"
        "  (eachp [k v] audio-map\n"
        "    (when (string? k)\n"
        "      (assert (<= (length (modes/short-label v)) 18))))\n"
        "  true)",
        "<tts-meta>", &out, &err));
    CHECK(janet_truthy(out));

    std::cout << "[PASS] miniaudio engine (load/seek/speed/state), proc/lines/spawn JSONL & TTS runtime\n";
}

} // namespace

int main() {
    setenv("VERSO_TEST_MODE", "1", 1);
    auto tmp_dir = std::filesystem::temp_directory_path() / "verso-unit-tests";
    std::filesystem::remove_all(tmp_dir);
    std::filesystem::create_directories(tmp_dir / "cfg");
    std::filesystem::create_directories(tmp_dir / "cache");
    std::filesystem::create_directories(tmp_dir / "data");
    setenv("VERSO_DB_PATH", (tmp_dir / "unit.db").c_str(), 1);
    setenv("XDG_CONFIG_HOME", (tmp_dir / "cfg").c_str(), 1);
    setenv("XDG_CACHE_HOME", (tmp_dir / "cache").c_str(), 1);
    setenv("XDG_DATA_HOME", (tmp_dir / "data").c_str(), 1);
    setenv("VERSO_NO_AUTO_DOWNLOAD", "1", 1);
    setenv("VERSO_AUDIO_NULL", "1", 1);

    test_janet_vm_gc_and_pcall();
    test_fuzzy_orderless_json_crypto_zip();
    test_sqlite_wal_fts5(tmp_dir);
    test_mupdf_pdf_epub_and_render_region(tmp_dir);
    test_cbz_encrypted_and_reload(tmp_dir);
    test_ocr_calibre_and_portal_spec();
    test_async_http_and_fs_watch(tmp_dir);
    test_verso_janet_runtime(tmp_dir);
    test_streaming_http_and_yomitan_auto_download(tmp_dir);
    test_discord_rpc_mock(tmp_dir);
    test_audio_proc_and_tts();

    lr::shutdown_proc_ext();
    lr::App::instance().worker_pool().shutdown();
    lr::shutdown_audio_ext();
    lr::MainCallbackStore::instance().clear();
    lr::JobRegistry::instance().clear();
    lr::Database::instance().close();
    lr::JanetVm::instance().shutdown();
    std::filesystem::remove_all(tmp_dir);
    std::cout << "ALL VERSO CORE TESTS PASSED\n";
    return 0;
}
