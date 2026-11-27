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

#include <arpa/inet.h>
#include <glib.h>
#include <netinet/in.h>
#include <sys/socket.h>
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

    // fuzzy/filter
    CHECK(vm.eval_string(
        "(let [res (fuzzy/filter \"dt\" @[\"doc/goto-top\" \"doc/toggle-dark\" \"pane/split\"])] "
        "  (assert (> (length res) 0)) "
        "  (assert (> (length ((res 0) :indices)) 0)) "
        "  ((res 0) :item))",
        "<fuzzy-test>", &out, &err));
    CHECK(lr::jhelp::to_std_string(out) == "doc/toggle-dark" ||
          lr::jhelp::to_std_string(out) == "doc/goto-top");

    // orderless/filter out-of-order + !negation
    CHECK(vm.eval_string(
        "(let [items @[{:title \"dark toggle mode\" :sub \"gpu\"} "
        "              {:title \"toggle light theme\" :sub \"css\"} "
        "              {:title \"toggle dark sepia\" :sub \"gpu\"}] "
        "      res (orderless/filter \"toggle dark !sepia\" items {:key :title})] "
        "  (assert (= (length res) 1)) "
        "  (((res 0) :item) :title))",
        "<orderless-test>", &out, &err));
    CHECK(lr::jhelp::to_std_string(out) == "dark toggle mode");

    // json/encode + json/decode
    CHECK(vm.eval_string(
        "(let [s (json/encode {:name \"verso\" :n 42 :arr @[1 true nil]}) "
        "      d (json/decode s)] "
        "  (assert (= (d :name) \"verso\")) "
        "  (assert (= (d :n) 42)) "
        "  (assert (= (length (d :arr)) 3)) "
        "  true)",
        "<json-test>", &out, &err));
    CHECK(janet_truthy(out));

    // crypto/xxhash & crypto/sha256
    CHECK(vm.eval_string(
        "(do "
        "  (assert (= (length (crypto/xxhash \"abc\")) 16)) "
        "  (assert (= (crypto/sha256 \"abc\") "
        "             \"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad\")) "
        "  true)",
        "<crypto-test>", &out, &err));
    CHECK(janet_truthy(out));

    // zip/list & zip/read-entry
    std::string zip_path = std::string(VERSO_FIXTURES_DIR) + "/sample.zip";
    CHECK(vm.eval_string(
        "(let [entries (zip/list \"" + zip_path + "\") "
        "      txt (zip/read-entry \"" + zip_path + "\" \"hello.txt\")] "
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
        "  (def jm (((sys/db-query \"PRAGMA journal_mode;\") 0) :journal_mode)) "
        "  (assert (= (string/ascii-lower jm) \"wal\")) "
        "  (sys/db-exec \"CREATE VIRTUAL TABLE IF NOT EXISTS books_fts USING fts5(title, body);\") "
        "  (sys/db-exec \"INSERT INTO books_fts(title, body) VALUES(?1, ?2);\" "
        "               @[\"SICP\" \"Structure and Interpretation of Computer Programs\"]) "
        "  (def hits (sys/db-query \"SELECT title FROM books_fts WHERE books_fts MATCH ?1;\" @[\"Interpretation\"])) "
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
        "  (def sp (portal/build-open-file-spec {:title \"Pick\"} \":1.99\")) "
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
        "(ocr/image-file \"" + ocr_png + "\" \"eng\" (fn [r] (set ocr-res r))) "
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

    // 3. Calibre metadata.db ingestion
    std::string cal_dir = std::string(VERSO_FIXTURES_DIR) + "/calibre_mock";
    CHECK(vm.eval_string(
        "(var cal-res nil) "
        "(calibre/load-library \"" + cal_dir + "\" (fn [books err] (set cal-res [books err]))) "
        "true",
        "<cal-load>", &out, &err));
    pump_until([&]() {
        Janet v = janet_wrap_nil();
        vm.eval_string("cal-res", "<cal-chk>", &v, &err);
        return !janet_checktype(v, JANET_NIL);
    });
    CHECK(vm.eval_string(
        "(do "
        "  (def [books cerr] cal-res) "
        "  (assert (nil? cerr)) "
        "  (assert (= (length books) 1)) "
        "  (def b (books 0)) "
        "  (assert (= (b :title) \"Mock Calibre SICP\")) "
        "  (assert (= (b :author) \"Gerald Abelson\")) "
        "  (assert (not (empty? (b :thumb-path)))) "
        "  true)",
        "<cal-verify>", &out, &err));
    CHECK(janet_truthy(out));

    std::cout << "[PASS] Portal OpenFile spec, Tesseract ocr/image-file, Calibre metadata.db ingestion\n";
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
        "(http/request {:method :get :url \"http://127.0.0.1:" +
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
        "    (assert (= ((json/decode (http-res :body)) :hello) \"world\")) "
        "    true)",
        "<http-verify>", &out, &err));
    CHECK(janet_truthy(out));
    http_srv.join();

    // fs/watch
    auto watched = tmp_dir / "watched.txt";
    {
        std::ofstream ofs(watched);
        ofs << "v1\n";
    }
    CHECK(vm.eval_string(
        "(var watch-ev nil)\n"
        "(def wid (fs/watch \"" +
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
    CHECK(vm.eval_string("(fs/unwatch wid)", "<watch-cleanup>", &out, &err));

    // Async img/load-async
    std::string png_path = std::string(VERSO_FIXTURES_DIR) + "/sample.png";
    CHECK(vm.eval_string(
        "(var loaded-tex nil)\n"
        "(img/load-async \"" +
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
        "  (assert (img/free (loaded-tex 0))) "
        "  true)",
        "<img-verify>", &out, &err));
    CHECK(janet_truthy(out));

    std::cout << "[PASS] async http/request, fs/watch, img/load-async\n";
}

void test_verso_janet_runtime(const std::filesystem::path &tmp_dir) {
    auto &vm = lr::JanetVm::instance();
    std::string err;
    CHECK(vm.load_runtime(VERSO_SOURCE_RUNTIME_DIR, &err));

    Janet out = janet_wrap_nil();
    std::string yom_zip = std::string(VERSO_FIXTURES_DIR) + "/yomitan_sample.zip";

    CHECK(vm.eval_string(
        "(do "
        "  # 0. Verify WordNet/dict is completely removed\n"
        "  (assert (nil? (get (curenv) 'dict/lookup))) "
        "  (assert (nil? (get commands/registry \"dict/lookup-word\"))) "
        "  # 1. Verify exhaustive init.janet auto-export happened in isolated XDG_CONFIG_HOME\n"
        "  (def ipath (config/user-init-path)) "
        "  (assert (= :file ((os/stat ipath) :mode))) "
        "  (def itxt (slurp ipath)) "
        "  (each sec [\":base00\" \":ui-font-sans\" \":ui-font-mono\" \":dashboard-username\" \":scroll-step\" "
        "             \":epub-font-path\" \":comic-disable-recolor\" \":search-wrap\" \":session-auto-restore\" \":yomitan-dict-dir\"] "
        "    (assert (string/find sec itxt))) "
        "  # 2. Verify Base16 :verso-dark default, Sans+Mono+0px CSS & theme/toggle\n"
        "  (assert (= (get-opt :theme) :verso-dark)) "
        "  (def css (config/build-theme-css :verso-dark)) "
        "  (assert (string/find \"Google Sans\" css)) "
        "  (assert (string/find \"Helix Mono\" css)) "
        "  (assert (string/find \"border-radius: 0px\" css)) "
        "  (assert (string/find \"#00afaf\" css)) "
        "  (assert (= (theme/toggle) :mono-light)) "
        "  (assert (= (theme/toggle) :verso-dark)) "
        "  # 3. Verify EPUB @font-face CSS generation\n"
        "  (set-opt :epub-font-path \"/tmp/CustomFont.ttf\") "
        "  (def ecss (config/build-epub-css)) "
        "  (assert (string/find \"@font-face\" ecss)) "
        "  (assert (string/find \"verso-epub-custom\" ecss)) "
        "  # 4. Verify REPL completion\n"
        "  (def comps (repl/complete \"doc/go\")) "
        "  (assert (not (nil? (find |(= ($ :sym) \"doc/goto\") comps)))) "
        "  # 5. Verify unified *Log*\n"
        "  (log/clear) "
        "  (ui/notify :info \"Unified log line 1\") "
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
        "  # Check excluded features stay absent\n"
        "  (assert (nil? (get modes/global-map \"C-.\"))) "
        "  true)",
        "<verso-runtime-test>", &out, &err));
    if (!janet_truthy(out)) {
        std::fprintf(stderr, "Janet runtime test failed: %s\n", err.c_str());
    }
    CHECK(janet_truthy(out));
    CHECK(std::filesystem::exists(tmp_dir / "cfg" / "verso" / "init.janet"));

    std::cout << "[PASS] verso v0.1 Janet runtime (no WordNet, Base16+Sans/Mono CSS, init.janet, analytics, EN+JP Yomitan, dialogue, modes)\n";
}

} // namespace

int main() {
    auto tmp_dir = std::filesystem::temp_directory_path() / "verso-unit-tests";
    std::filesystem::remove_all(tmp_dir);
    std::filesystem::create_directories(tmp_dir / "cfg");
    std::filesystem::create_directories(tmp_dir / "cache");
    std::filesystem::create_directories(tmp_dir / "data");
    setenv("VERSO_DB_PATH", (tmp_dir / "unit.db").c_str(), 1);
    setenv("XDG_CONFIG_HOME", (tmp_dir / "cfg").c_str(), 1);
    setenv("XDG_CACHE_HOME", (tmp_dir / "cache").c_str(), 1);
    setenv("XDG_DATA_HOME", (tmp_dir / "data").c_str(), 1);

    test_janet_vm_gc_and_pcall();
    test_fuzzy_orderless_json_crypto_zip();
    test_sqlite_wal_fts5(tmp_dir);
    test_mupdf_pdf_epub_and_render_region(tmp_dir);
    test_cbz_encrypted_and_reload(tmp_dir);
    test_ocr_calibre_and_portal_spec();
    test_async_http_and_fs_watch(tmp_dir);
    test_verso_janet_runtime(tmp_dir);

    lr::MainCallbackStore::instance().clear();
    lr::JobRegistry::instance().clear();
    lr::Database::instance().close();
    lr::App::instance().worker_pool().shutdown();
    lr::JanetVm::instance().shutdown();
    std::filesystem::remove_all(tmp_dir);
    std::cout << "ALL VERSO CORE TESTS PASSED\n";
    return 0;
}
