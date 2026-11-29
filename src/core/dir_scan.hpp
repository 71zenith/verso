#pragma once

#include <janet.h>

#include <cstdint>
#include <string>
#include <vector>

namespace lr {

// Raw metadata for one directory entry. No filtering/counting/sorting policy is
// applied here; that belongs in the Janet layer.
struct DirEntryMeta {
    std::string path;
    std::string name;
    uint64_t size = 0;
    bool is_dir = false;
    std::string ext; // lowercase extension without the leading dot; empty if none
};

// Non-recursive scan using std::filesystem::directory_iterator. Safe to call on
// a worker thread: only filesystem work happens here, no Janet allocation.
// Collects at most 20000 entries. Errors (including symlink loops) are ignored
// per-entry; only a failure to open the directory is reported via err_out.
std::vector<DirEntryMeta> scan_directory(const std::string &path, std::string &err_out);

// Convert metadata to a Janet array of {:path :name :size :is-dir :ext} tables.
// Call on the main thread.
Janet dir_entries_to_janet(const std::vector<DirEntryMeta> &entries);

} // namespace lr
