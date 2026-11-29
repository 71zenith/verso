#pragma once

#include "core/types.hpp"

#include <janet.h>

#include <gtk/gtk.h>

#include <string>
#include <vector>

namespace lr {

// Per-buffer input model for :repl buffers (and the overlay prompt surface).
// It owns the input GtkTextBuffer plus its cursor/selection marks, and a small
// command history. All key-to-command policy lives in Janet; this class only
// provides text primitives that Janet cfuns and the C++ key router call.
class EditorModel {
public:
    EditorModel() = default;
    ~EditorModel();

    EditorModel(const EditorModel &) = delete;
    EditorModel &operator=(const EditorModel &) = delete;

    // Lazily created: a :repl buffer may exist before any pane shows it.
    GtkTextBuffer *input_buffer();

    // GtkEntry views of this model. The view owns the widget; we keep a raw
    // pointer and detach on "destroy".
    void attach_entry(GtkEntry *entry);
    void detach_entry(GtkEntry *entry);

    // Synchronisation in both directions. sync_from_entry() only updates the
    // model, so a "changed" handler can safely call it without recursing.
    void sync_from_entry(GtkEntry *entry);
    void sync_views();

    struct State {
        int pos = 0;      // cursor, in UTF-8 character offsets
        int len = 0;      // total input length, in UTF-8 character offsets
        int sel = 0;      // selection length, in UTF-8 character offsets
        std::string text; // current input string
    };
    State state() const;
    std::string text() const { return state().text; }

    bool set_cursor(int pos); // clamps into [0, len]
    bool insert(const std::string &str);
    bool delete_delta(int delta); // >0 forward delete, <0 backward delete
    bool home();
    bool end();
    void set_text(const std::string &str, int cursor = -1); // -1 => end

    void history_clear();
    int history_size() const { return static_cast<int>(history_.size()); }
    const std::vector<std::string> &history() const { return history_; }
    bool history_push(const std::string &str);
    std::string history_move(int delta); // returns the resulting input string

private:
    GtkTextBuffer *input_ = nullptr;
    std::vector<GtkEntry *> entries_;
    std::vector<std::string> history_;
    int history_cursor_ = -1; // history_.size() means "editing the draft"
    std::string draft_;
    bool syncing_ = false;
};

// Buffer-scoped transcript. Created lazily so App::create_buffer need not know
// about REPL internals.
GtkTextBuffer *repl_output_for_buffer(BufId bid);

// Registered from bindings.cpp with prefix "editor".
extern const JanetReg editor_cfuns[];

} // namespace lr
