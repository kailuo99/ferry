// SPDX-License-Identifier: GPL-2.0-only
// Qingdu 2026-12-20. Unprivileged, single-image checker. No device arguments.
#include "config.h"
#include <CommonCrypto/CommonDigest.h>
#include <errno.h>
#include <fcntl.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <unistd.h>
#include "volume.h"
#include "mft.h"
#include "dir.h"
#include "index.h"
#include "logfile.h"
#include "logging.h"

extern int ferry_run_check(int argc, char **argv);
enum { BAD_INPUT = 65, UNSAFE_LOG = 66, HIBERNATED = 67, CORRUPT = 68, REFUSE = 69 };
enum { BLOCK = 256 << 10 };
struct manifest {
    CC_SHA256_CTX hash;
    uint64_t records, streams, bytes, bad_links;
    uint8_t *buf;
};
static void put64(struct manifest *m, uint64_t n) { CC_SHA256_Update(&m->hash, &n, sizeof(n)); }

// A second live hard link can hide an orphaned directory entry from a
// forward-only index scan. Check each name against its own parent, including
// both sequence numbers. Never replace a different file or invent a name.
static int verify_parent(ntfs_inode *ni, FILE_NAME_ATTR *fn, struct manifest *m, int fix) {
    uint64_t parent = le64_to_cpu(fn->parent_directory);
    if (MREF(parent) == ni->mft_no) {
        return -1;
    }
    ntfs_inode *dir = ntfs_inode_open(ni->vol, parent);
    if (!dir) {
        return -1;
    }
    int rc = -1;
    if (!(dir->mrec->flags & MFT_RECORD_IS_DIRECTORY) ||
        MSEQNO(parent) != le16_to_cpu(dir->mrec->sequence_number)) {
        goto done;
    }
    ntfschar name[255];
    unsigned n = fn->file_name_length;
    memcpy(name, (uint8_t *)fn + 66, 2 * n);
    uint64_t expected = MK_MREF(ni->mft_no, le16_to_cpu(ni->mrec->sequence_number));
    errno = 0;
    INDEX_ENTRY *entry = __ntfs_inode_lookup_by_name(dir, name, n);
    if (entry) {
        if (le64_to_cpu(entry->indexed_file) == expected &&
            le16_to_cpu(entry->key_length) >= 66 + 2 * n && le16_to_cpu(entry->length) >= 82 + 2 * n &&
            entry->key.file_name.file_name_length == n &&
            !memcmp((uint8_t *)&entry->key + 66, name, n * 2)) {
            rc = 0;
        }
        free(entry);
    } else if (errno == ENOENT && fix) {
        /* A resident stream's FILE_NAME can hold old sizes. For the
         * directory entry always use the current data stream's lengths. */
        uint8_t key[66 + 2 * 255];
        memcpy(key, fn, 66 + 2 * n);
        FILE_NAME_ATTR *index_name = (FILE_NAME_ATTR *)key;
        if (!(ni->mrec->flags & MFT_RECORD_IS_DIRECTORY)) {
            index_name->allocated_size = cpu_to_sle64(ni->allocated_size);
            index_name->data_size = cpu_to_sle64(ni->data_size);
        }
        if (!ntfs_index_add_filename(dir, index_name, expected)) {
            ntfs_inode_mark_dirty(dir);
            rc = ntfs_inode_sync(dir);
        }
    }
    if (rc && !fix) {
        m->bad_links++;
        rc = 0;
    }
done:
    if (ntfs_inode_close(dir)) {
        return -1;
    }
    return rc;
}

// Hash the logical contents of all streams, including named data, and the
// parent/name records. The directory index itself may be what needs repair.
static int inspect_record(ntfs_inode *ni, struct manifest *m, int fix_links) {
    ntfs_attr_search_ctx *ctx = ntfs_attr_get_search_ctx(ni, NULL);
    if (!ctx) {
        return CORRUPT;
    }
    int rc = CORRUPT;
    unsigned names = 0;
    uint64_t parent = 0;
    ntfschar first[255];
    unsigned len = 0;
    put64(m, ni->mft_no);
    put64(m, ni->mrec->sequence_number);
    put64(m, ni->mrec->flags);
    while (!ntfs_attrs_walk(ctx)) {
        ATTR_RECORD *a = ctx->attr;
        uint32_t n = le32_to_cpu(a->length);
        if (n < 24 || n > ni->vol->mft_record_size) {
            goto done;
        }
        if (a->type == AT_FILE_NAME) {
            unsigned start = le16_to_cpu(a->value_offset);
            unsigned size = le32_to_cpu(a->value_length);
            if (a->non_resident || start > n || size > n - start || size < 66) {
                goto done;
            }
            FILE_NAME_ATTR *fn = (void *)((uint8_t *)a + start);
            unsigned count = fn->file_name_length;
            if (!count || 66u + 2u * count > size) {
                goto done;
            }
            if (verify_parent(ni, fn, m, fix_links)) {
                goto done;
            }
            put64(m, AT_FILE_NAME);
            put64(m, fn->parent_directory);
            put64(m, fn->file_name_type);
            put64(m, count);
            CC_SHA256_Update(&m->hash, (uint8_t *)fn + 66, 2 * count);
            if (++names == 1) {
                parent = fn->parent_directory;
                len = count;
                memcpy(first, (uint8_t *)fn + 66, 2 * count);
            }
            continue;
        }
        if (fix_links) {
            continue;
        }
        if (a->type != AT_DATA && a->type != AT_REPARSE_POINT && a->type != AT_EA &&
            a->type != AT_SECURITY_DESCRIPTOR) {
            continue;
        }
        if (a->non_resident && (n < 64 || a->lowest_vcn)) {
            if (n < 64) {
                goto done;
            }
            continue;
        }
        unsigned off = le16_to_cpu(a->name_offset);
        unsigned count = a->name_length;
        if (count && (off > n || count * 2 > n - off)) {
            goto done;
        }
        ntfschar *name = count ? (ntfschar *)((uint8_t *)a + off) : AT_UNNAMED;
        ntfs_attr *data = ntfs_attr_open(ni, a->type, name, count);
        if (!data) {
            goto done;
        }
        put64(m, le32_to_cpu(a->type));
        put64(m, count);
        if (count) {
            CC_SHA256_Update(&m->hash, name, count * 2);
        }
        if (data->data_size < 0 || data->data_size > INT64_MAX - (s64)m->bytes) {
            ntfs_attr_close(data);
            goto done;
        }
        put64(m, data->data_size);
        for (s64 pos = 0; pos < data->data_size;) {
            s64 nbytes = data->data_size - pos;
            if (nbytes > BLOCK) {
                nbytes = BLOCK;
            }
            if (ntfs_attr_pread(data, pos, nbytes, m->buf) != nbytes) {
                ntfs_attr_close(data);
                goto done;
            }
            CC_SHA256_Update(&m->hash, m->buf, (CC_LONG)nbytes);
            pos += nbytes;
        }
        m->bytes += data->data_size;
        m->streams++;
        ntfs_attr_close(data);
    }
    if (errno != ENOENT) {
        goto done;
    }
    // Only a single unambiguous, cross-checked user name can authorize
    // correcting the record header. Hard links and DOS aliases use fsck.
    if (names == 1 && ni->mft_no >= 64 && ni->mrec->link_count != cpu_to_le16(1) &&
        !(ni->mrec->flags & MFT_RECORD_IS_DIRECTORY) && !NInoAttrList(ni)) {
        m->bad_links++;
        if (fix_links) {
            ntfs_inode *dir = ntfs_inode_open(ni->vol, parent);
            if (!dir) {
                goto done;
            }
            u64 ref = ntfs_inode_lookup_by_name(dir, first, len);
            if (ntfs_inode_close(dir) || ref == (u64)-1 || MREF(ref) != ni->mft_no ||
                MSEQNO(ref) != le16_to_cpu(ni->mrec->sequence_number)) {
                goto done;
            }
            ni->mrec->link_count = cpu_to_le16(1);
            ntfs_inode_mark_dirty(ni);
        }
    }
    m->records++;
    put64(m, UINT64_MAX);
    rc = 0;
done:
    ntfs_attr_put_search_ctx(ctx);
    return rc;
}

/* Recognize the specific small, empty log layout produced by mkntfs. The
 * target is the observed Windows 26100 size for these volumes (1% rounded
 * up in 16 KiB units). Never truncate, replay, reset or overwrite a journal. */
static int small_empty_log(ntfs_volume *v, ntfs_attr *data, int extend) {
    if (data->data_size >= (2 << 20)) {
        return 0;
    }
    if (v->major_ver != 3 || v->minor_ver != 1 || v->cluster_size != 4096 || v->sector_size != 512 ||
        v->nr_clusters <= 200 * 256 || v->nr_clusters >= 400 * 256 ||
        data->data_size != v->nr_clusters / 200 * 4096 || data->initialized_size != data->data_size ||
        data->allocated_size != data->data_size || !NVolLogFileEmpty(v)) {
        return -1;
    }
    uint8_t *p = malloc(BLOCK);
    if (!p) {
        return -1;
    }
    int result = -1;
    const s64 old = data->data_size;
    for (s64 pos = 0; pos < old;) {
        s64 n = old - pos < BLOCK ? old - pos : BLOCK;
        if (ntfs_attr_pread(data, pos, n, p) != n) {
            goto out;
        }
        for (s64 i = 0; i < n; i++) {
            if (p[i] != 0xff) {
                goto out;
            }
        }
        pos += n;
    }
    if (!extend) {
        result = 1;
        goto out;
    }
    const s64 target = ((v->nr_clusters + 399) / 400) * 16384;
    if (target <= old || target > (4 << 20) || ntfs_attr_truncate_solid(data, target)) {
        goto out;
    }
    memset(p, 0xff, BLOCK);
    for (s64 pos = old; pos < target;) {
        s64 n = target - pos < BLOCK ? target - pos : BLOCK;
        if (ntfs_attr_pwrite(data, pos, n, p) != n) {
            goto out;
        }
        pos += n;
    }
    if (data->data_size != target || data->initialized_size != target || ntfs_inode_sync(data->ni) ||
        fsync(STDIN_FILENO)) {
        goto out;
    }
    for (s64 pos = 0; pos < target;) {
        s64 n = target - pos < BLOCK ? target - pos : BLOCK;
        if (ntfs_attr_pread(data, pos, n, p) != n) {
            goto out;
        }
        for (s64 i = 0; i < n; i++) {
            if (p[i] != 0xff) {
                goto out;
            }
        }
        pos += n;
    }
    result = 0;
out:
    free(p);
    return result;
}

static int audit(int fix_links, int extend) {
    ntfs_volume *v =
        ntfs_mount("/dev/fd/0", NTFS_MNT_FORENSIC | (fix_links || extend ? 0 : NTFS_MNT_RDONLY));
    if (!v) {
        return CORRUPT;
    }
    int rc = CORRUPT;
    struct manifest m = {0};
    MFT_RECORD *r = NULL;
    /* 0x0080 was observed on a freshly formatted Windows 11 NTFS 3.1
     * volume. Do not assign a meaning to it. Require it to survive unchanged. */
    uint16_t extra = le16_to_cpu(v->flags & ~VOLUME_IS_DIRTY);
    if (extra && !(extra == 0x0080 && v->major_ver == 3 && v->minor_ver == 1)) {
        rc = REFUSE;
        goto done;
    }
    if (ntfs_volume_check_hiberfile(v, 0) < 0) {
        rc = HIBERNATED;
        goto done;
    }
    ntfs_inode *log = ntfs_inode_open(v, FILE_LogFile);
    if (!log) {
        goto done;
    }
    ntfs_attr *data = ntfs_attr_open(log, AT_DATA, AT_UNNAMED, 0);
    RESTART_PAGE_HEADER *rp = NULL;
    int clean = data && ntfs_check_logfile(data, &rp) && ntfs_is_logfile_clean(data, rp);
    free(rp);
    int needs_space = clean ? small_empty_log(v, data, extend) : -1;
    if (data) {
        ntfs_attr_close(data);
    }
    if (ntfs_inode_close(log) || !clean || needs_space < 0) {
        rc = UNSAFE_LOG;
        goto done;
    }
    if (extend) {
        rc = 0;
        goto done;
    }
    if (!v->mft_na || v->mft_record_size < 512 || v->mft_record_size > 65536 ||
        v->mft_na->initialized_size < 0 || v->mft_na->initialized_size % v->mft_record_size) {
        goto done;
    }
    m.buf = malloc(BLOCK);
    r = malloc(v->mft_record_size);
    if (!m.buf || !r) {
        goto done;
    }
    CC_SHA256_Init(&m.hash);
    if (extra) {
        put64(&m, extra);
    }
    uint64_t records = v->mft_na->initialized_size / v->mft_record_size;
    for (uint64_t id = FILE_first_user; id < records; id++) {
        if (ntfs_mft_record_read(v, id, r)) {
            goto done;
        }
        if (!(r->flags & MFT_RECORD_IN_USE) || r->base_mft_record) {
            continue;
        }
        if (r->magic != magic_FILE) {
            goto done;
        }
        ntfs_inode *ni = ntfs_inode_open(v, id);
        if (!ni) {
            goto done;
        }
        int code = inspect_record(ni, &m, fix_links);
        if (ntfs_inode_close(ni) || code) {
            goto done;
        }
    }
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &m.hash);
    printf("FERRY %d %llu %llu %llu %llu ", !!(v->flags & VOLUME_IS_DIRTY) + 2 * needs_space, m.records,
           m.streams, m.bytes, m.bad_links);
    for (unsigned j = 0; j < sizeof(digest); j++) {
        printf("%02x", digest[j]);
    }
    puts("");
    rc = 0;
done:
    free(m.buf);
    free(r);
    if (ntfs_umount(v, FALSE)) {
        return CORRUPT;
    }
    return rc;
}

int main(int argc, char **argv) {
    struct stat st;
    if (argc != 2 || fstat(STDIN_FILENO, &st) || !S_ISREG(st.st_mode) || st.st_size < (1 << 20) ||
        st.st_nlink != 1 || st.st_uid != getuid() || geteuid() != getuid()) {
        return BAD_INPUT;
    }
    int flags = fcntl(STDIN_FILENO, F_GETFL);
    int audit_only = !strcmp(argv[1], "audit");
    int links = !strcmp(argv[1], "links");
    int repair = !strcmp(argv[1], "repair");
    int extend = !strcmp(argv[1], "extend-empty-log");
    int modify = links || repair || extend;
    if (flags < 0 || (flags & O_ACCMODE) != (modify ? O_RDWR : O_RDONLY)) {
        return BAD_INPUT;
    }
    if (modify) {
        char path[PATH_MAX];
        if ((st.st_mode & 077) || fcntl(STDIN_FILENO, F_GETPATH, path) < 0 ||
            !strstr(path, "/.ferry-repair-") || strcmp(strrchr(path, '/'), "/working.ntfs")) {
            return BAD_INPUT;
        }
    }
    struct rlimit core = {0, 0};
    setrlimit(RLIMIT_CORE, &core);
    struct rlimit size = {st.st_size, st.st_size};
    if (setrlimit(RLIMIT_FSIZE, &size)) {
        return BAD_INPUT;
    }
    ntfs_set_locale();
    if (audit_only || links || extend) {
        int result = audit(links, extend);
        if (modify && fsync(STDIN_FILENO)) {
            return CORRUPT;
        }
        return result;
    }
    if (!repair && strcmp(argv[1], "check")) {
        return BAD_INPUT;
    }
    char *options[] = {"FerryCheck", repair ? "-aq" : "-nq", "/dev/fd/0", NULL};
    int rc = ferry_run_check(3, options);
    if (modify && fsync(STDIN_FILENO)) {
        return CORRUPT;
    }
    return rc;
}
