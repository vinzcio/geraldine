#include "CThermal.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>
#include <sys/attr.h>
#include <sys/stat.h>
#include <sys/vnode.h>
#include <unistd.h>

enum {
    kBulkBufferSize = 65536,
    kFinderInfoSize = 32,
    kFinderHasBundleFlag = 0x2000
};

typedef struct {
    char *data;
    size_t len;
    size_t cap;
    size_t *offsets;
    size_t count;
    size_t off_cap;
} PathStack;

static bool ensure_bytes(char **buf, size_t *cap, size_t needed) {
    if (needed <= *cap) return true;
    size_t next = *cap ? *cap : 4096;
    while (next < needed) {
        if (next > SIZE_MAX / 2) return false;
        next *= 2;
    }
    char *grown = (char *)realloc(*buf, next);
    if (!grown) return false;
    *buf = grown;
    *cap = next;
    return true;
}

static size_t write_joined(char *dst, const char *dir, size_t dir_len,
                           const char *name, size_t name_len) {
    bool has_name = name != NULL;
    bool slash = has_name && dir_len > 0 && dir[dir_len - 1] != '/';
    if (dir_len > 0) memcpy(dst, dir, dir_len);
    size_t pos = dir_len;
    if (slash) dst[pos++] = '/';
    if (has_name && name_len > 0) {
        memcpy(dst + pos, name, name_len);
        pos += name_len;
    }
    dst[pos++] = '\0';
    return pos;
}

static bool format_child(char **buf, size_t *cap, const char *dir, size_t dir_len,
                         const char *name, size_t name_len) {
    if (!ensure_bytes(buf, cap, dir_len + name_len + 2)) return false;
    write_joined(*buf, dir, dir_len, name, name_len);
    return true;
}

static bool stack_push(PathStack *s, const char *dir, size_t dir_len,
                       const char *name, size_t name_len) {
    if (s->count == s->off_cap) {
        size_t next = s->off_cap ? s->off_cap * 2 : 64;
        size_t *grown = (size_t *)realloc(s->offsets, next * sizeof(size_t));
        if (!grown) return false;
        s->offsets = grown;
        s->off_cap = next;
    }
    if (!ensure_bytes(&s->data, &s->cap, s->len + dir_len + (name ? name_len : 0) + 2)) return false;
    s->offsets[s->count++] = s->len;
    s->len += write_joined(s->data + s->len, dir, dir_len, name, name_len);
    return true;
}

static bool stack_pop(PathStack *s, char **out, size_t *out_cap, size_t *out_len) {
    if (s->count == 0) return false;
    size_t off = s->offsets[--s->count];
    size_t len = s->len - off - 1;
    if (!ensure_bytes(out, out_cap, len + 1)) {
        s->len = off;
        return false;
    }
    memcpy(*out, s->data + off, len + 1);
    s->len = off;
    *out_len = len;
    return true;
}

static bool read_off_t(const uint8_t **p, const uint8_t *end, off_t *out) {
    if ((size_t)(end - *p) < sizeof(off_t)) return false;
    memcpy(out, *p, sizeof(off_t));
    *p += sizeof(off_t);
    return true;
}

static void walk_readdir_fallback(
    int fd, const char *dir, size_t dir_len, bool include_packages,
    disk_walk_cancel_fn is_cancelled, disk_walk_should_descend_fn should_descend,
    disk_walk_skip_fn on_skip, void *context, PathStack *stack,
    char **child_buf, size_t *child_cap, disk_walk_stats *stats
) {
    DIR *dp = fdopendir(fd);
    if (!dp) {
        int err = errno;
        close(fd);
        if (on_skip) on_skip(dir, err, context);
        return;
    }
    int dfd = dirfd(dp);
    for (;;) {
        if (is_cancelled && is_cancelled(context)) {
            stats->cancelled = true;
            break;
        }
        errno = 0;
        struct dirent *ent = readdir(dp);
        if (!ent) {
            if (errno != 0 && on_skip) on_skip(dir, errno, context);
            break;
        }
        const char *name = ent->d_name;
        if (name[0] == '.' && (name[1] == '\0' || (name[1] == '.' && name[2] == '\0'))) continue;
        size_t name_len = strlen(name);
        stats->scanned += 1;

        struct stat st;
        if (fstatat(dfd, name, &st, AT_SYMLINK_NOFOLLOW) != 0) {
            int err = errno;
            if (on_skip) {
                const char *target = format_child(child_buf, child_cap, dir, dir_len, name, name_len)
                    ? *child_buf : dir;
                on_skip(target, err, context);
            }
            continue;
        }
        if (S_ISREG(st.st_mode)) {
            if (st.st_blocks > 0) stats->bytes += (uint64_t)st.st_blocks * 512u;
            else if (st.st_size > 0) stats->bytes += (uint64_t)st.st_size;
        } else if (S_ISDIR(st.st_mode)) {
            bool descend = true;
            if (!include_packages && should_descend &&
                format_child(child_buf, child_cap, dir, dir_len, name, name_len)) {
                descend = should_descend(*child_buf, context);
            }
            if (descend && !stack_push(stack, dir, dir_len, name, name_len) && on_skip) {
                on_skip(dir, ENOMEM, context);
            }
        }
    }
    closedir(dp);
}

bool disk_walk_directory(
    const char *root_path,
    bool include_package_contents,
    disk_walk_cancel_fn is_cancelled,
    disk_walk_should_descend_fn should_descend,
    disk_walk_skip_fn on_skip,
    void *context,
    disk_walk_stats *out_stats
) {
    if (!root_path || !out_stats) return false;
    memset(out_stats, 0, sizeof(*out_stats));
    if (is_cancelled && is_cancelled(context)) {
        out_stats->cancelled = true;
        return true;
    }

    uint8_t *bulk_buf = (uint8_t *)malloc(kBulkBufferSize);
    if (!bulk_buf) return false;

    PathStack stack = {0};
    char *cur_path = NULL;
    size_t cur_cap = 0;
    size_t cur_len = 0;
    char *child_buf = NULL;
    size_t child_cap = 0;
    bool supported = true;

    size_t root_len = strlen(root_path);
    while (root_len > 1 && root_path[root_len - 1] == '/') root_len--;
    if (!stack_push(&stack, root_path, root_len, NULL, 0)) {
        free(bulk_buf);
        return false;
    }

    struct attrlist al;
    memset(&al, 0, sizeof(al));
    al.bitmapcount = ATTR_BIT_MAP_COUNT;
    al.commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_ERROR | ATTR_CMN_NAME | ATTR_CMN_OBJTYPE;
    if (!include_package_contents) al.commonattr |= ATTR_CMN_FNDRINFO;
    al.fileattr = ATTR_FILE_TOTALSIZE | ATTR_FILE_ALLOCSIZE | ATTR_FILE_DATALENGTH | ATTR_FILE_DATAALLOCSIZE;

    bool is_root = true;
    while (stack.count > 0) {
        if (is_cancelled && is_cancelled(context)) {
            out_stats->cancelled = true;
            break;
        }
        if (!stack_pop(&stack, &cur_path, &cur_cap, &cur_len)) {
            if (on_skip) on_skip(root_path, ENOMEM, context);
            break;
        }

        int fd = open(cur_path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        if (fd < 0) {
            if (on_skip) on_skip(cur_path, errno, context);
            is_root = false;
            continue;
        }

        bool first_call = true;
        bool fd_owned = true;
        while (!out_stats->cancelled) {
            if (is_cancelled && is_cancelled(context)) {
                out_stats->cancelled = true;
                break;
            }
            int count = getattrlistbulk(fd, &al, bulk_buf, kBulkBufferSize, 0);
            if (count == 0) break;
            if (count < 0) {
                int err = errno;
                if (err == EINTR) continue;
                if ((err == ENOTSUP || err == EOPNOTSUPP) && first_call) {
                    if (is_root) {
                        supported = false;
                    } else {
                        walk_readdir_fallback(fd, cur_path, cur_len, include_package_contents,
                                              is_cancelled, should_descend, on_skip, context,
                                              &stack, &child_buf, &child_cap, out_stats);
                        fd_owned = false;
                    }
                } else if (on_skip) {
                    on_skip(cur_path, err, context);
                }
                break;
            }
            first_call = false;

            const uint8_t *cursor = bulk_buf;
            const uint8_t *buf_end = bulk_buf + kBulkBufferSize;
            for (int i = 0; i < count; i++) {
                if (is_cancelled && is_cancelled(context)) {
                    out_stats->cancelled = true;
                    break;
                }
                if ((size_t)(buf_end - cursor) < sizeof(uint32_t)) break;
                uint32_t entry_len = 0;
                memcpy(&entry_len, cursor, sizeof(entry_len));
                if (entry_len < sizeof(uint32_t) || (size_t)(buf_end - cursor) < entry_len) break;
                const uint8_t *entry_end = cursor + entry_len;
                const uint8_t *p = cursor + sizeof(uint32_t);
                cursor = entry_end;

                if ((size_t)(entry_end - p) < sizeof(attribute_set_t)) continue;
                attribute_set_t ret;
                memcpy(&ret, p, sizeof(ret));
                p += sizeof(ret);

                // Per getattrlistbulk(2), ATTR_CMN_ERROR immediately follows returned_attrs.
                uint32_t entry_err = 0;
                if (ret.commonattr & ATTR_CMN_ERROR) {
                    if ((size_t)(entry_end - p) < sizeof(entry_err)) continue;
                    memcpy(&entry_err, p, sizeof(entry_err));
                    p += sizeof(entry_err);
                }

                const char *name = NULL;
                size_t name_len = 0;
                if (ret.commonattr & ATTR_CMN_NAME) {
                    if ((size_t)(entry_end - p) < sizeof(attrreference_t)) continue;
                    attrreference_t ref;
                    memcpy(&ref, p, sizeof(ref));
                    if (ref.attr_dataoffset >= 0 &&
                        (size_t)ref.attr_dataoffset <= (size_t)(entry_end - p)) {
                        const uint8_t *np = p + ref.attr_dataoffset;
                        size_t avail = (size_t)(entry_end - np);
                        size_t len = ref.attr_length < avail ? (size_t)ref.attr_length : avail;
                        while (len > 0 && np[len - 1] == '\0') len--;
                        name = (const char *)np;
                        name_len = len;
                    }
                    p += sizeof(ref);
                }

                if (entry_err != 0) {
                    if (on_skip) {
                        const char *target = (name && name_len > 0 &&
                            format_child(&child_buf, &child_cap, cur_path, cur_len, name, name_len))
                            ? child_buf : cur_path;
                        on_skip(target, (int)entry_err, context);
                    }
                    continue;
                }

                fsobj_type_t obj_type = VNON;
                if (ret.commonattr & ATTR_CMN_OBJTYPE) {
                    if ((size_t)(entry_end - p) < sizeof(obj_type)) continue;
                    memcpy(&obj_type, p, sizeof(obj_type));
                    p += sizeof(obj_type);
                }

                uint16_t finder_flags = 0;
                if (ret.commonattr & ATTR_CMN_FNDRINFO) {
                    if ((size_t)(entry_end - p) < kFinderInfoSize) continue;
                    finder_flags = (uint16_t)(((uint16_t)p[8] << 8) | (uint16_t)p[9]);
                    p += kFinderInfoSize;
                }

                off_t total_size = 0, alloc_size = 0, data_len = 0, data_alloc = 0;
                bool has_total = false, has_alloc = false, has_data_len = false, has_data_alloc = false;
                if (ret.fileattr & ATTR_FILE_TOTALSIZE) {
                    if (!read_off_t(&p, entry_end, &total_size)) continue;
                    has_total = true;
                }
                if (ret.fileattr & ATTR_FILE_ALLOCSIZE) {
                    if (!read_off_t(&p, entry_end, &alloc_size)) continue;
                    has_alloc = true;
                }
                if (ret.fileattr & ATTR_FILE_DATALENGTH) {
                    if (!read_off_t(&p, entry_end, &data_len)) continue;
                    has_data_len = true;
                }
                if (ret.fileattr & ATTR_FILE_DATAALLOCSIZE) {
                    if (!read_off_t(&p, entry_end, &data_alloc)) continue;
                    has_data_alloc = true;
                }

                out_stats->scanned += 1;

                if (obj_type == VREG) {
                    off_t chosen = 0;
                    if (has_alloc) chosen = alloc_size;
                    else if (has_data_alloc) chosen = data_alloc;
                    else if (has_data_len) chosen = data_len;
                    else if (has_total) chosen = total_size;
                    if (chosen > 0) out_stats->bytes += (uint64_t)chosen;
                } else if (obj_type == VDIR && name && name_len > 0) {
                    bool descend = true;
                    if (!include_package_contents && should_descend) {
                        bool may_be_package = memchr(name, '.', name_len) != NULL ||
                                              (finder_flags & kFinderHasBundleFlag) != 0;
                        if (may_be_package &&
                            format_child(&child_buf, &child_cap, cur_path, cur_len, name, name_len)) {
                            descend = should_descend(child_buf, context);
                        }
                    }
                    if (descend && !stack_push(&stack, cur_path, cur_len, name, name_len) && on_skip) {
                        on_skip(cur_path, ENOMEM, context);
                    }
                }
            }
        }
        if (fd_owned) close(fd);
        if (!supported) break;
        is_root = false;
    }

    free(child_buf);
    free(cur_path);
    free(stack.offsets);
    free(stack.data);
    free(bulk_buf);
    return supported;
}
