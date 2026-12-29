#include "cdisk.h"
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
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
