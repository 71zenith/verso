#include "ui/editor.hpp"
#include "janet/helpers.hpp"
#include "ui/app.hpp"
#include "ui/frame.hpp"
#include "ui/overlay.hpp"

#include <algorithm>
#include <limits>

namespace lr {

namespace {

void place_cursor_at(GtkTextBuffer *buf, int char_offset) {
    int len = gtk_text_buffer_get_char_count(buf);
    int pos = std::clamp(char_offset, 0, len);
    GtkTextIter it;
    gtk_text_buffer_get_iter_at_offset(buf, &it, pos);
    gtk_text_buffer_place_cursor(buf, &it);
}

void get_insert_and_bound(GtkTextBuffer *buf, GtkTextIter *insert, GtkTextIter *bound) {
    gtk_text_buffer_get_iter_at_mark(buf, insert, gtk_text_buffer_get_insert(buf));
    gtk_text_buffer_get_iter_at_mark(buf, bound, gtk_text_buffer_get_selection_bound(buf));
}

} // namespace

EditorModel::~EditorModel() {
    entries_.clear();
    if (input_) {
        g_object_unref(input_);
        input_ = nullptr;
    }
}

GtkTextBuffer *EditorModel::input_buffer() {
    if (!input_) {
        input_ = gtk_text_buffer_new(nullptr);
        GtkTextIter it;
        gtk_text_buffer_get_start_iter(input_, &it);
        gtk_text_buffer_place_cursor(input_, &it);
    }
    return input_;
}

void EditorModel::attach_entry(GtkEntry *entry) {
    if (!entry) return;
    if (std::find(entries_.begin(), entries_.end(), entry) == entries_.end()) {
        entries_.push_back(entry);
    }
}

void EditorModel::detach_entry(GtkEntry *entry) {
    entries_.erase(std::remove(entries_.begin(), entries_.end(), entry), entries_.end());
}

EditorModel::State EditorModel::state() const {
    State st;
    if (!input_) return st;
    GtkTextIter insert, bound;
    get_insert_and_bound(input_, &insert, &bound);
    st.pos = gtk_text_iter_get_offset(&insert);
    st.len = gtk_text_buffer_get_char_count(input_);
    st.sel = std::abs(gtk_text_iter_get_offset(&bound) - st.pos);
    GtkTextIter start, end;
    gtk_text_buffer_get_start_iter(input_, &start);
    gtk_text_buffer_get_end_iter(input_, &end);
    char *txt = gtk_text_buffer_get_text(input_, &start, &end, FALSE);
    st.text = txt ? txt : "";
    if (txt) g_free(txt);
    return st;
}

void EditorModel::sync_views() {
    if (!input_) return;
    syncing_ = true;
    State st = state();
    for (GtkEntry *entry : entries_) {
        if (!GTK_IS_ENTRY(entry)) continue;
        GtkEditable *ed = GTK_EDITABLE(entry);
        const char *cur = gtk_editable_get_text(ed);
        if (!cur || std::string(cur) != st.text) {
            // The entry's "changed" handler syncs this same text back into the
            // model and refreshes completions; that is intentional and does
            // not recurse (sync_from_entry never writes to the entry).
            gtk_editable_set_text(ed, st.text.c_str());
        }
        gtk_editable_set_position(ed, st.pos);
        gtk_editable_select_region(ed, st.pos, st.pos);
    }
    syncing_ = false;
}

void EditorModel::sync_from_entry(GtkEntry *entry) {
    if (!entry || !GTK_IS_ENTRY(entry) || syncing_) return;
    GtkEditable *ed = GTK_EDITABLE(entry);
    const char *raw = gtk_editable_get_text(ed);
    std::string next = raw ? raw : "";
    GtkTextBuffer *buf = input_buffer();
    char *old_raw = nullptr;
    GtkTextIter os, oe;
    gtk_text_buffer_get_start_iter(buf, &os);
    gtk_text_buffer_get_end_iter(buf, &oe);
    old_raw = gtk_text_buffer_get_text(buf, &os, &oe, FALSE);
    bool changed = !old_raw || std::string(old_raw) != next;
    if (old_raw) g_free(old_raw);
    long cur_pos = gtk_editable_get_position(ed);
    if (changed) {
        gtk_text_buffer_set_text(buf, next.c_str(), static_cast<gint>(next.size()));
    }
    place_cursor_at(buf, static_cast<int>(cur_pos));
}

bool EditorModel::set_cursor(int pos) {
    GtkTextBuffer *buf = input_buffer();
    place_cursor_at(buf, pos);
    sync_views();
    return true;
}

bool EditorModel::insert(const std::string &str) {
    if (str.empty()) return false;
    GtkTextBuffer *buf = input_buffer();
    GtkTextIter insert, bound;
    get_insert_and_bound(buf, &insert, &bound);
    int a = gtk_text_iter_get_offset(&insert);
    int b = gtk_text_iter_get_offset(&bound);
    if (a != b) {
        GtkTextIter from = (a < b) ? insert : bound;
        GtkTextIter to = (a < b) ? bound : insert;
        gtk_text_buffer_delete(buf, &from, &to);
        gtk_text_buffer_get_iter_at_mark(buf, &insert, gtk_text_buffer_get_insert(buf));
    }
    gtk_text_buffer_insert(buf, &insert, str.data(), static_cast<gint>(str.size()));
    gtk_text_buffer_place_cursor(buf, &insert);
    sync_views();
    return true;
}

bool EditorModel::delete_delta(int delta) {
    GtkTextBuffer *buf = input_buffer();
    GtkTextIter insert, bound;
    get_insert_and_bound(buf, &insert, &bound);
    int a = gtk_text_iter_get_offset(&insert);
    int b = gtk_text_iter_get_offset(&bound);
    if (a != b) {
        GtkTextIter from = (a < b) ? insert : bound;
        GtkTextIter to = (a < b) ? bound : insert;
        gtk_text_buffer_delete(buf, &from, &to);
    } else if (delta < 0) {
        // |delta| is a character count, not merely a direction: Janet uses
        // (editor/delete (- 0 pos)) for kill-to-start.
        GtkTextIter from = insert;
        int remaining = -delta;
        while (remaining-- > 0 && !gtk_text_iter_backward_char(&from)) break;
        gtk_text_buffer_delete(buf, &from, &insert);
    } else if (delta > 0) {
        GtkTextIter to = insert;
        int remaining = delta;
        while (remaining-- > 0 && !gtk_text_iter_forward_char(&to)) break;
        gtk_text_buffer_delete(buf, &insert, &to);
    }
    sync_views();
    return true;
}

bool EditorModel::home() {
    GtkTextBuffer *buf = input_buffer();
    GtkTextIter it;
    gtk_text_buffer_get_start_iter(buf, &it);
    gtk_text_buffer_place_cursor(buf, &it);
    sync_views();
    return true;
}

bool EditorModel::end() {
    GtkTextBuffer *buf = input_buffer();
    GtkTextIter it;
    gtk_text_buffer_get_end_iter(buf, &it);
    gtk_text_buffer_place_cursor(buf, &it);
    sync_views();
    return true;
}

void EditorModel::set_text(const std::string &str, int cursor) {
    GtkTextBuffer *buf = input_buffer();
    gtk_text_buffer_set_text(buf, str.c_str(), static_cast<gint>(str.size()));
    place_cursor_at(buf, cursor < 0 ? gtk_text_buffer_get_char_count(buf) : cursor);
    sync_views();
}

void EditorModel::history_clear() {
    history_.clear();
    history_cursor_ = 0;
    draft_.clear();
}

bool EditorModel::history_push(const std::string &str) {
    if (str.empty()) return false;
    if (!history_.empty() && history_.back() == str) {
        history_cursor_ = static_cast<int>(history_.size());
        draft_.clear();
        return true;
    }
    history_.push_back(str);
    history_cursor_ = static_cast<int>(history_.size());
    draft_.clear();
    return true;
}

std::string EditorModel::history_move(int delta) {
    int n = static_cast<int>(history_.size());
    if (n == 0) return text();
    if (history_cursor_ < 0 || history_cursor_ > n) {
        draft_ = text();
        history_cursor_ = n;
    }
    if (delta < 0 && history_cursor_ == n) {
        draft_ = text();
    }
    int next = std::clamp(history_cursor_ + delta, 0, n);
    history_cursor_ = next;
    std::string result = (next >= 0 && next < n) ? history_[static_cast<size_t>(next)] : draft_;
    set_text(result);
    return result;
}

GtkTextBuffer *repl_output_for_buffer(BufId bid) {
    auto buf = App::instance().get_buffer(bid);
    if (!buf || buf->type != BufType::Repl) return nullptr;
    if (!buf->repl_output) {
        buf->repl_output = gtk_text_buffer_new(nullptr);
    }
    return buf->repl_output;
}

// ---------- editor/* cfuns ----------

namespace {

EditorModel *resolve_editor(int32_t argc, Janet *argv, int bidx) {
    if (argc > bidx && !janet_checktype(argv[bidx], JANET_NIL)) {
        BufId bid = janet_getuinteger64(argv, bidx);
        auto buf = App::instance().get_buffer(bid);
        return buf ? &buf->editor : nullptr;
    }
    Frame *f = App::instance().current_frame();
    if (!f) return nullptr;
    if (f->overlay().is_open()) {
        return &f->overlay().editor();
    }
    auto buf = f->focused_repl_buffer();
    return buf ? &buf->editor : nullptr;
}

Janet put_state(const EditorModel::State &st) {
    JanetTable *t = janet_table(4);
    janet_table_put(t, janet_ckeywordv("pos"), janet_wrap_integer(st.pos));
    janet_table_put(t, janet_ckeywordv("len"), janet_wrap_integer(st.len));
    janet_table_put(t, janet_ckeywordv("sel"), janet_wrap_integer(st.sel));
    janet_table_put(t, janet_ckeywordv("text"), jhelp::make_str(st.text));
    return janet_wrap_table(t);
}

} // namespace

extern "C" Janet cfun_editor_text(int32_t argc, Janet *argv) {
    janet_arity(argc, 0, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        EditorModel *ed = resolve_editor(argc, argv, 0);
        return ed ? jhelp::make_str(ed->text()) : janet_wrap_nil();
    });
}

extern "C" Janet cfun_editor_cursor(int32_t argc, Janet *argv) {
    janet_arity(argc, 0, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        EditorModel *ed = resolve_editor(argc, argv, 0);
        return ed ? put_state(ed->state()) : janet_wrap_nil();
    });
}

extern "C" Janet cfun_editor_cursor_set(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    int pos = static_cast<int>(jhelp::bounded_number(janet_getnumber(argv, 0), -1000000, 1000000, 0));
    return jhelp::safe_cfun([&]() -> Janet {
        EditorModel *ed = resolve_editor(argc, argv, 1);
        return janet_wrap_boolean(ed && ed->set_cursor(pos) ? 1 : 0);
    });
}

extern "C" Janet cfun_editor_insert(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    JanetByteView bv = janet_getbytes(argv, 0);
    std::string str(reinterpret_cast<const char *>(bv.bytes), static_cast<size_t>(bv.len));
    return jhelp::safe_cfun([&]() -> Janet {
        EditorModel *ed = resolve_editor(argc, argv, 1);
        return janet_wrap_boolean(ed && ed->insert(str) ? 1 : 0);
    });
}

extern "C" Janet cfun_editor_delete(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    int delta = static_cast<int>(jhelp::bounded_number(janet_getnumber(argv, 0), -1000000, 1000000, 0));
    return jhelp::safe_cfun([&]() -> Janet {
        EditorModel *ed = resolve_editor(argc, argv, 1);
        return janet_wrap_boolean(ed && ed->delete_delta(delta) ? 1 : 0);
    });
}

extern "C" Janet cfun_editor_home(int32_t argc, Janet *argv) {
    janet_arity(argc, 0, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        EditorModel *ed = resolve_editor(argc, argv, 0);
        return janet_wrap_boolean(ed && ed->home() ? 1 : 0);
    });
}

extern "C" Janet cfun_editor_end(int32_t argc, Janet *argv) {
    janet_arity(argc, 0, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        EditorModel *ed = resolve_editor(argc, argv, 0);
        return janet_wrap_boolean(ed && ed->end() ? 1 : 0);
    });
}

extern "C" Janet cfun_editor_history_push(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    JanetByteView bv = janet_getbytes(argv, 0);
    std::string str(reinterpret_cast<const char *>(bv.bytes), static_cast<size_t>(bv.len));
    return jhelp::safe_cfun([&]() -> Janet {
        EditorModel *ed = resolve_editor(argc, argv, 1);
        return janet_wrap_boolean(ed && ed->history_push(str) ? 1 : 0);
    });
}

extern "C" Janet cfun_editor_history_move(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    int delta = static_cast<int>(jhelp::bounded_number(janet_getnumber(argv, 0), -100000, 100000, 0));
    return jhelp::safe_cfun([&]() -> Janet {
        EditorModel *ed = resolve_editor(argc, argv, 1);
        return ed ? jhelp::make_str(ed->history_move(delta)) : janet_wrap_nil();
    });
}

extern "C" Janet cfun_editor_clipboard_set_image(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    TexId tid = static_cast<TexId>(jhelp::bounded_number(
        janet_getnumber(argv, 0), 0, static_cast<double>(std::numeric_limits<TexId>::max()), 0));
    return jhelp::safe_cfun([&]() -> Janet {
        GdkTexture *tex = App::instance().get_texture(tid);
        GdkDisplay *display = gdk_display_get_default();
        if (!tex || !display) return janet_wrap_false();
        gdk_clipboard_set_texture(gdk_display_get_clipboard(display), tex);
        return janet_wrap_true();
    });
}

const JanetReg editor_cfuns[] = {
    {"text", cfun_editor_text, "(editor/text &opt bid)\nReturn the current editable text string for buffer BID (or current buffer)."},
    {"cursor", cfun_editor_cursor, "(editor/cursor &opt bid)\nReturn {:pos :len :text} for the active line-editor buffer."},
    {"cursor/set", cfun_editor_cursor_set, "(editor/cursor/set pos &opt bid)\nSet the line-editor cursor offset POS in buffer BID."},
    {"insert", cfun_editor_insert, "(editor/insert str &opt bid)\nInsert STR at the current cursor offset in buffer BID."},
    {"delete", cfun_editor_delete, "(editor/delete delta &opt bid)\nDelete DELTA characters forward (>0) or backward (<0) from cursor."},
    {"home", cfun_editor_home, "(editor/home &opt bid)\nMove cursor to start of line-editor text."},
    {"end", cfun_editor_end, "(editor/end &opt bid)\nMove cursor to end of line-editor text."},
    {"history/push", cfun_editor_history_push, "(editor/history/push str &opt bid)\nAppend STR to buffer-local editor history."},
    {"history/move", cfun_editor_history_move, "(editor/history/move delta &opt bid)\nStep buffer-local editor history by DELTA entries."},
    {"clipboard/set-image", cfun_editor_clipboard_set_image, "(editor/clipboard/set-image tex-id)\nCopy image texture TEX-ID to the GTK system clipboard."},
    {nullptr, nullptr, nullptr},
};

} // namespace lr
