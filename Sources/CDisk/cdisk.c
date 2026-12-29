#include "cdisk.h"
#include <dirent.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/attr.h>
#include <sys/mount.h>
#include <sys/proc_info.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/vnode.h>
#include <unistd.h>

#ifndef EF_MAY_SHARE_BLOCKS
#define EF_MAY_SHARE_BLOCKS 0x00000001
#endif

#define TAKE(dst, type) do { memcpy(&(dst), p, sizeof(type)); p += sizeof(type); } while (0)

int cd_list_directory(const char *path, void *buffer, size_t buffer_size, cd_entry_fn fn, void *context) {
    int fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0) return errno;

    struct attrlist al;
    memset(&al, 0, sizeof al);
    al.bitmapcount = ATTR_BIT_MAP_COUNT;
    al.commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_ERROR | ATTR_CMN_NAME | ATTR_CMN_DEVID | ATTR_CMN_OBJTYPE
                  | ATTR_CMN_CRTIME | ATTR_CMN_MODTIME | ATTR_CMN_FLAGS | ATTR_CMN_FILEID;
    al.dirattr  = ATTR_DIR_MOUNTSTATUS;
    al.fileattr = ATTR_FILE_LINKCOUNT | ATTR_FILE_TOTALSIZE | ATTR_FILE_ALLOCSIZE;
    al.forkattr = ATTR_CMNEXT_PRIVATESIZE | ATTR_CMNEXT_CLONEID | ATTR_CMNEXT_EXT_FLAGS | ATTR_CMNEXT_CLONE_REFCNT;

    int result = 0;
    for (;;) {
        int count = getattrlistbulk(fd, &al, buffer, buffer_size, FSOPT_ATTR_CMN_EXTENDED | FSOPT_NOFOLLOW);
        if (count == 0) break;
        if (count < 0) {
            if (errno == EINTR) continue;
            result = errno;
            break;
        }
        const char *entry = buffer;
        for (int i = 0; i < count; i++) {
            const char *p = entry;
            uint32_t length; TAKE(length, uint32_t);
            attribute_set_t got; TAKE(got, attribute_set_t);
            cd_entry e;
            memset(&e, 0, sizeof e);
            e.name = "";
            if (got.commonattr & ATTR_CMN_ERROR) { uint32_t err; TAKE(err, uint32_t); e.error = (int32_t)err; }
            if (got.commonattr & ATTR_CMN_NAME) {
                attrreference_t ref; const char *base = p; TAKE(ref, attrreference_t);
                e.name = base + ref.attr_dataoffset;
            }
            if (got.commonattr & ATTR_CMN_DEVID)   { dev_t d; TAKE(d, dev_t); e.device = d; }
            if (got.commonattr & ATTR_CMN_OBJTYPE) { fsobj_type_t t; TAKE(t, fsobj_type_t); e.type = t; }
            if (got.commonattr & ATTR_CMN_CRTIME)  { struct timespec t; TAKE(t, struct timespec); e.created = t.tv_sec; }
            if (got.commonattr & ATTR_CMN_MODTIME) { struct timespec t; TAKE(t, struct timespec); e.modified = t.tv_sec; }
            if (got.commonattr & ATTR_CMN_FLAGS)   { uint32_t f; TAKE(f, uint32_t); e.flags = f; }
            if (got.commonattr & ATTR_CMN_FILEID)  { uint64_t id; TAKE(id, uint64_t); e.file_id = id; }
            if (got.dirattr & ATTR_DIR_MOUNTSTATUS) { uint32_t m; TAKE(m, uint32_t); e.mount_point = m & DIR_MNTSTATUS_MNTPOINT; }
            if (got.fileattr & ATTR_FILE_LINKCOUNT) { uint32_t n; TAKE(n, uint32_t); e.link_count = n; }
            if (got.fileattr & ATTR_FILE_TOTALSIZE) { off_t n; TAKE(n, off_t); e.length = (uint64_t)n; }
            if (got.fileattr & ATTR_FILE_ALLOCSIZE) { off_t n; TAKE(n, off_t); e.allocated = (uint64_t)n; }
            e.private_bytes = e.allocated;
            uint64_t private_size = 0, ext = 0; int have_private = 0;
            if (got.forkattr & ATTR_CMNEXT_PRIVATESIZE) { off_t n; TAKE(n, off_t); private_size = (uint64_t)n; have_private = 1; }
            if (got.forkattr & ATTR_CMNEXT_CLONEID)     { uint64_t id; TAKE(id, uint64_t); e.clone_id = id; }
            if (got.forkattr & ATTR_CMNEXT_EXT_FLAGS)   { TAKE(ext, uint64_t); }
            if (got.forkattr & ATTR_CMNEXT_CLONE_REFCNT) { uint32_t n; TAKE(n, uint32_t); e.clone_refs = n; }
            if (have_private && (ext & EF_MAY_SHARE_BLOCKS)) {
                e.may_share = 1;
                e.private_bytes = private_size < e.allocated ? private_size : e.allocated;
            }
            fn(&e, context);
            entry += length;
        }
    }
    close(fd);
    return result;
}

void cd_open_paths(cd_path_fn fn, void *context) {
    int capacity = proc_listallpids(NULL, 0);
    if (capacity <= 0) return;
    capacity += 64;
    pid_t *pids = calloc((size_t)capacity, sizeof(pid_t));
    if (!pids) return;
    int count = proc_listallpids(pids, capacity * (int)sizeof(pid_t));
    char exe[PROC_PIDPATHINFO_MAXSIZE];
    for (int i = 0; i < count; i++) {
        pid_t pid = pids[i];
        if (pid <= 0) continue;
        if (proc_pidpath(pid, exe, sizeof exe) > 0) fn(pid, exe, context);
        struct proc_vnodepathinfo cwd;
        if (proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &cwd, sizeof cwd) == (int)sizeof cwd && cwd.pvi_cdir.vip_path[0])
            fn(pid, cwd.pvi_cdir.vip_path, context);
        int bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, NULL, 0);
        if (bytes <= 0) continue;
        bytes += 32 * (int)sizeof(struct proc_fdinfo);
        struct proc_fdinfo *fds = malloc((size_t)bytes);
        if (!fds) continue;
        bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, fds, bytes);
        for (int j = 0; j < bytes / (int)sizeof(struct proc_fdinfo); j++) {
            if (fds[j].proc_fdtype != PROX_FDTYPE_VNODE) continue;
            struct vnode_fdinfowithpath info;
            if (proc_pidfdinfo(pid, fds[j].proc_fd, PROC_PIDFDVNODEPATHINFO, &info, sizeof info) == (int)sizeof info
                && info.pvip.vip_path[0])
                fn(pid, info.pvip.vip_path, context);
        }
        free(fds);
    }
    free(pids);
}

void cd_never_download_placeholders(void) {
    setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF);
}

int64_t cd_free_bytes(const char *path) {
    struct statfs s;
    if (statfs(path, &s) != 0) return -1;
    return (int64_t)s.f_bavail * (int64_t)s.f_bsize;
}

int64_t cd_volume_used(const char *path) {
    struct statfs s;
    if (statfs(path, &s) != 0) return -1;
    struct attrlist al;
    memset(&al, 0, sizeof al);
    al.bitmapcount = ATTR_BIT_MAP_COUNT;
    al.volattr = ATTR_VOL_INFO | ATTR_VOL_SPACEUSED;
    struct { uint32_t length; off_t used; } __attribute__((packed)) out;
    if (getattrlist(s.f_mntonname, &al, &out, sizeof out, 0) != 0) return -1;
    return (int64_t)out.used;
}

int cd_spawn(const char *path, char *const argv[], char *const envp[], int out_fd, int err_fd, int32_t *pid) {
    // Not in the public headers, but it's what browsers and debuggers use to start programs that aren't part of them.
    int (*disclaim)(posix_spawnattr_t *, int) = dlsym(RTLD_DEFAULT, "responsibility_spawnattrs_setdisclaim");
    if (!disclaim) return ENOTSUP;
    posix_spawnattr_t attributes;
    posix_spawn_file_actions_t files;
    int error = posix_spawnattr_init(&attributes);
    if (error) return error;
    if ((error = posix_spawn_file_actions_init(&files))) { posix_spawnattr_destroy(&attributes); return error; }
    if (!(error = disclaim(&attributes, 1)) &&
        !(error = posix_spawnattr_setflags(&attributes, POSIX_SPAWN_CLOEXEC_DEFAULT)) &&
        !(error = posix_spawn_file_actions_addopen(&files, 0, "/dev/null", O_RDONLY, 0)) &&
        !(error = posix_spawn_file_actions_adddup2(&files, out_fd, 1)) &&
        !(error = posix_spawn_file_actions_adddup2(&files, err_fd, 2)))
        error = posix_spawn(pid, path, &files, &attributes, argv, envp);
    posix_spawn_file_actions_destroy(&files);
    posix_spawnattr_destroy(&attributes);
    return error;
}

int32_t cd_responsible_pid(int32_t pid) {
    pid_t (*responsible)(pid_t) = dlsym(RTLD_DEFAULT, "responsibility_get_pid_responsible_for_pid");
    return responsible ? responsible(pid) : -1;
}

int cd_open_folder(const char *path) {
    // To search, not to read: macOS lets an app look up a name in the Trash, but not list it.
    int fd = open(path, O_SEARCH | O_CLOEXEC | O_NOFOLLOW_ANY);
    return fd < 0 ? -errno : fd;
}

int cd_move_back(int from, const char *name, int to, const char *new_name) {
    return renameatx_np(from, name, to, new_name, RENAME_EXCL | RENAME_NOFOLLOW_ANY) == 0 ? 0 : errno;
}

/// Deletes `name` in the open folder `parent`, and what's in it. `s` is what was found there. Adds to `deleted`.
static int delete_tree(int parent, const char *name, const struct stat *s, int64_t *deleted) {
    if (!S_ISDIR(s->st_mode)) {
        if (unlinkat(parent, name, 0) != 0) return errno;
        ++*deleted;
        return 0;
    }

    // Some tools, Go among them, make their folders read-only.
    if ((s->st_mode & S_IRWXU) != S_IRWXU) fchmodat(parent, name, (s->st_mode & 07777) | S_IRWXU, AT_SYMLINK_NOFOLLOW);
    int fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return errno;
    struct stat now;
    int error = fstat(fd, &now) != 0 ? errno : now.st_ino != s->st_ino || now.st_dev != s->st_dev ? ESTALE : 0;
    DIR *folder = error ? NULL : fdopendir(fd);
    if (!folder) { if (!error) error = errno; close(fd); return error; }

    // Deleting while listing can make the listing skip things, so go round again for as long as that finds more.
    for (int64_t before = -1; before != *deleted && !error; rewinddir(folder)) {
        before = *deleted;
        for (struct dirent *entry; !error && (entry = readdir(folder));) {
            if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, "..")) continue;
            struct stat child;
            if (fstatat(fd, entry->d_name, &child, AT_SYMLINK_NOFOLLOW) != 0) error = errno == ENOENT ? 0 : errno;
            else if (child.st_dev != s->st_dev) error = EXDEV;  // Another disk is connected here.
            else error = delete_tree(fd, entry->d_name, &child, deleted);
        }
    }
    closedir(folder);
    if (error) return error;
    if (unlinkat(parent, name, AT_REMOVEDIR) != 0) return errno;
    ++*deleted;
    return 0;
}

int cd_delete(int folder, const char *name, int32_t device, uint64_t inode, int64_t *deleted) {
    *deleted = 0;
    // Each level keeps a folder open, and apps start out allowed only 256.
    struct rlimit files;
    if (getrlimit(RLIMIT_NOFILE, &files) == 0 && files.rlim_cur < 4096) {
        files.rlim_cur = files.rlim_max < 4096 ? files.rlim_max : 4096;
        setrlimit(RLIMIT_NOFILE, &files);
    }
    struct stat s;
    if (fstatat(folder, name, &s, AT_SYMLINK_NOFOLLOW) != 0) return errno;
    if (s.st_dev != device || s.st_ino != inode) return ESTALE;
    return delete_tree(folder, name, &s, deleted);
}
