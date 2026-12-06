#pragma once

#include "core/types.hpp"
#include "ui/buffer.hpp"

#include <gtk/gtk.h>

#include <memory>
#include <string>
#include <vector>

namespace lr {

struct PaneNode {
    bool is_leaf = true;
    PaneId pane_id = 0;
    FrameId frame_id = 0;
    BufId buf_id = 0;

    GtkWidget *leaf_box = nullptr;
    GtkWidget *view_widget = nullptr;
    NodeId container_node = 0;
    BufType view_type = BufType::Text;

    GtkWidget *paned = nullptr;
    GtkOrientation orientation = GTK_ORIENTATION_HORIZONTAL;
    std::unique_ptr<PaneNode> first;
    std::unique_ptr<PaneNode> second;

    GtkWidget *root_widget() const { return is_leaf ? leaf_box : paned; }
};

struct LayoutSnap {
    bool is_leaf = true;
    PaneId pane_id = 0;
    BufId buf_id = 0;
    GtkOrientation orientation = GTK_ORIENTATION_HORIZONTAL;
    int split_pos = 300;
    std::unique_ptr<LayoutSnap> first;
    std::unique_ptr<LayoutSnap> second;
};

class PaneTree {
public:
    PaneTree() = default;
    ~PaneTree() = default;

    void init_root(GtkWidget *workspace_box, FrameId frame_id, PaneId pane_id, BufId buf_id);
    PaneNode *find_pane(PaneId pane_id);
    const PaneNode *find_pane(PaneId pane_id) const;
    PaneId first_pane_id() const;
    void collect_panes(std::vector<PaneId> &out) const;

    bool split_pane(PaneId target_pane_id, bool horizontal_split, PaneId new_pane_id, BufId new_buf_id,
                    double first_ratio = 0.5);
    bool close_pane(PaneId target_pane_id, PaneId &fallback_focus);
    bool close_others(PaneId keep_pane_id);
    void balance();
    bool resize_pane(PaneId pane_id, const std::string &dir, int delta_px = 64);
    void redraw_all();

    PaneId find_neighbor(PaneId current_pane_id, const std::string &dir);
    bool swap_panes(PaneId a, PaneId b);

    bool undo(PaneId &out_focus);
    bool redo(PaneId &out_focus);

    void set_pane_buffer(PaneId target_pane_id, BufId new_buf_id);
    void mount_pending_components();
    void update_focus_styles(PaneId focused_pane_id);
    const PaneNode *root() const { return root_.get(); }

private:
    PaneNode *find_pane_recursive(PaneNode *node, PaneId pane_id);
    const PaneNode *find_pane_recursive(const PaneNode *node, PaneId pane_id) const;
    std::unique_ptr<PaneNode> create_leaf(FrameId frame_id, PaneId pane_id, BufId buf_id);
    void teardown_leaf_container(PaneNode *leaf);
    void attach_view_to_leaf(PaneNode *leaf, BufId buf_id);
    void update_focus_recursive(PaneNode *node, PaneId focused_pane_id);
    bool close_recursive(std::unique_ptr<PaneNode> &node_ref, GtkWidget *parent_container, bool is_first_child, PaneId target_id, PaneId &fallback_focus);

    std::unique_ptr<LayoutSnap> capture_snap(const PaneNode *node) const;
    std::unique_ptr<PaneNode> rebuild_from_snap(const LayoutSnap *snap, FrameId fid);
    void push_undo();
    void apply_snap(const LayoutSnap *snap, PaneId &out_focus);

    FrameId frame_id_ = 0;
    GtkWidget *workspace_box_ = nullptr;
    std::unique_ptr<PaneNode> root_;
    std::vector<std::unique_ptr<LayoutSnap>> undo_stack_;
    std::vector<std::unique_ptr<LayoutSnap>> redo_stack_;
};

} // namespace lr
