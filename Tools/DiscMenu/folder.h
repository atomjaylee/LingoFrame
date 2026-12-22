// BDMV 文件夹没有扇区。播放器把每个文件排进一段虚拟扇区，进程仍然只会按扇区要数据。
#include <filesystem.h>
#include <strings.h>

typedef struct { char *path; int lba; int64_t size; } FolderFile;
static FolderFile *folder;
static int folder_count;

static int load_folder(void) {
    char name[PATH_MAX], *line = NULL;
    size_t capacity = 0;
    snprintf(name, sizeof(name), "%s/files", getenv("TMPDIR"));
    FILE *file = fopen(name, "r");
    if (!file) return 0;
    while (getline(&line, &capacity, file) > 0) {
        int lba, start = 0;
        long long size;
        if (sscanf(line, "%d %lld %n", &lba, &size, &start) < 2 || !start || lba < 0 || size < 0) continue;
        line[strcspn(line, "\n")] = 0;
        FolderFile *grown = realloc(folder, (folder_count + 1) * sizeof(*folder));
        if (!grown) break;
        folder = grown;
        folder[folder_count++] = (FolderFile){strdup(line + start), lba, size};
    }
    free(line);
    fclose(file);
    return folder_count > 0;
}

typedef struct { const FolderFile *file; int64_t position; } FolderCursor;

static void folder_close(BD_FILE_H *h) { free(h->internal); free(h); }
static int64_t folder_tell(BD_FILE_H *h) { return ((FolderCursor *)h->internal)->position; }
static int folder_eof(BD_FILE_H *h) {
    FolderCursor *c = h->internal;
    return c->position >= c->file->size;
}
static int64_t folder_seek(BD_FILE_H *h, int64_t offset, int32_t origin) {
    FolderCursor *c = h->internal;
    int64_t base = origin == SEEK_CUR ? c->position : origin == SEEK_END ? c->file->size : 0;
    if (base + offset < 0) return -1;
    return c->position = base + offset;
}

static int64_t folder_read(BD_FILE_H *h, uint8_t *buf, int64_t size) {
    FolderCursor *c = h->internal;
    int64_t done = 0;
    if (size > c->file->size - c->position) size = c->file->size - c->position;
    while (done < size) {
        int lba = c->file->lba + (int)(c->position / 2048), skip = c->position % 2048;
        int64_t step;
        if (!skip && size - done >= 2048) {
            int64_t want = (size - done) / 2048;
            int got = blocks(NULL, buf + done, lba, want > 4096 ? 4096 : (int)want);
            if (got <= 0) return done ? done : -1;
            step = got * 2048LL;
        } else {
            uint8_t sector[2048];
            if (blocks(NULL, sector, lba, 1) != 1) return done ? done : -1;
            step = 2048 - skip;
            if (step > size - done) step = size - done;
            memcpy(buf + done, sector + skip, step);
        }
        done += step;
        c->position += step;
    }
    return done;
}

// libbluray 在不同系统上可能用反斜杠，也不保证大小写与磁盘一致。
static int folder_same(const char *a, const char *b, size_t n) {
    for (; n; n--, a++, b++) {
        char x = *a == '\\' ? '/' : *a, y = *b == '\\' ? '/' : *b;
        if (strncasecmp(&x, &y, 1)) return 0;
        if (!x) return 1;
    }
    return 1;
}

static BD_FILE_H *folder_open(void *ctx, const char *path) {
    for (int i = 0; i < folder_count; i++) {
        if (!folder_same(folder[i].path, path, PATH_MAX)) continue;
        BD_FILE_H *h = calloc(1, sizeof(*h));
        FolderCursor *c = calloc(1, sizeof(*c));
        if (!h || !c) { free(h); free(c); return NULL; }
        c->file = &folder[i];
        *h = (BD_FILE_H){.internal=c, .close=folder_close, .seek=folder_seek, .tell=folder_tell,
                         .eof=folder_eof, .read=folder_read};
        return h;
    }
    return NULL;
}

typedef struct { char *prefix; int next; } FolderListing;

static void folder_dir_close(BD_DIR_H *h) {
    FolderListing *l = h->internal;
    free(l->prefix); free(l); free(h);
}

static int folder_dir_read(BD_DIR_H *h, BD_DIRENT *entry) {
    FolderListing *l = h->internal;
    size_t n = strlen(l->prefix);
    while (l->next < folder_count) {
        const char *path = folder[l->next++].path;
        if (strlen(path) <= n || !folder_same(path, l->prefix, n)) continue;
        const char *name = path + n;
        size_t len = strcspn(name, "/");
        if (len >= sizeof(entry->d_name)) continue;
        // 清单按路径排序，同一个子目录只报一次。
        if (name[len] && l->next > 1) {
            const char *before = folder[l->next - 2].path;
            if (strlen(before) > n + len && folder_same(before, path, n + len + 1)) continue;
        }
        memcpy(entry->d_name, name, len);
        entry->d_name[len] = 0;
        return 0;
    }
    return 1;
}

static BD_DIR_H *folder_open_dir(void *ctx, const char *path) {
    size_t n = strlen(path);
    while (n && (path[n-1] == '/' || path[n-1] == '\\')) n--;
    char *prefix = NULL;
    if (asprintf(&prefix, n ? "%.*s/" : "%.*s", (int)n, path) < 0) return NULL;
    int found = !n;
    for (int i = 0; i < folder_count && !found; i++)
        found = strlen(folder[i].path) > n + 1 && folder_same(folder[i].path, prefix, n + 1);
    BD_DIR_H *h = found ? calloc(1, sizeof(*h)) : NULL;
    FolderListing *l = h ? calloc(1, sizeof(*l)) : NULL;
    if (!l) { free(h); free(prefix); return NULL; }
    l->prefix = prefix;
    *h = (BD_DIR_H){.internal=l, .close=folder_dir_close, .read=folder_dir_read};
    return h;
}
