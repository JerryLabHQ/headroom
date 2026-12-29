#ifndef CDISK_H
#define CDISK_H
#include <stdint.h>
#include <stddef.h>

/// One directory entry as reported by getattrlistbulk(2). Nothing here follows symbolic links.
typedef struct {
    const char *name;
    uint32_t type;          // vnode type: 1 file, 2 directory, 5 symbolic link
    uint32_t flags;         // st_flags (SF_DATALESS marks a cloud placeholder)
    uint32_t link_count;    // files only
    uint32_t mount_point;   // directories only: non-zero if another volume is mounted here
    int32_t  error;         // errno for this entry, 0 if it was read
    uint32_t may_share;     // 1 if some blocks may be shared with a clone
    int32_t  device;
    uint64_t file_id;
    int64_t  created;
    int64_t  modified;
    uint64_t allocated;     // bytes on disk
    uint64_t length;        // apparent size
    uint64_t private_bytes; // bytes no other file shares; equals allocated when may_share is 0
    uint64_t clone_id;      // identical for untouched APFS clones of one another
    uint32_t clone_refs;    // how many files carry this clone_id
} cd_entry;

typedef void (*cd_entry_fn)(const cd_entry *entry, void *context);

/// Lists `path` (never following a final symlink). Returns 0, or an errno.
int cd_list_directory(const char *path, void *buffer, size_t buffer_size, cd_entry_fn fn, void *context);

/// Calls `fn` for every file, working directory and executable that a process of this user has open.
typedef void (*cd_path_fn)(int32_t pid, const char *path, void *context);
void cd_open_paths(cd_path_fn fn, void *context);

/// Stops the calling thread from downloading cloud placeholders just by looking at them.
void cd_never_download_placeholders(void);

/// Bytes this one volume uses, not counting other volumes that share its space, or -1.
int64_t cd_volume_used(const char *path);

/// Actual free bytes on the volume holding `path`, or -1.
int64_t cd_free_bytes(const char *path);
#endif
