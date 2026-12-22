// 播放器的标题编号来自它自己的播放列表排序。这里按同样的规则重算，把盘内播放列表对应到标题。
typedef struct { unsigned playlist; uint64_t ticks; int usable; } DiscTitle;
static DiscTitle *titles;
static int title_count = -1;

static uint32_t be(const uint8_t *p, int n) {
    uint32_t v = 0;
    while (n--) v = v << 8 | *p++;
    return v;
}

static int parse_playlist(const uint8_t *d, int64_t size, DiscTitle *title) {
    if (size < 20 || memcmp(d, "MPLS", 4)) return 0;
    int64_t at = be(d + 8, 4);
    if (at + 10 > size) return 0;
    unsigned count = be(d + at + 6, 2), most = 0;
    const uint8_t **clips = calloc(count + 1, sizeof(*clips));
    if (!clips) return 0;
    at += 10;
    unsigned parsed = 0;
    for (; parsed < count; parsed++) {
        if (at + 2 > size) break;
        unsigned length = be(d + at, 2);
        if (length < 20 || at + 2 + length > size) break;
        clips[parsed] = d + at + 2;
        uint32_t in = be(d + at + 14, 4), out = be(d + at + 18, 4);
        if (out > in) title->ticks += out - in;
        at += 2 + length;
    }
    for (unsigned i = 0; i < parsed; i++) {
        unsigned same = 0;
        for (unsigned j = 0; j < parsed; j++) same += !memcmp(clips[i], clips[j], 5);
        if (same > most) most = same;
    }
    free(clips);
    // 防拷贝光盘会反复引用同一小段来伪造超长播放列表。
    int decoy = parsed > 1 && most >= 3 && most * 2 > parsed;
    title->usable = !decoy && title->ticks >= 10 * 45000;
    return parsed > 0;
}

static void load_titles(BLURAY *bd) {
    title_count = 0;
    struct bd_dir_s *dir = bd_open_dir(bd, "BDMV/PLAYLIST");
    if (!dir) return;
    BD_DIRENT entry;
    int any = 0;
    while (title_count < 4000 && dir->read(dir, &entry) == 0) {
        size_t n = strlen(entry.d_name);
        if (n < 6 || strcasecmp(entry.d_name + n - 5, ".mpls")) continue;
        char path[300];
        void *data = NULL;
        int64_t size = 0;
        snprintf(path, sizeof(path), "BDMV/PLAYLIST/%s", entry.d_name);
        DiscTitle title = {.playlist = (unsigned)strtoul(entry.d_name, NULL, 10)};
        if (bd_read_file(bd, path, &data, &size) && data && parse_playlist(data, size, &title)) {
            DiscTitle *grown = realloc(titles, (title_count + 1) * sizeof(*titles));
            if (grown) { titles = grown; titles[title_count++] = title; any |= title.usable; }
        }
        free(data);
    }
    dir->close(dir);
    for (int i = 0; i < title_count; i++) if (!any) titles[i].usable = 1;
}

// 时长从长到短，相同时保持目录顺序。伪造列表和过短片段不是标题，返回 -1。
static int title_index(BLURAY *bd, unsigned playlist) {
    if (title_count < 0) load_titles(bd);
    int self = 0, rank = 0;
    while (self < title_count && titles[self].playlist != playlist) self++;
    if (self == title_count || !titles[self].usable) return -1;
    for (int i = 0; i < title_count; i++)
        rank += titles[i].usable && (titles[i].ticks > titles[self].ticks ||
                                     (titles[i].ticks == titles[self].ticks && i < self));
    return rank;
}
