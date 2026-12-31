#include "cshim.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <pthread/qos.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/attr.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/vnode.h>
#include <time.h>
#include <unistd.h>

/* ============================================================================
 * Utilities & Dynamic Byte/Struct Buffers
 * ============================================================================ */

static const uint8_t g_ascii_lower[256] = {
    0x00,0x01,0x02,0x03,0x04,0x05,0x06,0x07,0x08,0x09,0x0a,0x0b,0x0c,0x0d,0x0e,0x0f,
    0x10,0x11,0x12,0x13,0x14,0x15,0x16,0x17,0x18,0x19,0x1a,0x1b,0x1c,0x1d,0x1e,0x1f,
    0x20,0x21,0x22,0x23,0x24,0x25,0x26,0x27,0x28,0x29,0x2a,0x2b,0x2c,0x2d,0x2e,0x2f,
    0x30,0x31,0x32,0x33,0x34,0x35,0x36,0x37,0x38,0x39,0x3a,0x3b,0x3c,0x3d,0x3e,0x3f,
    0x40,0x61,0x62,0x63,0x64,0x65,0x66,0x67,0x68,0x69,0x6a,0x6b,0x6c,0x6d,0x6e,0x6f,
    0x70,0x71,0x72,0x73,0x74,0x75,0x76,0x77,0x78,0x79,0x7a,0x5b,0x5c,0x5d,0x5e,0x5f,
    0x60,0x61,0x62,0x63,0x64,0x65,0x66,0x67,0x68,0x69,0x6a,0x6b,0x6c,0x6d,0x6e,0x6f,
    0x70,0x71,0x72,0x73,0x74,0x75,0x76,0x77,0x78,0x79,0x7a,0x7b,0x7c,0x7d,0x7e,0x7f,
    0x80,0x81,0x82,0x83,0x84,0x85,0x86,0x87,0x88,0x89,0x8a,0x8b,0x8c,0x8d,0x8e,0x8f,
    0x90,0x91,0x92,0x93,0x94,0x95,0x96,0x97,0x98,0x99,0x9a,0x9b,0x9c,0x9d,0x9e,0x9f,
    0xa0,0xa1,0xa2,0xa3,0xa4,0xa5,0xa6,0xa7,0xa8,0xa9,0xaa,0xab,0xac,0xad,0xae,0xaf,
    0xb0,0xb1,0xb2,0xb3,0xb4,0xb5,0xb6,0xb7,0xb8,0xb9,0xba,0xbb,0xbc,0xbd,0xbe,0xbf,
    0xc0,0xc1,0xc2,0xc3,0xc4,0xc5,0xc6,0xc7,0xc8,0xc9,0xca,0xcb,0xcc,0xcd,0xce,0xcf,
    0xd0,0xd1,0xd2,0xd3,0xd4,0xd5,0xd6,0xd7,0xd8,0xd9,0xda,0xdb,0xdc,0xdd,0xde,0xdf,
    0xe0,0xe1,0xe2,0xe3,0xe4,0xe5,0xe6,0xe7,0xe8,0xe9,0xea,0xeb,0xec,0xed,0xee,0xef,
    0xf0,0xf1,0xf2,0xf3,0xf4,0xf5,0xf6,0xf7,0xf8,0xf9,0xfa,0xfb,0xfc,0xfd,0xfe,0xff
};

static inline uint64_t yfl4_align8(uint64_t v) {
    return (v + 7ull) & ~7ull;
}

static inline uint64_t yfl4_monotonic_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC_RAW, &ts);
    return (uint64_t)ts.tv_sec * 1000ull + (uint64_t)(ts.tv_nsec / 1000000ull);
}

static inline uint64_t yfl4_fnv1a(const uint8_t *data, size_t len) {
    uint64_t h = 14695981039346656037ull;
    for (size_t i = 0; i < len; i++) {
        h ^= (uint64_t)data[i];
        h *= 1099511628211ull;
    }
    return h;
}

static inline int yfl4_has_non_ascii(const uint8_t *s, size_t len) {
    for (size_t i = 0; i < len; i++) {
        if (s[i] >= 0x80) return 1;
    }
    return 0;
}

static inline int yfl4_path_is_hidden(const char *path, size_t len) {
    for (size_t i = 0; i < len; i++) {
        if (path[i] == '/' && (i + 1) < len && path[i + 1] == '.') {
            return 1;
        }
    }
    return 0;
}

static inline size_t yfl4_strip_trailing_slash(const char *path, size_t len) {
    while (len > 1 && path[len - 1] == '/') len--;
    return len;
}

static inline int yfl4_str_eq_ci(const char *a, size_t a_len, const char *b) {
    size_t b_len = strlen(b);
    if (a_len != b_len) return 0;
    for (size_t i = 0; i < a_len; i++) {
        if (g_ascii_lower[(uint8_t)a[i]] != g_ascii_lower[(uint8_t)b[i]]) return 0;
    }
    return 1;
}

static inline int yfl4_prefix_match(const char *path, size_t path_len, const char *prefix) {
    size_t p_len = strlen(prefix);
    if (p_len == 0) return 0;
    if (path_len < p_len) return 0;
    if (memcmp(path, prefix, p_len) != 0) return 0;
    return (path_len == p_len) || (path[p_len] == '/');
}

typedef struct {
    uint8_t *data;
    size_t   len;
    size_t   cap;
} yfl4_byte_vec;

static int yfl4_bvec_reserve(yfl4_byte_vec *v, size_t add) {
    if (add > SIZE_MAX - v->len) return -ENOMEM;
    size_t need = v->len + add;
    if (need <= v->cap) return 0;
    size_t ncap = v->cap ? v->cap : 65536;
    while (ncap < need) {
        if (ncap > SIZE_MAX / 2) { ncap = need; break; }
        ncap *= 2;
    }
    uint8_t *nd = (uint8_t *)realloc(v->data, ncap);
    if (!nd) return -ENOMEM;
    v->data = nd;
    v->cap = ncap;
    return 0;
}

static int yfl4_bvec_append(yfl4_byte_vec *v, const void *src, size_t n) {
    if (n == 0) return 0;
    if (yfl4_bvec_reserve(v, n) != 0) return -ENOMEM;
    memcpy(v->data + v->len, src, n);
    v->len += n;
    return 0;
}

typedef struct {
    uint64_t *data;
    size_t    len;
    size_t    cap;
} yfl4_u64_vec;

static int yfl4_u64_push(yfl4_u64_vec *v, uint64_t val) {
    if (v->len == v->cap) {
        size_t ncap = v->cap ? v->cap * 2 : 1024;
        uint64_t *nd = (uint64_t *)realloc(v->data, ncap * sizeof(uint64_t));
        if (!nd) return -ENOMEM;
        v->data = nd;
        v->cap = ncap;
    }
    v->data[v->len++] = val;
    return 0;
}

typedef struct {
    YFL4Entry *data;
    size_t     len;
    size_t     cap;
} yfl4_entry_vec;

static int yfl4_entry_push(yfl4_entry_vec *v, YFL4Entry e) {
    if (v->len == v->cap) {
        size_t ncap = v->cap ? v->cap * 2 : 4096;
        YFL4Entry *nd = (YFL4Entry *)realloc(v->data, ncap * sizeof(YFL4Entry));
        if (!nd) return -ENOMEM;
        v->data = nd;
        v->cap = ncap;
    }
    v->data[v->len++] = e;
    return 0;
}

/* ============================================================================
 * Smart macOS Pruning Rules
 * ============================================================================ */

static int yfl4_should_skip_abs_path(const char *path, size_t len) {
    static const char *const kPrunedPrefixes[] = {
        "/System",
        "/dev",
        "/net",
        "/home",
        "/cores",
        "/private/var/vm",
        "/private/var/folders",
        "/private/var/db",
        "/private/var/run",
        "/private/var/tmp",
        "/private/tmp",
        "/.Spotlight-V100",
        "/.fseventsd",
        "/.Trashes",
        "/.DocumentRevisions-V100",
        "/.vol",
        "/Library/Caches",
        "/Library/Updates",
        "/Library/Logs",
        "/Library/Developer/CoreSimulator",
        "/usr/share",
        "/usr/lib",
        "/usr/libexec"
    };
    const size_t n = sizeof(kPrunedPrefixes) / sizeof(kPrunedPrefixes[0]);
    for (size_t i = 0; i < n; i++) {
        if (yfl4_prefix_match(path, len, kPrunedPrefixes[i])) return 1;
    }
    return 0;
}

static int yfl4_is_excluded(const char *path, size_t len, const char *const *excluded, size_t count) {
    for (size_t i = 0; i < count; i++) {
        if (!excluded[i]) continue;
        size_t el = yfl4_strip_trailing_slash(excluded[i], strlen(excluded[i]));
        if (el == 0) continue;
        if (len == el && memcmp(path, excluded[i], el) == 0) return 1;
        if (len > el && path[el] == '/' && memcmp(path, excluded[i], el) == 0) return 1;
    }
    return 0;
}

static int yfl4_should_skip_dir_name(const char *name, size_t name_len) {
    static const char *const kSkipNames[] = {
        ".git", ".hg", ".svn", "node_modules", ".Trash",
        ".Spotlight-V100", ".fseventsd", ".DocumentRevisions-V100",
        "DerivedData", ".gradle", ".cargo", ".npm", ".cache",
        "__pycache__", ".venv", "Pods"
    };
    const size_t n = sizeof(kSkipNames) / sizeof(kSkipNames[0]);
    for (size_t i = 0; i < n; i++) {
        size_t sl = strlen(kSkipNames[i]);
        if (name_len == sl && memcmp(name, kSkipNames[i], sl) == 0) return 1;
    }
    return 0;
}

static int yfl4_should_skip_user_library_subpath(const char *full_path, size_t full_len, const char *name, size_t name_len) {
    if (full_len < 16) return 0;
    if (memcmp(full_path, "/Users/", 7) != 0) return 0;
    /* Match only /Users/<single-segment-username>/Library/ (never nested project Library folders). */
    size_t u_end = 7;
    while (u_end < full_len && full_path[u_end] != '/') u_end++;
    if (u_end <= 7 || u_end + 9 > full_len) return 0;
    if (memcmp(full_path + u_end, "/Library/", 9) != 0) return 0;
    const char *lib = full_path + u_end + 9;
    size_t rel_len = (size_t)((full_path + full_len) - lib);
    /* Preserve iCloud / CloudStorage */
    if (rel_len >= 16 && memcmp(lib, "Mobile Documents", 16) == 0 && (rel_len == 16 || lib[16] == '/')) return 0;
    if (rel_len >= 12 && memcmp(lib, "CloudStorage", 12) == 0 && (rel_len == 12 || lib[12] == '/')) return 0;

    static const char *const kLibSkipTop[] = {
        "Caches", "Logs", "Saved Application State", "WebKit", "Cookies",
        "HTTPStorages", "Metadata", "Biome", "DiagnosticReports",
        "Group Containers", "Containers", "CoreSimulator",
        "Developer/Xcode/DerivedData", "Developer/CoreSimulator",
        "Application Support/FileProvider", "Application Support/MobileSync"
    };
    const size_t n = sizeof(kLibSkipTop) / sizeof(kLibSkipTop[0]);
    for (size_t i = 0; i < n; i++) {
        if (yfl4_prefix_match(lib, rel_len, kLibSkipTop[i])) return 1;
    }
    if (name_len == 6 && memcmp(name, "Caches", 6) == 0) return 1;
    return 0;
}

static int yfl4_is_bundle_name(const char *name, size_t name_len) {
    /* Find last dot that isn't the leading dot. */
    size_t dot = name_len;
    for (size_t i = name_len; i > 1; i--) {
        if (name[i - 1] == '.') {
            dot = i - 1;
            break;
        }
    }
    if (dot >= name_len || dot + 1 >= name_len) return 0;
    const char *ext = name + dot + 1;
    size_t ext_len = name_len - dot - 1;
    if (ext_len < 3 || ext_len > 14) return 0;

    static const char *const kBundleExts[] = {
        "app", "framework", "bundle", "kext", "plugin", "xpc", "appex",
        "xcarchive", "xcodeproj", "xcworkspace", "photoslibrary",
        "musiclibrary", "tvlibrary", "vmwarevm", "parallels",
        "fcpbundle", "playground", "rtfd"
    };
    const size_t n = sizeof(kBundleExts) / sizeof(kBundleExts[0]);
    for (size_t i = 0; i < n; i++) {
        if (yfl4_str_eq_ci(ext, ext_len, kBundleExts[i])) return 1;
    }
    return 0;
}

/* ============================================================================
 * Parallel Work-Stealing `getattrlistbulk(2)` Crawler
 * ============================================================================ */

#define YFL4_MAX_DEPTH 24
#define YFL4_BULK_BUF_SIZE 131072
#define YFL4_PROGRESS_INTERVAL_MS 150

typedef struct {
    char    *path;
    uint32_t path_len;
    uint16_t depth;
    uint8_t  is_root;
    uint8_t  parent_hidden;
} yfl4_work_item;

typedef struct {
    yfl4_u64_vec   dir_offsets;
    yfl4_byte_vec  dir_arena;
    yfl4_entry_vec entries;
    yfl4_byte_vec  name_arena;
} yfl4_worker_arena;

static void yfl4_arena_free(yfl4_worker_arena *a) {
    free(a->dir_offsets.data);
    free(a->dir_arena.data);
    free(a->entries.data);
    free(a->name_arena.data);
    memset(a, 0, sizeof(*a));
}

static int yfl4_arena_add_dir(yfl4_worker_arena *a, const char *path, size_t path_len, uint32_t *out_idx) {
    if (a->dir_offsets.len >= UINT32_MAX - 1) return -EOVERFLOW;
    uint32_t idx = (uint32_t)a->dir_offsets.len;
    uint64_t off = (uint64_t)a->dir_arena.len;
    if (yfl4_u64_push(&a->dir_offsets, off) != 0) return -ENOMEM;
    if (yfl4_bvec_append(&a->dir_arena, path, path_len) != 0) return -ENOMEM;
    *out_idx = idx;
    return 0;
}

static int yfl4_arena_add_entry(
    yfl4_worker_arena *a,
    uint32_t parent_idx,
    const char *name,
    size_t name_len,
    uint8_t flags
) {
    if (name_len == 0 || name_len > UINT16_MAX) return 0;
    if (a->name_arena.len > (size_t)UINT32_MAX - name_len) return -EOVERFLOW;
    YFL4Entry e;
    e.parentIdx = parent_idx;
    e.nameOff = (uint32_t)a->name_arena.len;
    e.nameLen = (uint16_t)name_len;
    e.flags = flags;
    e.reserved = 0;
    if (yfl4_bvec_append(&a->name_arena, name, name_len) != 0) return -ENOMEM;
    return yfl4_entry_push(&a->entries, e);
}

typedef struct {
    pthread_mutex_t   qlock;
    pthread_cond_t    qcond;
    yfl4_work_item   *queue;
    size_t            qlen;
    size_t            qcap;
    size_t            active_workers;
    int               done;
    int               cancelled;
    int               show_hidden;
    int               allow_pruned_root;
    const char *const *excluded_prefixes;
    size_t            excluded_count;
    yfl4_cancel_fn    is_cancelled;
    yfl4_progress_fn  on_progress;
    void             *cb_ctx;
    _Atomic uint64_t  scanned_count;
    _Atomic uint64_t  last_report_ms;
    _Atomic int       stop_flag;
    int               error_code;
} yfl4_crawl_shared;

typedef struct {
    yfl4_crawl_shared *shared;
    yfl4_worker_arena  arena;
    uint8_t           *bulk_buf;
    int                local_err;
} yfl4_worker_ctx;

static int yfl4_queue_push_locked(yfl4_crawl_shared *s, yfl4_work_item item) {
    if (s->qlen == s->qcap) {
        size_t ncap = s->qcap ? s->qcap * 2 : 1024;
        yfl4_work_item *nq = (yfl4_work_item *)realloc(s->queue, ncap * sizeof(yfl4_work_item));
        if (!nq) return -ENOMEM;
        s->queue = nq;
        s->qcap = ncap;
    }
    s->queue[s->qlen++] = item;
    return 0;
}

static inline void yfl4_maybe_report_progress(yfl4_crawl_shared *s, uint64_t delta, const char *path) {
    uint64_t total = atomic_fetch_add_explicit(&s->scanned_count, delta, memory_order_relaxed) + delta;
    if (!s->on_progress) return;
    uint64_t now = yfl4_monotonic_ms();
    uint64_t prev = atomic_load_explicit(&s->last_report_ms, memory_order_relaxed);
    if (now - prev >= YFL4_PROGRESS_INTERVAL_MS) {
        if (atomic_compare_exchange_weak_explicit(&s->last_report_ms, &prev, now, memory_order_relaxed, memory_order_relaxed)) {
            s->on_progress(total, path ? path : "", s->cb_ctx);
        }
    }
}

static inline int yfl4_check_cancel(yfl4_crawl_shared *s) {
    if (atomic_load_explicit(&s->stop_flag, memory_order_relaxed)) return 1;
    if (s->is_cancelled && s->is_cancelled(s->cb_ctx)) {
        atomic_store_explicit(&s->stop_flag, 1, memory_order_relaxed);
        return 1;
    }
    return 0;
}

static void yfl4_handle_child(
    yfl4_worker_ctx *w,
    const char *dir_path,
    size_t dir_len,
    uint32_t dir_idx,
    uint16_t depth,
    uint8_t parent_hidden,
    const char *name,
    size_t name_len,
    int is_dir,
    yfl4_work_item **local_sub_buf,
    size_t *local_sub_len,
    size_t *local_sub_cap,
    uint64_t *added_since_report
) {
    yfl4_crawl_shared *s = w->shared;
    if (name_len == 0) return;
    if (name_len == 1 && name[0] == '.') return;
    if (name_len == 2 && name[0] == '.' && name[1] == '.') return;

    int is_hidden = (name[0] == '.') || parent_hidden;
    if (!s->show_hidden && is_hidden) return;

    /* Build full child path only when needed (directory pruning / queueing). */
    int is_bundle = 0;
    if (is_dir) {
        if (yfl4_should_skip_dir_name(name, name_len)) return;
        is_bundle = yfl4_is_bundle_name(name, name_len);
        /* Check excluded prefixes and macOS absolute/Library pruning */
        size_t full_len = (dir_len == 1 && dir_path[0] == '/') ? (1 + name_len) : (dir_len + 1 + name_len);
        char stack_buf[1024];
        char *child_path = (full_len + 1 <= sizeof(stack_buf)) ? stack_buf : (char *)malloc(full_len + 1);
        if (!child_path) { w->local_err = -ENOMEM; return; }
        if (dir_len == 1 && dir_path[0] == '/') {
            child_path[0] = '/';
            memcpy(child_path + 1, name, name_len);
        } else {
            memcpy(child_path, dir_path, dir_len);
            child_path[dir_len] = '/';
            memcpy(child_path + dir_len + 1, name, name_len);
        }
        child_path[full_len] = '\0';

        int skip = 0;
        if (s->excluded_count > 0 && yfl4_is_excluded(child_path, full_len, s->excluded_prefixes, s->excluded_count)) {
            skip = 1;
        } else if (!s->allow_pruned_root && yfl4_should_skip_abs_path(child_path, full_len)) {
            skip = 1;
        } else if (yfl4_should_skip_user_library_subpath(child_path, full_len, name, name_len)) {
            skip = 1;
        }

        if (!skip) {
            uint8_t flags = YFL4_FLAG_IS_DIR;
            if (is_hidden) flags |= YFL4_FLAG_IS_HIDDEN;
            if (yfl4_has_non_ascii((const uint8_t *)name, name_len)) flags |= YFL4_FLAG_NON_ASCII;
            if (is_bundle) flags |= YFL4_FLAG_IS_BUNDLE;

            int rc = yfl4_arena_add_entry(&w->arena, dir_idx, name, name_len, flags);
            if (rc != 0) {
                w->local_err = rc;
                if (child_path != stack_buf) free(child_path);
                return;
            }
            (*added_since_report)++;

            if (!is_bundle && depth < YFL4_MAX_DEPTH) {
                char *heap_path = (child_path == stack_buf) ? (char *)malloc(full_len + 1) : child_path;
                if (!heap_path) { w->local_err = -ENOMEM; return; }
                if (child_path == stack_buf) memcpy(heap_path, stack_buf, full_len + 1);
                if (*local_sub_len == *local_sub_cap) {
                    size_t ncap = *local_sub_cap ? (*local_sub_cap * 2) : 64;
                    yfl4_work_item *nb = (yfl4_work_item *)realloc(*local_sub_buf, ncap * sizeof(yfl4_work_item));
                    if (!nb) { free(heap_path); w->local_err = -ENOMEM; return; }
                    *local_sub_buf = nb;
                    *local_sub_cap = ncap;
                }
                yfl4_work_item sub;
                sub.path = heap_path;
                sub.path_len = (uint32_t)full_len;
                sub.depth = (uint16_t)(depth + 1);
                sub.is_root = 0;
                sub.parent_hidden = (uint8_t)is_hidden;
                (*local_sub_buf)[(*local_sub_len)++] = sub;
                child_path = NULL; /* ownership transferred */
            }
        }
        if (child_path && child_path != stack_buf) free(child_path);
        return;
    }

    uint8_t flags = 0;
    if (is_hidden) flags |= YFL4_FLAG_IS_HIDDEN;
    if (yfl4_has_non_ascii((const uint8_t *)name, name_len)) flags |= YFL4_FLAG_NON_ASCII;
    int rc = yfl4_arena_add_entry(&w->arena, dir_idx, name, name_len, flags);
    if (rc != 0) {
        w->local_err = rc;
        return;
    }
    (*added_since_report)++;
}

static void yfl4_crawl_dir_readdir_fallback(
    yfl4_worker_ctx *w,
    int dirfd,
    const yfl4_work_item *item,
    uint32_t dir_idx,
    yfl4_work_item **local_sub_buf,
    size_t *local_sub_len,
    size_t *local_sub_cap,
    uint64_t *added_since_report
) {
    int dupfd = dup(dirfd);
    if (dupfd < 0) return;
    DIR *dp = fdopendir(dupfd);
    if (!dp) { close(dupfd); return; }

    struct dirent *de;
    while ((de = readdir(dp)) != NULL) {
        if (*added_since_report >= 512) {
            yfl4_maybe_report_progress(w->shared, *added_since_report, item->path);
            *added_since_report = 0;
            if (yfl4_check_cancel(w->shared)) break;
        }
        size_t name_len = strlen(de->d_name);
        int is_dir = 0;
        if (de->d_type == DT_DIR) {
            is_dir = 1;
        } else if (de->d_type == DT_UNKNOWN) {
            struct stat st;
            if (fstatat(dirfd, de->d_name, &st, AT_SYMLINK_NOFOLLOW) == 0 && S_ISDIR(st.st_mode)) {
                is_dir = 1;
            }
        }
        yfl4_handle_child(
            w, item->path, item->path_len, dir_idx, item->depth, item->parent_hidden,
            de->d_name, name_len, is_dir, local_sub_buf, local_sub_len, local_sub_cap, added_since_report
        );
        if (w->local_err != 0) break;
    }
    closedir(dp);
}

static void yfl4_process_dir(yfl4_worker_ctx *w, const yfl4_work_item *item) {
    yfl4_crawl_shared *s = w->shared;
    if (yfl4_check_cancel(s)) return;

    int open_flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC;
    if (!item->is_root) open_flags |= O_NOFOLLOW;
    int dirfd = open(item->path, open_flags);
    if (dirfd < 0) return;

    uint32_t dir_idx = 0;
    int rc = yfl4_arena_add_dir(&w->arena, item->path, item->path_len, &dir_idx);
    if (rc != 0) {
        close(dirfd);
        w->local_err = rc;
        return;
    }

    struct attrlist al;
    memset(&al, 0, sizeof(al));
    al.bitmapcount = ATTR_BIT_MAP_COUNT;
    al.commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_NAME | ATTR_CMN_OBJTYPE;

    yfl4_work_item *local_subs = NULL;
    size_t local_sub_len = 0;
    size_t local_sub_cap = 0;
    uint64_t added_since_report = 0;
    int use_fallback = 0;

    while (!yfl4_check_cancel(s) && w->local_err == 0) {
        int count = getattrlistbulk(dirfd, &al, w->bulk_buf, YFL4_BULK_BUF_SIZE, 0);
        if (count < 0) {
            if (errno == EINTR) continue;
            if (errno == ENOTSUP || errno == EINVAL) {
                use_fallback = 1;
            }
            break;
        }
        if (count == 0) break;

        uint8_t *cur = w->bulk_buf;
        uint8_t *buf_end = w->bulk_buf + YFL4_BULK_BUF_SIZE;
        for (int i = 0; i < count; i++) {
            if (cur + sizeof(uint32_t) > buf_end) break;
            uint32_t rec_len = 0;
            memcpy(&rec_len, cur, sizeof(uint32_t));
            if (rec_len < sizeof(uint32_t) + sizeof(attribute_set_t) || cur + rec_len > buf_end) break;

            uint8_t *rec_end = cur + rec_len;
            uint8_t *field = cur + sizeof(uint32_t);
            attribute_set_t returned;
            memcpy(&returned, field, sizeof(attribute_set_t));
            field += sizeof(attribute_set_t);

            const char *name_ptr = NULL;
            size_t name_len = 0;
            if (returned.commonattr & ATTR_CMN_NAME) {
                if (field + sizeof(attrreference_t) > rec_end) { cur = rec_end; continue; }
                attrreference_t nref;
                memcpy(&nref, field, sizeof(attrreference_t));
                const uint8_t *np = field + nref.attr_dataoffset;
                if (np >= field && np <= rec_end && (size_t)(rec_end - np) >= nref.attr_length) {
                    name_ptr = (const char *)np;
                    name_len = nref.attr_length;
                    while (name_len > 0 && name_ptr[name_len - 1] == '\0') name_len--;
                }
                field += sizeof(attrreference_t);
            }

            int is_dir = 0;
            if (returned.commonattr & ATTR_CMN_OBJTYPE) {
                if (field + sizeof(fsobj_type_t) <= rec_end) {
                    fsobj_type_t otype = 0;
                    memcpy(&otype, field, sizeof(fsobj_type_t));
                    is_dir = (otype == VDIR);
                }
            }

            if (name_ptr && name_len > 0) {
                yfl4_handle_child(
                    w, item->path, item->path_len, dir_idx, item->depth, item->parent_hidden,
                    name_ptr, name_len, is_dir, &local_subs, &local_sub_len, &local_sub_cap, &added_since_report
                );
                if (w->local_err != 0) break;
                if (added_since_report >= 512) {
                    yfl4_maybe_report_progress(s, added_since_report, item->path);
                    added_since_report = 0;
                    if (yfl4_check_cancel(s)) break;
                }
            }
            cur = rec_end;
        }
    }

    if (use_fallback && w->local_err == 0 && !yfl4_check_cancel(s)) {
        yfl4_crawl_dir_readdir_fallback(w, dirfd, item, dir_idx, &local_subs, &local_sub_len, &local_sub_cap, &added_since_report);
    }

    close(dirfd);

    if (added_since_report > 0) {
        yfl4_maybe_report_progress(s, added_since_report, item->path);
    }

    if (local_sub_len > 0) {
        pthread_mutex_lock(&s->qlock);
        for (size_t i = 0; i < local_sub_len; i++) {
            if (atomic_load_explicit(&s->stop_flag, memory_order_relaxed) || w->local_err != 0) {
                free(local_subs[i].path);
                continue;
            }
            if (yfl4_queue_push_locked(s, local_subs[i]) != 0) {
                free(local_subs[i].path);
                w->local_err = -ENOMEM;
            }
        }
        if (s->qlen > 1) {
            pthread_cond_broadcast(&s->qcond);
        } else if (s->qlen == 1) {
            pthread_cond_signal(&s->qcond);
        }
        pthread_mutex_unlock(&s->qlock);
    }
    free(local_subs);
}

static void *yfl4_worker_main(void *arg) {
    yfl4_worker_ctx *w = (yfl4_worker_ctx *)arg;
    yfl4_crawl_shared *s = w->shared;

    /* Run at low CPU & disk I/O priority so UI and Finder never stutter. */
    pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0);
    setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, IOPOL_THROTTLE);

    for (;;) {
        pthread_mutex_lock(&s->qlock);
        while (s->qlen == 0 && !s->done && !atomic_load_explicit(&s->stop_flag, memory_order_relaxed)) {
            if (s->active_workers == 0) {
                s->done = 1;
                pthread_cond_broadcast(&s->qcond);
                break;
            }
            pthread_cond_wait(&s->qcond, &s->qlock);
        }
        if (s->qlen == 0 || atomic_load_explicit(&s->stop_flag, memory_order_relaxed)) {
            if (atomic_load_explicit(&s->stop_flag, memory_order_relaxed)) {
                pthread_cond_broadcast(&s->qcond);
            }
            pthread_mutex_unlock(&s->qlock);
            break;
        }
        yfl4_work_item item = s->queue[--s->qlen];
        s->active_workers++;
        pthread_mutex_unlock(&s->qlock);

        yfl4_process_dir(w, &item);
        free(item.path);

        pthread_mutex_lock(&s->qlock);
        s->active_workers--;
        if (w->local_err != 0 && s->error_code == 0) {
            s->error_code = w->local_err;
            atomic_store_explicit(&s->stop_flag, 1, memory_order_relaxed);
            pthread_cond_broadcast(&s->qcond);
        } else if (atomic_load_explicit(&s->stop_flag, memory_order_relaxed)) {
            pthread_cond_broadcast(&s->qcond);
        } else if (s->qlen == 0 && s->active_workers == 0) {
            s->done = 1;
            pthread_cond_broadcast(&s->qcond);
        }
        pthread_mutex_unlock(&s->qlock);
    }
    return NULL;
}

static int yfl4_serialize_single_or_workers(
    yfl4_worker_ctx *workers,
    size_t worker_count,
    int show_hidden,
    int is_completed,
    double last_updated_at,
    YFL4RawBuffer *out_buf
) {
    uint64_t total_dirs = 0;
    uint64_t total_dir_bytes = 0;
    uint64_t total_entries = 0;
    uint64_t total_name_bytes = 0;

    for (size_t i = 0; i < worker_count; i++) {
        total_dirs += workers[i].arena.dir_offsets.len;
        total_dir_bytes += workers[i].arena.dir_arena.len;
        total_entries += workers[i].arena.entries.len;
        total_name_bytes += workers[i].arena.name_arena.len;
    }

    if (total_dirs >= UINT32_MAX || total_entries >= UINT32_MAX || total_name_bytes >= UINT32_MAX) {
        return -EOVERFLOW;
    }

    uint64_t dir_offsets_off = yfl4_align8(sizeof(YFL4Header));
    uint64_t dir_offsets_sz  = (total_dirs + 1ull) * sizeof(uint64_t);
    uint64_t dir_arena_off   = yfl4_align8(dir_offsets_off + dir_offsets_sz);
    uint64_t entries_off     = yfl4_align8(dir_arena_off + total_dir_bytes);
    uint64_t entries_sz      = total_entries * sizeof(YFL4Entry);
    uint64_t name_arena_off  = yfl4_align8(entries_off + entries_sz);
    uint64_t total_size      = yfl4_align8(name_arena_off + total_name_bytes);

    if (total_size > SIZE_MAX) return -ENOMEM;
    uint8_t *blob = (uint8_t *)calloc(1, (size_t)total_size);
    if (!blob) return -ENOMEM;

    YFL4Header hdr;
    memset(&hdr, 0, sizeof(hdr));
    hdr.magic = YFL4_MAGIC;
    hdr.version = YFL4_VERSION;
    hdr.flags = (show_hidden ? YFL4_HDR_FLAG_SHOW_HIDDEN : 0u) |
                (is_completed ? YFL4_HDR_FLAG_COMPLETED : 0u);
    hdr.lastUpdatedAt = last_updated_at;
    hdr.dirCount = (uint32_t)total_dirs;
    hdr.entryCount = (uint32_t)total_entries;
    hdr.dirOffsetsOff = dir_offsets_off;
    hdr.dirArenaOff = dir_arena_off;
    hdr.dirArenaLen = total_dir_bytes;
    hdr.entriesOff = entries_off;
    hdr.nameArenaOff = name_arena_off;
    hdr.nameArenaLen = total_name_bytes;
    hdr.totalFileSize = total_size;
    memcpy(blob, &hdr, sizeof(hdr));

    uint64_t *dst_dir_offsets = (uint64_t *)(blob + dir_offsets_off);
    uint8_t  *dst_dir_arena   = blob + dir_arena_off;
    YFL4Entry *dst_entries    = (YFL4Entry *)(blob + entries_off);
    uint8_t  *dst_name_arena  = blob + name_arena_off;

    uint32_t dir_base = 0;
    uint64_t dir_byte_base = 0;
    uint32_t entry_base = 0;
    uint32_t name_byte_base = 0;

    for (size_t i = 0; i < worker_count; i++) {
        yfl4_worker_arena *a = &workers[i].arena;
        for (size_t d = 0; d < a->dir_offsets.len; d++) {
            dst_dir_offsets[dir_base + d] = dir_byte_base + a->dir_offsets.data[d];
        }
        if (a->dir_arena.len > 0) {
            memcpy(dst_dir_arena + dir_byte_base, a->dir_arena.data, a->dir_arena.len);
        }
        if (a->name_arena.len > 0) {
            memcpy(dst_name_arena + name_byte_base, a->name_arena.data, a->name_arena.len);
        }
        for (size_t e = 0; e < a->entries.len; e++) {
            YFL4Entry ent = a->entries.data[e];
            ent.parentIdx += dir_base;
            ent.nameOff += name_byte_base;
            dst_entries[entry_base + e] = ent;
        }
        dir_base += (uint32_t)a->dir_offsets.len;
        dir_byte_base += a->dir_arena.len;
        entry_base += (uint32_t)a->entries.len;
        name_byte_base += (uint32_t)a->name_arena.len;
    }
    dst_dir_offsets[total_dirs] = total_dir_bytes;

    out_buf->data = blob;
    out_buf->size = (size_t)total_size;
    out_buf->dirCount = (uint32_t)total_dirs;
    out_buf->entryCount = (uint32_t)total_entries;
    out_buf->wasCancelled = 0;
    return 0;
}

int yuan_yfl4_crawl_root(
    const char *root_path,
    int show_hidden,
    int worker_count,
    const char *const *excluded_prefixes,
    size_t excluded_count,
    yfl4_cancel_fn is_cancelled,
    yfl4_progress_fn on_progress,
    void *ctx,
    YFL4RawBuffer *out_buf
) {
    if (!root_path || !out_buf) return -EINVAL;
    memset(out_buf, 0, sizeof(*out_buf));

    size_t root_len = yfl4_strip_trailing_slash(root_path, strlen(root_path));
    if (root_len == 0) return -EINVAL;

    char *norm_root = (char *)malloc(root_len + 1);
    if (!norm_root) return -ENOMEM;
    memcpy(norm_root, root_path, root_len);
    norm_root[root_len] = '\0';

    if (worker_count <= 0) {
        long ncpu = sysconf(_SC_NPROCESSORS_ONLN);
        if (ncpu < 2) ncpu = 2;
        if (ncpu > 6) ncpu = 6;
        worker_count = (int)ncpu;
    } else if (worker_count > 8) {
        worker_count = 8;
    }

    yfl4_crawl_shared shared;
    memset(&shared, 0, sizeof(shared));
    pthread_mutex_init(&shared.qlock, NULL);
    pthread_cond_init(&shared.qcond, NULL);
    shared.show_hidden = show_hidden;
    shared.allow_pruned_root = yfl4_should_skip_abs_path(norm_root, root_len);
    shared.excluded_prefixes = excluded_prefixes;
    shared.excluded_count = excluded_count;
    shared.is_cancelled = is_cancelled;
    shared.on_progress = on_progress;
    shared.cb_ctx = ctx;
    atomic_init(&shared.scanned_count, 0);
    atomic_init(&shared.last_report_ms, yfl4_monotonic_ms());
    atomic_init(&shared.stop_flag, 0);

    yfl4_work_item root_item;
    root_item.path = norm_root;
    root_item.path_len = (uint32_t)root_len;
    root_item.depth = 0;
    root_item.is_root = 1;
    root_item.parent_hidden = 0;

    yfl4_worker_ctx *workers = (yfl4_worker_ctx *)calloc((size_t)worker_count, sizeof(yfl4_worker_ctx));
    pthread_t *threads = (pthread_t *)calloc((size_t)worker_count, sizeof(pthread_t));
    if (!workers || !threads) {
        free(norm_root);
        free(workers);
        free(threads);
        pthread_mutex_destroy(&shared.qlock);
        pthread_cond_destroy(&shared.qcond);
        return -ENOMEM;
    }

    for (int i = 0; i < worker_count; i++) {
        workers[i].shared = &shared;
        workers[i].bulk_buf = (uint8_t *)malloc(YFL4_BULK_BUF_SIZE);
        if (!workers[i].bulk_buf) {
            for (int j = 0; j < i; j++) free(workers[j].bulk_buf);
            free(norm_root);
            free(workers);
            free(threads);
            pthread_mutex_destroy(&shared.qlock);
            pthread_cond_destroy(&shared.qcond);
            return -ENOMEM;
        }
    }

    /* Emit the root directory itself as an entry under its parent (unless "/"). */
    if (!(root_len == 1 && norm_root[0] == '/')) {
        size_t slash = root_len;
        while (slash > 0 && norm_root[slash - 1] != '/') slash--;
        const char *rname = norm_root + slash;
        size_t rname_len = root_len - slash;
        const char *rparent = (slash <= 1) ? "/" : norm_root;
        size_t rparent_len = (slash <= 1) ? 1 : (slash - 1);
        int hidden = (rname_len > 0 && rname[0] == '.') || yfl4_path_is_hidden(rparent, rparent_len);
        if (show_hidden || !hidden) {
            uint32_t p_idx = 0;
            if (yfl4_arena_add_dir(&workers[0].arena, rparent, rparent_len, &p_idx) == 0) {
                uint8_t rflags = YFL4_FLAG_IS_DIR;
                if (hidden) rflags |= YFL4_FLAG_IS_HIDDEN;
                if (yfl4_has_non_ascii((const uint8_t *)rname, rname_len)) rflags |= YFL4_FLAG_NON_ASCII;
                if (yfl4_is_bundle_name(rname, rname_len)) rflags |= YFL4_FLAG_IS_BUNDLE;
                yfl4_arena_add_entry(&workers[0].arena, p_idx, rname, rname_len, rflags);
                atomic_fetch_add_explicit(&shared.scanned_count, 1, memory_order_relaxed);
            }
        }
    }

    pthread_mutex_lock(&shared.qlock);
    int push_rc = yfl4_queue_push_locked(&shared, root_item);
    pthread_mutex_unlock(&shared.qlock);

    if (push_rc != 0) {
        free(root_item.path);
        free(shared.queue);
        pthread_mutex_destroy(&shared.qlock);
        pthread_cond_destroy(&shared.qcond);
        for (int i = 0; i < worker_count; i++) {
            free(workers[i].bulk_buf);
            yfl4_arena_free(&workers[i].arena);
        }
        free(workers);
        free(threads);
        return -ENOMEM;
    }

    int spawned = 0;
    for (int i = 0; i < worker_count; i++) {
        if (pthread_create(&threads[spawned], NULL, yfl4_worker_main, &workers[i]) == 0) {
            spawned++;
        }
    }
    if (spawned == 0) {
        yfl4_worker_main(&workers[0]);
    } else {
        for (int i = 0; i < spawned; i++) {
            pthread_join(threads[i], NULL);
        }
    }

    int cancelled = atomic_load_explicit(&shared.stop_flag, memory_order_relaxed) ||
                    (is_cancelled && is_cancelled(ctx));
    int rc = shared.error_code;

    for (size_t i = 0; i < shared.qlen; i++) free(shared.queue[i].path);
    free(shared.queue);
    pthread_mutex_destroy(&shared.qlock);
    pthread_cond_destroy(&shared.qcond);

    if (rc == 0) {
        double now = (double)time(NULL);
        rc = yfl4_serialize_single_or_workers(workers, (size_t)worker_count, show_hidden, !cancelled, now, out_buf);
        if (rc == 0) out_buf->wasCancelled = cancelled ? 1 : 0;
    }

    for (int i = 0; i < worker_count; i++) {
        free(workers[i].bulk_buf);
        yfl4_arena_free(&workers[i].arena);
    }
    free(workers);
    free(threads);
    return rc;
}

/* ============================================================================
 * Validation, Merge, Atomic Write & Free
 * ============================================================================ */

void yuan_yfl4_free_buffer(YFL4RawBuffer *buf) {
    if (!buf) return;
    free(buf->data);
    memset(buf, 0, sizeof(*buf));
}

int yuan_yfl4_validate_blob(const uint8_t *data, size_t size, YFL4Header *out_header) {
    if (!data || size < sizeof(YFL4Header)) return -1;
    if ((((uintptr_t)data) & 7u) != 0) return -1;
    YFL4Header hdr;
    memcpy(&hdr, data, sizeof(hdr));
    if (hdr.magic != YFL4_MAGIC || hdr.version != YFL4_VERSION) return -1;
    if (hdr.totalFileSize != size) return -1;
    if (hdr.dirCount > 20000000u || hdr.entryCount > 60000000u) return -1;

    uint64_t dir_off_end = 0;
    uint64_t dir_off_bytes = ((uint64_t)hdr.dirCount + 1ull) * sizeof(uint64_t);
    if (hdr.dirOffsetsOff < sizeof(YFL4Header) || hdr.dirOffsetsOff > size || dir_off_bytes > size - hdr.dirOffsetsOff) return -1;
    if ((hdr.dirOffsetsOff & 7u) != 0) return -1;
    dir_off_end = hdr.dirOffsetsOff + dir_off_bytes;

    if (hdr.dirArenaOff < dir_off_end || hdr.dirArenaOff > size || hdr.dirArenaLen > size - hdr.dirArenaOff) return -1;
    uint64_t entries_bytes = (uint64_t)hdr.entryCount * sizeof(YFL4Entry);
    if (hdr.entriesOff < hdr.dirArenaOff + hdr.dirArenaLen || hdr.entriesOff > size || entries_bytes > size - hdr.entriesOff) return -1;
    if ((hdr.entriesOff & 3u) != 0) return -1;
    if (hdr.nameArenaOff < hdr.entriesOff + entries_bytes || hdr.nameArenaOff > size || hdr.nameArenaLen > size - hdr.nameArenaOff) return -1;

    const uint64_t *dir_offs = (const uint64_t *)(data + hdr.dirOffsetsOff);
    for (uint32_t i = 0; i <= hdr.dirCount; i++) {
        if (dir_offs[i] > hdr.dirArenaLen) return -1;
        if (i > 0 && dir_offs[i] < dir_offs[i - 1]) return -1;
    }

    const YFL4Entry *ents = (const YFL4Entry *)(data + hdr.entriesOff);
    for (uint32_t i = 0; i < hdr.entryCount; i++) {
        if (ents[i].parentIdx >= hdr.dirCount) return -1;
        if ((uint64_t)ents[i].nameOff + (uint64_t)ents[i].nameLen > hdr.nameArenaLen) return -1;
    }

    if (out_header) *out_header = hdr;
    return 0;
}

/* Open-addressed hash table for directory deduplication during merge. */
typedef struct {
    uint64_t hash;
    uint32_t dir_idx; /* UINT32_MAX = empty */
    uint8_t  blob_seen_count;
} yfl4_dir_slot;

typedef struct {
    uint64_t hash;
    uint32_t parent_idx;
    uint32_t name_off;
    uint16_t name_len;
    uint8_t  occupied;
} yfl4_ent_slot;

static int yfl4_dirmap_find_or_insert(
    yfl4_dir_slot **slots_io,
    size_t *cap_io,
    size_t *used_io,
    const yfl4_u64_vec *dir_offsets,
    const yfl4_byte_vec *dir_arena,
    const uint8_t *path,
    size_t path_len,
    uint32_t *out_idx,
    int *out_existed
) {
    if ((*used_io + 1) * 10 >= (*cap_io) * 7) {
        size_t ncap = (*cap_io) ? (*cap_io * 2) : 1024;
        yfl4_dir_slot *ns = (yfl4_dir_slot *)malloc(ncap * sizeof(yfl4_dir_slot));
        if (!ns) return -ENOMEM;
        for (size_t i = 0; i < ncap; i++) { ns[i].hash = 0; ns[i].dir_idx = UINT32_MAX; ns[i].blob_seen_count = 0; }
        size_t mask = ncap - 1;
        for (size_t i = 0; i < *cap_io; i++) {
            if ((*slots_io)[i].dir_idx == UINT32_MAX) continue;
            size_t pos = (size_t)((*slots_io)[i].hash & mask);
            while (ns[pos].dir_idx != UINT32_MAX) pos = (pos + 1) & mask;
            ns[pos] = (*slots_io)[i];
        }
        free(*slots_io);
        *slots_io = ns;
        *cap_io = ncap;
    }

    uint64_t h = yfl4_fnv1a(path, path_len);
    size_t mask = (*cap_io) - 1;
    size_t pos = (size_t)(h & mask);
    yfl4_dir_slot *slots = *slots_io;

    while (slots[pos].dir_idx != UINT32_MAX) {
        if (slots[pos].hash == h) {
            uint32_t di = slots[pos].dir_idx;
            uint64_t d0 = dir_offsets->data[di];
            uint64_t d1 = (di + 1 < dir_offsets->len) ? dir_offsets->data[di + 1] : (uint64_t)dir_arena->len;
            if ((size_t)(d1 - d0) == path_len && memcmp(dir_arena->data + d0, path, path_len) == 0) {
                *out_idx = di;
                *out_existed = 1;
                if (slots[pos].blob_seen_count < 255) slots[pos].blob_seen_count++;
                return 0;
            }
        }
        pos = (pos + 1) & mask;
    }
    *out_existed = 0;
    return 0; /* Caller inserts after allocating dir_idx */
}

static void yfl4_dirmap_insert_known(
    yfl4_dir_slot *slots,
    size_t cap,
    uint64_t h,
    uint32_t dir_idx
) {
    size_t mask = cap - 1;
    size_t pos = (size_t)(h & mask);
    while (slots[pos].dir_idx != UINT32_MAX) pos = (pos + 1) & mask;
    slots[pos].hash = h;
    slots[pos].dir_idx = dir_idx;
    slots[pos].blob_seen_count = 1;
}

static int yfl4_entmap_insert_unique(
    yfl4_ent_slot **slots_io,
    size_t *cap_io,
    size_t *used_io,
    const yfl4_byte_vec *name_arena,
    uint32_t parent_idx,
    const uint8_t *name,
    uint16_t name_len,
    uint32_t name_off
) {
    if ((*used_io + 1) * 10 >= (*cap_io) * 7) {
        size_t ncap = (*cap_io) ? (*cap_io * 2) : 4096;
        yfl4_ent_slot *ns = (yfl4_ent_slot *)calloc(ncap, sizeof(yfl4_ent_slot));
        if (!ns) return -ENOMEM;
        size_t mask = ncap - 1;
        for (size_t i = 0; i < *cap_io; i++) {
            if (!(*slots_io)[i].occupied) continue;
            size_t pos = (size_t)((*slots_io)[i].hash & mask);
            while (ns[pos].occupied) pos = (pos + 1) & mask;
            ns[pos] = (*slots_io)[i];
        }
        free(*slots_io);
        *slots_io = ns;
        *cap_io = ncap;
    }

    uint64_t h = yfl4_fnv1a(name, name_len) ^ ((uint64_t)parent_idx * 0x9e3779b97f4a7c15ull);
    size_t mask = (*cap_io) - 1;
    size_t pos = (size_t)(h & mask);
    yfl4_ent_slot *slots = *slots_io;
    while (slots[pos].occupied) {
        if (slots[pos].hash == h &&
            slots[pos].parent_idx == parent_idx &&
            slots[pos].name_len == name_len &&
            memcmp(name_arena->data + slots[pos].name_off, name, name_len) == 0) {
            return 0; /* Duplicate */
        }
        pos = (pos + 1) & mask;
    }
    slots[pos].hash = h;
    slots[pos].parent_idx = parent_idx;
    slots[pos].name_off = name_off;
    slots[pos].name_len = name_len;
    slots[pos].occupied = 1;
    (*used_io)++;
    return 1; /* Inserted */
}

int yuan_yfl4_merge_blobs(
    const uint8_t *const *blobs,
    const size_t *sizes,
    size_t count,
    int show_hidden,
    int is_completed,
    double last_updated_at,
    YFL4RawBuffer *out_buf
) {
    if (!out_buf) return -EINVAL;
    memset(out_buf, 0, sizeof(*out_buf));

    yfl4_worker_ctx merged;
    memset(&merged, 0, sizeof(merged));

    yfl4_dir_slot *dslots = NULL;
    size_t dcap = 0, dused = 0;

    yfl4_ent_slot *eslots = NULL;
    size_t ecap = 0, eused = 0;

    /* Pre-allocate dir-shared bitmap for fast duplicate checks only when count > 1. */
    uint8_t *shared_dir_flags = NULL;
    size_t shared_cap = 0;
    int rc = 0;

    for (size_t bi = 0; bi < count && rc == 0; bi++) {
        if (!blobs || !sizes || !blobs[bi] || sizes[bi] == 0) continue;
        YFL4Header hdr;
        if (yuan_yfl4_validate_blob(blobs[bi], sizes[bi], &hdr) != 0) continue;
        if (hdr.dirCount == 0 && hdr.entryCount == 0) continue;

        const uint64_t *src_doffs = (const uint64_t *)(blobs[bi] + hdr.dirOffsetsOff);
        const uint8_t  *src_darena = blobs[bi] + hdr.dirArenaOff;
        const YFL4Entry *src_ents = (const YFL4Entry *)(blobs[bi] + hdr.entriesOff);
        const uint8_t  *src_narena = blobs[bi] + hdr.nameArenaOff;

        uint32_t *dir_remap = (uint32_t *)malloc((hdr.dirCount ? hdr.dirCount : 1) * sizeof(uint32_t));
        if (!dir_remap) { rc = -ENOMEM; break; }

        for (uint32_t d = 0; d < hdr.dirCount; d++) {
            uint64_t o0 = src_doffs[d];
            uint64_t o1 = src_doffs[d + 1];
            const uint8_t *dp = src_darena + o0;
            size_t dl = (size_t)(o1 - o0);
            uint32_t mapped_idx = 0;
            int existed = 0;
            rc = yfl4_dirmap_find_or_insert(&dslots, &dcap, &dused, &merged.arena.dir_offsets, &merged.arena.dir_arena, dp, dl, &mapped_idx, &existed);
            if (rc != 0) break;
            if (!existed) {
                rc = yfl4_arena_add_dir(&merged.arena, (const char *)dp, dl, &mapped_idx);
                if (rc != 0) break;
                yfl4_dirmap_insert_known(dslots, dcap, yfl4_fnv1a(dp, dl), mapped_idx);
                dused++;
                if (count > 1) {
                    if (mapped_idx >= shared_cap) {
                        size_t nsc = shared_cap ? shared_cap * 2 : 1024;
                        while (nsc <= mapped_idx) nsc *= 2;
                        uint8_t *nf = (uint8_t *)realloc(shared_dir_flags, nsc);
                        if (!nf) { rc = -ENOMEM; break; }
                        memset(nf + shared_cap, 0, nsc - shared_cap);
                        shared_dir_flags = nf;
                        shared_cap = nsc;
                    }
                    shared_dir_flags[mapped_idx] = 0;
                }
            } else if (count > 1 && mapped_idx < shared_cap) {
                /* This directory already appeared in an earlier blob -> mark for dedup (1 = needs indexing). */
                if (shared_dir_flags[mapped_idx] == 0) {
                    shared_dir_flags[mapped_idx] = 1;
                }
            }
            dir_remap[d] = mapped_idx;
        }

        if (rc == 0 && count > 1 && bi > 0) {
            /* Index existing entries for any directory that just transitioned to shared (flag == 1). */
            int any_newly_shared = 0;
            for (uint32_t d = 0; d < hdr.dirCount; d++) {
                uint32_t md = dir_remap[d];
                if (md < shared_cap && shared_dir_flags[md] == 1) { any_newly_shared = 1; break; }
            }
            if (any_newly_shared) {
                for (size_t ei = 0; ei < merged.arena.entries.len; ei++) {
                    YFL4Entry ex = merged.arena.entries.data[ei];
                    if (ex.parentIdx < shared_cap && shared_dir_flags[ex.parentIdx] == 1) {
                        int ins_rc = yfl4_entmap_insert_unique(
                            &eslots, &ecap, &eused, &merged.arena.name_arena,
                            ex.parentIdx, merged.arena.name_arena.data + ex.nameOff, ex.nameLen, ex.nameOff
                        );
                        if (ins_rc < 0) { rc = ins_rc; break; }
                    }
                }
                for (uint32_t d = 0; d < hdr.dirCount; d++) {
                    uint32_t md = dir_remap[d];
                    if (md < shared_cap && shared_dir_flags[md] == 1) {
                        shared_dir_flags[md] = 2;
                    }
                }
            }
        }

        if (rc == 0) {
            for (uint32_t e = 0; e < hdr.entryCount; e++) {
                YFL4Entry se = src_ents[e];
                if (se.nameLen == 0) continue;
                if (se.parentIdx >= hdr.dirCount) continue;
                if ((uint64_t)se.nameOff + (uint64_t)se.nameLen > hdr.nameArenaLen) continue;
                uint32_t new_parent = dir_remap[se.parentIdx];
                const uint8_t *name_ptr = src_narena + se.nameOff;
                if (count > 1 && new_parent < shared_cap && shared_dir_flags[new_parent]) {
                    uint32_t future_off = (uint32_t)merged.arena.name_arena.len;
                    /* Insert into name arena only if unique; probe against existing name_arena first. */
                    int ins_rc = yfl4_entmap_insert_unique(
                        &eslots, &ecap, &eused, &merged.arena.name_arena,
                        new_parent, name_ptr, se.nameLen, future_off
                    );
                    if (ins_rc < 0) { rc = ins_rc; break; }
                    if (ins_rc == 0) continue; /* Duplicate skipped */
                }
                rc = yfl4_arena_add_entry(&merged.arena, new_parent, (const char *)name_ptr, se.nameLen, se.flags);
                if (rc != 0) break;
            }
        }
        free(dir_remap);
    }

    free(dslots);
    free(eslots);
    free(shared_dir_flags);

    if (rc == 0) {
        rc = yfl4_serialize_single_or_workers(&merged, 1, show_hidden, is_completed, last_updated_at, out_buf);
    }
    yfl4_arena_free(&merged.arena);
    return rc;
}

int yuan_yfl4_write_atomic(const char *final_path, const uint8_t *data, size_t size) {
    if (!final_path || (!data && size > 0)) return -EINVAL;
    static _Atomic uint64_t g_seq = 0;
    uint64_t seq = atomic_fetch_add_explicit(&g_seq, 1, memory_order_relaxed);
    size_t plen = strlen(final_path);
    char *tmp_path = (char *)malloc(plen + 64);
    if (!tmp_path) return -ENOMEM;
    snprintf(tmp_path, plen + 64, "%s.tmp.%d.%llu", final_path, (int)getpid(), (unsigned long long)seq);

    int fd = open(tmp_path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (fd < 0) {
        int e = -errno;
        free(tmp_path);
        return e;
    }

    size_t written = 0;
    int rc = 0;
    while (written < size) {
        size_t chunk = size - written;
        if (chunk > (16u << 20)) chunk = (16u << 20);
        ssize_t n = write(fd, data + written, chunk);
        if (n < 0) {
            if (errno == EINTR) continue;
            rc = -errno;
            break;
        }
        written += (size_t)n;
    }
    close(fd);
    if (rc == 0) {
        if (rename(tmp_path, final_path) != 0) {
            rc = -errno;
            unlink(tmp_path);
        }
    } else {
        unlink(tmp_path);
    }
    free(tmp_path);
    return rc;
}

/* ============================================================================
 * High-Speed Contiguous C Search over YFL4 Blob
 * ============================================================================ */

static inline int yfl4_contains_ci(const uint8_t *hay, size_t hlen, const uint8_t *needle, size_t nlen) {
    if (nlen == 0) return 1;
    if (nlen > hlen) return 0;
    uint8_t first = needle[0];
    size_t limit = hlen - nlen;
    for (size_t i = 0; i <= limit; i++) {
        if (g_ascii_lower[hay[i]] == first) {
            size_t j = 1;
            while (j < nlen && g_ascii_lower[hay[i + j]] == needle[j]) j++;
            if (j == nlen) return 1;
        }
    }
    return 0;
}

static inline int yfl4_equals_ci(const uint8_t *a, size_t alen, const uint8_t *b, size_t blen) {
    if (alen != blen) return 0;
    for (size_t i = 0; i < alen; i++) {
        if (g_ascii_lower[a[i]] != b[i]) return 0;
    }
    return 1;
}

static inline int yfl4_prefix_ci(const uint8_t *hay, size_t hlen, const uint8_t *needle, size_t nlen) {
    if (nlen > hlen) return 0;
    for (size_t i = 0; i < nlen; i++) {
        if (g_ascii_lower[hay[i]] != needle[i]) return 0;
    }
    return 1;
}

static inline int yfl4_subseq_ci(const uint8_t *hay, size_t hlen, const uint8_t *needle, size_t nlen) {
    size_t ni = 0;
    for (size_t hi = 0; hi < hlen && ni < nlen; hi++) {
        if (g_ascii_lower[hay[hi]] == needle[ni]) ni++;
    }
    return (ni == nlen);
}

static inline int yfl4_hit_better(YFL4SearchHit a, YFL4SearchHit b) {
    if (a.inPreferred != b.inPreferred) return a.inPreferred > b.inPreferred;
    if (a.score != b.score) return a.score > b.score;
    return a.entryIdx < b.entryIdx;
}

static void yfl4_topk_insert(YFL4SearchHit *hits, size_t *count, size_t max_hits, YFL4SearchHit candidate) {
    if (max_hits == 0) return;
    if (*count < max_hits) {
        size_t i = (*count)++;
        hits[i] = candidate;
        while (i > 0 && yfl4_hit_better(hits[i], hits[i - 1])) {
            YFL4SearchHit tmp = hits[i];
            hits[i] = hits[i - 1];
            hits[i - 1] = tmp;
            i--;
        }
        return;
    }
    if (!yfl4_hit_better(candidate, hits[max_hits - 1])) return;
    size_t i = max_hits - 1;
    hits[i] = candidate;
    while (i > 0 && yfl4_hit_better(hits[i], hits[i - 1])) {
        YFL4SearchHit tmp = hits[i];
        hits[i] = hits[i - 1];
        hits[i - 1] = tmp;
        i--;
    }
}

static int yfl4_joined_path_contains_ci(
    const uint8_t *dp, size_t dl,
    const uint8_t *np, size_t nl,
    const uint8_t *needle, size_t nlen
) {
    int need_slash = !(dl == 1 && dp[0] == '/');
    size_t total = dl + (need_slash ? 1u : 0u) + nl;
    if (nlen > total) return 0;
    uint8_t stack_buf[4096];
    uint8_t *buf = stack_buf;
    if (total > sizeof(stack_buf)) {
        buf = (uint8_t *)malloc(total);
        if (!buf) return 0;
    }
    memcpy(buf, dp, dl);
    size_t pos = dl;
    if (need_slash) buf[pos++] = '/';
    memcpy(buf + pos, np, nl);
    int found = yfl4_contains_ci(buf, total, needle, nlen);
    if (buf != stack_buf) free(buf);
    return found;
}

static int yfl4_extra_tokens_match(
    const char *const *tokens,
    const size_t *token_lens,
    size_t token_count,
    const uint8_t *dp, size_t dl,
    const uint8_t *np, size_t nl
) {
    for (size_t t = 8; t < token_count; t++) {
        size_t tl = token_lens[t];
        if (tl == 0) continue;
        uint8_t stack_tok[256];
        uint8_t *tb = stack_tok;
        if (tl > sizeof(stack_tok)) {
            tb = (uint8_t *)malloc(tl);
            if (!tb) return 0;
        }
        int has_slash = 0;
        for (size_t k = 0; k < tl; k++) {
            uint8_t ch = g_ascii_lower[(uint8_t)tokens[t][k]];
            tb[k] = ch;
            if (ch == '/') has_slash = 1;
        }
        int ok = yfl4_contains_ci(np, nl, tb, tl)
            || yfl4_contains_ci(dp, dl, tb, tl)
            || (has_slash && yfl4_joined_path_contains_ci(dp, dl, np, nl, tb, tl))
            || (tl >= 2 && yfl4_subseq_ci(np, nl, tb, tl));
        if (tb != stack_tok) free(tb);
        if (!ok) return 0;
    }
    return 1;
}

size_t yuan_yfl4_search(
    const uint8_t *blob,
    size_t blob_size,
    const char *const *tokens,
    const size_t *token_lens,
    const uint8_t *token_is_ascii_alpha,
    size_t token_count,
    const char *preferred_root,
    size_t preferred_root_len,
    int show_hidden,
    YFL4SearchHit *out_hits,
    size_t max_hits,
    uint32_t *out_pinyin_candidates,
    size_t max_pinyin_candidates,
    size_t *out_pinyin_count
) {
    if (out_pinyin_count) *out_pinyin_count = 0;
    if (!blob || !tokens || !token_lens || token_count == 0) return 0;

    YFL4Header hdr;
    if (yuan_yfl4_validate_blob(blob, blob_size, &hdr) != 0) return 0;
    if (hdr.dirCount == 0 || hdr.entryCount == 0) return 0;

    /* Prepare lowercased token copies (support up to 8 tokens in bitmask fast path). */
    size_t nt = token_count > 8 ? 8 : token_count;
    uint8_t *tok_bufs[8];
    size_t   tok_lens[8];
    uint8_t  tok_has_slash[8];
    int      any_ascii_alpha = 0;
    for (size_t t = 0; t < nt; t++) {
        size_t tl = token_lens[t];
        tok_lens[t] = tl;
        tok_has_slash[t] = 0;
        tok_bufs[t] = (uint8_t *)malloc(tl ? tl : 1);
        if (!tok_bufs[t]) {
            for (size_t k = 0; k < t; k++) free(tok_bufs[k]);
            return 0;
        }
        for (size_t i = 0; i < tl; i++) {
            uint8_t ch = g_ascii_lower[(uint8_t)tokens[t][i]];
            tok_bufs[t][i] = ch;
            if (ch == '/') tok_has_slash[t] = 1;
        }
        if (token_is_ascii_alpha && token_is_ascii_alpha[t]) any_ascii_alpha = 1;
    }

    size_t pref_len = (preferred_root && preferred_root_len > 0)
        ? yfl4_strip_trailing_slash(preferred_root, preferred_root_len)
        : 0;

    const uint64_t *dir_offs = (const uint64_t *)(blob + hdr.dirOffsetsOff);
    const uint8_t  *dir_arena = blob + hdr.dirArenaOff;
    const YFL4Entry *entries = (const YFL4Entry *)(blob + hdr.entriesOff);
    const uint8_t  *name_arena = blob + hdr.nameArenaOff;

    /* Per-directory precomputed metadata:
     * low 8 bits: token match bitmask
     * bit 8: DIR_IN_PREFERRED
     * bit 9: DIR_IS_HIDDEN
     * bit 10: DIR_HAS_NON_ASCII
     */
    uint16_t *dir_meta = (uint16_t *)calloc(hdr.dirCount, sizeof(uint16_t));
    if (!dir_meta) {
        for (size_t k = 0; k < nt; k++) free(tok_bufs[k]);
        return 0;
    }

    const uint16_t all_tok_mask = (uint16_t)((1u << nt) - 1u);
    uint16_t ascii_alpha_mask = 0;
    for (size_t t = 0; t < nt; t++) {
        if (token_is_ascii_alpha && token_is_ascii_alpha[t]) {
            ascii_alpha_mask |= (uint16_t)(1u << t);
        }
    }
    int extra_tokens_all_alpha = 1;
    for (size_t t = 8; t < token_count; t++) {
        if (!token_is_ascii_alpha || !token_is_ascii_alpha[t]) {
            extra_tokens_all_alpha = 0;
            break;
        }
    }
    for (uint32_t d = 0; d < hdr.dirCount; d++) {
        uint64_t o0 = dir_offs[d];
        uint64_t o1 = dir_offs[d + 1];
        const uint8_t *dp = dir_arena + o0;
        size_t dl = (size_t)(o1 - o0);
        uint16_t m = 0;
        if (!show_hidden && yfl4_path_is_hidden((const char *)dp, dl)) {
            m |= (1u << 9);
            dir_meta[d] = m;
            continue;
        }
        if (pref_len > 0) {
            if (pref_len == 1 && preferred_root[0] == '/') {
                m |= (1u << 8);
            } else if ((dl == pref_len && memcmp(dp, preferred_root, pref_len) == 0) ||
                       (dl > pref_len && dp[pref_len] == '/' && memcmp(dp, preferred_root, pref_len) == 0)) {
                m |= (1u << 8);
            }
        }
        if (any_ascii_alpha && yfl4_has_non_ascii(dp, dl)) {
            m |= (1u << 10);
        }
        for (size_t t = 0; t < nt; t++) {
            if (yfl4_contains_ci(dp, dl, tok_bufs[t], tok_lens[t])) {
                m |= (uint16_t)(1u << t);
            }
        }
        dir_meta[d] = m;
    }

    size_t hit_count = 0;
    size_t py_count = 0;
    size_t py_nonpref_cursor = 0;
    uint8_t *py_is_pref = NULL;
    if (any_ascii_alpha && out_pinyin_candidates && max_pinyin_candidates > 0) {
        py_is_pref = (uint8_t *)calloc(max_pinyin_candidates, sizeof(uint8_t));
    }
    int is_single = (nt == 1);
    const uint8_t *single_tok = tok_bufs[0];
    size_t single_len = tok_lens[0];

    for (uint32_t i = 0; i < hdr.entryCount; i++) {
        YFL4Entry e = entries[i];
        if (!show_hidden && (e.flags & YFL4_FLAG_IS_HIDDEN)) continue;
        if (e.parentIdx >= hdr.dirCount) continue;
        uint16_t dm = dir_meta[e.parentIdx];
        if (dm & (1u << 9)) continue; /* hidden dir */
        if ((uint64_t)e.nameOff + (uint64_t)e.nameLen > hdr.nameArenaLen) continue;

        uint64_t do0 = dir_offs[e.parentIdx];
        uint64_t do1 = dir_offs[e.parentIdx + 1];
        const uint8_t *dp = dir_arena + do0;
        size_t dl = (size_t)(do1 - do0);
        const uint8_t *np = name_arena + e.nameOff;
        size_t nl = e.nameLen;
        uint8_t in_pref = (dm & (1u << 8)) ? 1 : 0;

        uint16_t dir_tok_mask = dm & 0x00FFu;
        uint16_t matched_mask = dir_tok_mask;
        int name_exact = 0;
        int name_prefix = 0;
        int name_substr_count = 0;
        int used_subseq = 0;

        if (is_single) {
            if (yfl4_equals_ci(np, nl, single_tok, single_len)) {
                name_exact = 1;
                name_substr_count = 1;
                matched_mask = 1u;
            } else if (yfl4_prefix_ci(np, nl, single_tok, single_len)) {
                name_prefix = 1;
                name_substr_count = 1;
                matched_mask = 1u;
            } else if (yfl4_contains_ci(np, nl, single_tok, single_len)) {
                name_substr_count = 1;
                matched_mask = 1u;
            } else if (matched_mask == 0 && tok_has_slash[0] && yfl4_joined_path_contains_ci(dp, dl, np, nl, single_tok, single_len)) {
                matched_mask = 1u;
            } else if (matched_mask == 0 && single_len >= 2 && yfl4_subseq_ci(np, nl, single_tok, single_len)) {
                matched_mask = 1u;
                used_subseq = 1;
            }
        } else {
            int name_matches_all = 1;
            for (size_t t = 0; t < nt; t++) {
                uint16_t bit = (uint16_t)(1u << t);
                if (yfl4_contains_ci(np, nl, tok_bufs[t], tok_lens[t])) {
                    matched_mask |= bit;
                    name_substr_count++;
                } else if (tok_has_slash[t] && yfl4_joined_path_contains_ci(dp, dl, np, nl, tok_bufs[t], tok_lens[t])) {
                    matched_mask |= bit;
                    name_matches_all = 0;
                } else if (!(dir_tok_mask & bit) && tok_lens[t] >= 2 && yfl4_subseq_ci(np, nl, tok_bufs[t], tok_lens[t])) {
                    matched_mask |= bit;
                    used_subseq = 1;
                    name_matches_all = 0;
                } else {
                    name_matches_all = 0;
                }
            }
            if (name_matches_all) {
                name_prefix = yfl4_prefix_ci(np, nl, tok_bufs[0], tok_lens[0]);
            }
        }

        if (matched_mask == all_tok_mask) {
            if (token_count <= 8 || yfl4_extra_tokens_match(tokens, token_lens, token_count, dp, dl, np, nl)) {
                int32_t score = used_subseq ? 450 : 500;
                if (!used_subseq) {
                    if (name_exact) score = 1000;
                    else if (name_prefix) score = 850;
                    else if (name_substr_count == (int)nt) score = 700;
                    else if (name_substr_count > 0) score = 550 + name_substr_count * 25;
                }
                YFL4SearchHit h = { i, score, in_pref, 0, 0 };
                yfl4_topk_insert(out_hits, &hit_count, max_hits, h);
                continue;
            }
        }

        /* Collect non-ASCII entries / CJK dirs for lazy Pinyin evaluation in Swift. */
        if (any_ascii_alpha && out_pinyin_candidates && ((e.flags & YFL4_FLAG_NON_ASCII) || (dm & (1u << 10)))) {
            uint16_t unmatched = all_tok_mask & (uint16_t)(~matched_mask);
            if ((unmatched & (uint16_t)(~ascii_alpha_mask)) == 0 && (token_count <= 8 || extra_tokens_all_alpha)) {
                if (py_count < max_pinyin_candidates) {
                    out_pinyin_candidates[py_count] = i;
                    if (py_is_pref) py_is_pref[py_count] = in_pref;
                    py_count++;
                } else if (in_pref && py_is_pref) {
                    while (py_nonpref_cursor < max_pinyin_candidates && py_is_pref[py_nonpref_cursor]) {
                        py_nonpref_cursor++;
                    }
                    if (py_nonpref_cursor < max_pinyin_candidates) {
                        out_pinyin_candidates[py_nonpref_cursor] = i;
                        py_is_pref[py_nonpref_cursor] = 1;
                        py_nonpref_cursor++;
                    }
                }
            }
        }
    }

    free(py_is_pref);
    if (out_pinyin_count) *out_pinyin_count = py_count;
    free(dir_meta);
    for (size_t k = 0; k < nt; k++) free(tok_bufs[k]);
    return hit_count;
}
