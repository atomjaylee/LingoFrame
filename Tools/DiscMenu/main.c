// 菜单在单独进程运行。输入只有光盘扇区和遥控指令，进程拿不到服务器地址或令牌。
#include <bluray.h>
#include <overlay.h>
#include <keys.h>
#include <fcntl.h>
#include <poll.h>
#include <limits.h>
#include <pthread.h>
#include <sandbox.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

enum { BLOCK = 1, IMAGE, PLAYLIST, VIDEO, END, ERROR_DISC, TRACKS, MENU, DVD_STILL, TITLE, SELECTION };
enum { PULL = 1, CONTINUE, POINTER, CLICK, KEY, ROOT, SKIP };
// 与 DiscMenuTransport 的错误提示一一对应。
enum { NO_MENU, NO_JAVA, ENCRYPTED, UNREADABLE, JAVA_FAILED, MENU_FAILED };
static int control, output;
static pthread_mutex_t output_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t disk_lock = PTHREAD_MUTEX_INITIALIZER;

static void transfer(int fd, void *ptr, size_t len, int writing) {
    while (len) {
        ssize_t n = writing ? write(fd, ptr, len) : read(fd, ptr, len);
        if (n <= 0) _exit(1);
        ptr = (char *)ptr + n;
        len -= n;
    }
}

static void send_packet(uint32_t type, uint32_t a, uint32_t b, uint32_t c, void *bytes, uint32_t size) {
    uint32_t header[] = {type, a, b, c, size};
    pthread_mutex_lock(&output_lock);
    transfer(output, header, sizeof(header), 1);
    if (size) transfer(output, bytes, size, 1);
    pthread_mutex_unlock(&output_lock);
}

static int read_blocks(void *buf, int lba, int count) {
    int done = 0;
    while (done < count) {
        unsigned n = count - done > 512 ? 512 : count - done;
        send_packet(BLOCK, (unsigned)lba + done, n, 0, NULL, 0);
        unsigned got;
        transfer(0, &got, sizeof(got), 0);
        if (!got || got > n) break;
        transfer(0, (char *)buf + (size_t)done * 2048, got * 2048, 0);
        done += got;
        if (got != n) break;
    }
    return done;
}

static int blocks(void *ctx, void *buf, int lba, int count) {
    if (lba < 0 || count < 1) return -1;
    pthread_mutex_lock(&disk_lock);
    // 蓝光一次只读 3 个扇区，连读时合并成一包视频的大小，减少进程间往返。
    static uint8_t cache[30 * 2048];
    static int first, available;
    int done;
    if (count == 3) {
        int offset = lba - first;
        if (offset < 0 || offset > available - count) {
            first = lba;
            available = read_blocks(cache, lba, 30);
            offset = 0;
        }
        done = available < count ? available : count;
        memcpy(buf, cache + offset * 2048, done * 2048);
    } else {
        done = read_blocks(buf, lba, count);
    }
    pthread_mutex_unlock(&disk_lock);
    return done;
}

typedef struct { unsigned x0, y0, x1, y1; } Rect;
// pixels 由菜单程序随意改写，提交后才把变化区域复制到 shown，由独立线程发送。
typedef struct {
    unsigned id, w, h;
    uint32_t *pixels;
    Rect drawn;
    unsigned shown_w, shown_h;
    uint32_t *shown;
    Rect dirty;
    int changed;
} Plane;
static Plane ig = {.id=0}, background = {.id=1}, java = {.id=2};
static pthread_mutex_t image_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t image_ready = PTHREAD_COND_INITIALIZER;

static void include(Rect *r, Rect n) {
    if (n.x0 >= n.x1 || n.y0 >= n.y1) return;
    if (r->x0 >= r->x1) { *r = n; return; }
    if (n.x0 < r->x0) r->x0 = n.x0;
    if (n.y0 < r->y0) r->y0 = n.y0;
    if (n.x1 > r->x1) r->x1 = n.x1;
    if (n.y1 > r->y1) r->y1 = n.y1;
}

static void mark(Plane *p, unsigned x, unsigned y, unsigned w, unsigned h) {
    include(&p->drawn, (Rect){x, y, x + w, y + h});
}

static void resize(Plane *p, unsigned w, unsigned h) {
    free(p->pixels);
    p->pixels = NULL;
    p->w = p->h = 0;
    p->drawn = (Rect){0};
    if (!w || !h || w > 4096 || h > 2160) return;
    p->pixels = calloc(w * h, 4);
    if (p->pixels) { p->w = w; p->h = h; mark(p, 0, 0, w, h); }
}

static void display(Plane *p) {
    pthread_mutex_lock(&image_lock);
    if (p->shown_w != p->w || p->shown_h != p->h) {
        free(p->shown);
        p->shown = p->w ? calloc(p->w * p->h, 4) : NULL;
        p->shown_w = p->shown ? p->w : 0;
        p->shown_h = p->shown ? p->h : 0;
        p->dirty = (Rect){0};
        p->changed = 1;
        mark(p, 0, 0, p->w, p->h);
    }
    Rect r = p->drawn;
    p->drawn = (Rect){0};
    if (p->shown && r.x0 < r.x1) {
        for (unsigned y = r.y0; y < r.y1; y++)
            memcpy(p->shown + y*p->w + r.x0, p->pixels + y*p->w + r.x0, (r.x1-r.x0) * 4);
        include(&p->dirty, r);
        p->changed = 1;
    }
    pthread_cond_signal(&image_ready);
    pthread_mutex_unlock(&image_lock);
}

// 每秒最多约 60 次，多余的刷新合并成一块区域，不挤占同一条管道里的视频和扇区。
static void *send_images(void *unused) {
    Plane *planes[] = {&background, &ig, &java};
    for (;;) {
        pthread_mutex_lock(&image_lock);
        while (!background.changed && !ig.changed && !java.changed) pthread_cond_wait(&image_ready, &image_lock);
        pthread_mutex_unlock(&image_lock);
        for (int i = 0; i < 3; i++) {
            Plane *p = planes[i];
            pthread_mutex_lock(&image_lock);
            if (!p->changed) { pthread_mutex_unlock(&image_lock); continue; }
            Rect r = p->dirty;
            unsigned w = p->shown_w, h = p->shown_h, rw = r.x1 - r.x0, rh = r.y1 - r.y0;
            uint32_t size = w ? 16 + rw * rh * 4 : 0;
            uint32_t *packet = size ? malloc(size) : NULL;
            if (packet) {
                memcpy(packet, (uint32_t[]){r.x0, r.y0, rw, rh}, 16);
                for (unsigned y = 0; y < rh; y++)
                    memcpy(packet + 4 + y*rw, p->shown + (r.y0+y)*w + r.x0, rw * 4);
            }
            p->dirty = (Rect){0};
            p->changed = 0;
            pthread_mutex_unlock(&image_lock);
            if (packet || !size) send_packet(IMAGE, w, h, p->id, packet, size);
            free(packet);
        }
        usleep(16667);
    }
    return NULL;
}

static unsigned clamp(int n) { return n < 0 ? 0 : n > 255 ? 255 : n; }

// 直接送出系统图层使用的预乘 BGRA，界面线程不用再逐帧转换整屏像素。
static inline uint32_t premultiply(uint32_t c) {
    uint32_t a = c >> 24;
    uint32_t rb = (c & 0xff00ff) * a + 0x800080, g = (c >> 8 & 0xff) * a + 0x80;
    rb = (rb + (rb >> 8 & 0xff00ff)) >> 8 & 0xff00ff;
    g = (g + (g >> 8)) >> 8;
    return a << 24 | rb | g << 8;
}

// YCrCb 调色板转成 RGB，菜单按钮按原盘坐标覆盖在视频上。
static void overlay(void *ctx, const BD_OVERLAY *o) {
    if (o && o->plane != BD_OVERLAY_IG) return;
    Plane *p = &ig;
    if (!o || o->cmd == BD_OVERLAY_CLOSE) {
        if (p->pixels) { resize(p, 0, 0); display(p); }
        return;
    }
    if (o->cmd == BD_OVERLAY_INIT) { resize(p, o->w, o->h); return; }
    if (!p->pixels) return;
    if (o->cmd == BD_OVERLAY_FLUSH) { display(p); return; }
    if (o->cmd == BD_OVERLAY_CLEAR || o->cmd == BD_OVERLAY_HIDE) {
        memset(p->pixels, 0, p->w*p->h*4);
        mark(p, 0, 0, p->w, p->h);
        return;
    }
    if (o->x + o->w > p->w || o->y + o->h > p->h) return;
    mark(p, o->x, o->y, o->w, o->h);
    if (o->cmd == BD_OVERLAY_WIPE) {
        for (int y=0; y<o->h; y++) memset(p->pixels+(y+o->y)*p->w+o->x, 0, o->w*4);
        return;
    }
    if (o->cmd != BD_OVERLAY_DRAW || !o->palette || !o->img) return;
    uint32_t colors[256] = {0};
    for (int i=0; i<255; i++) {
        BD_PG_PALETTE_ENTRY c = o->palette[i];
        int y=298*(c.Y-16), r=c.Cr-128, b=c.Cb-128;
        colors[i] = premultiply((uint32_t)c.T<<24 | clamp((y+459*r+128)>>8)<<16 |
                                clamp((y-55*b-136*r+128)>>8)<<8 | clamp((y+541*b+128)>>8));
    }
    const BD_PG_RLE_ELEM *run = o->img;
    unsigned x=0, y=0;
    while (y<o->h && (y+1<o->h || x<o->w)) {
        if (!run->len) { y++; x=0; }
        else {
            if (run->color>255 || x+run->len>o->w) return;
            for (unsigned i=0; i<run->len; i++)
                p->pixels[(o->y+y)*p->w+o->x+x++] = colors[run->color];
        }
        run++;
    }
}

static void argb(void *ctx, const BD_ARGB_OVERLAY *o) {
    if (!o) return;
    Plane *p = o->plane == BD_OVERLAY_BG ? &background : &java;
    switch (o->cmd) {
        case BD_ARGB_OVERLAY_INIT: resize(p,o->w,o->h); break;
        case BD_ARGB_OVERLAY_CLOSE: resize(p,0,0); display(p); break;
        case BD_ARGB_OVERLAY_FLUSH: display(p); break;
        case BD_ARGB_OVERLAY_DRAW:
            if (!p->pixels || !o->argb || o->x+o->w>p->w || o->y+o->h>p->h || o->stride<o->w) return;
            mark(p, o->x, o->y, o->w, o->h);
            for (unsigned y=0;y<o->h;y++) {
                const uint32_t *from=o->argb+y*o->stride;
                uint32_t *to=p->pixels+(o->y+y)*p->w+o->x;
                for (unsigned x=0;x<o->w;x++) to[x]=premultiply(from[x]);
            }
    }
}

// 不允许盘内脚本访问网络、用户文件、其他进程或播放器账户。只开放本次会话的临时目录。
static int isolate(void) {
    char *profile = NULL;
    char temp[PATH_MAX], jars[PATH_MAX];
    if (!getenv("TMPDIR") || !getenv("LIBBLURAY_CP") ||
        !realpath(getenv("TMPDIR"), temp) || !realpath(getenv("LIBBLURAY_CP"), jars)) return 0;
    if (strpbrk(temp, "\"\\") || strpbrk(jars, "\"\\")) return 0;
    if (asprintf(&profile,
        "(version 1)(deny default)(allow process-info* (target self))"
        "(allow sysctl-read)(allow mach-lookup (global-name \"com.apple.system.logger\"))"
        "(allow file-read* file-map-executable (subpath \"/System\") (subpath \"/usr/lib\")"
        " (subpath \"/Library/Java/JavaVirtualMachines\") (subpath \"%s\")"
        " (subpath \"/private/var/db/dyld\") (literal \"/dev/urandom\") (literal \"/dev/random\"))"
        "(allow file-read-metadata)(allow file-read* file-write* (subpath \"%s\") (literal \"/dev/null\"))",
        jars,temp) < 0) return 0;
    char *error=NULL;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    int result=sandbox_init(profile,0,&error);
    if (error) sandbox_free_error(error);
#pragma clang diagnostic pop
    free(profile);
    return result == 0;
}

#include "dvd.h"
#include "folder.h"
#include "titles.h"

static int fail(int reason, int code) {
    send_packet(ERROR_DISC, reason, 0, 0, NULL, 0);
    return code;
}

static int region(void) {
    const char *value = getenv("DISC_REGION");
    return value && *value == 'A' ? 1 : value && *value == 'B' ? 2 : 4;
}

// 这类 BD-J 设置页在按下确认后，先写候选值，再写一份确认值。
// 通用寄存器并非所有盘都按相同方式使用，只认同一次操作中成对写入的有效值。
typedef struct {
    uint32_t audio, subtitle, enabled, confirmed_subtitle;
} MenuSelection;

static void menu_selection(MenuSelection *s, unsigned reg, uint32_t value) {
    switch (reg) {
        case 512: s->audio = value; break;
        case 516: s->subtitle = value; break;
        case 515: s->enabled = value; break;
        case 522: s->confirmed_subtitle = value; break;
        case 520:
            if (value == s->audio && value >= 1 && value <= 32)
                send_packet(SELECTION,value,0,0,NULL,0);
            break;
        case 521:
            if (value == s->enabled && value <= 1 && s->subtitle == s->confirmed_subtitle &&
                s->subtitle >= 1 && s->subtitle <= 255)
                send_packet(SELECTION,0,value ? s->subtitle : 0,1,NULL,0);
            break;
    }
}

int main(void) {
    // 留出标准输出和错误输出给 JVM，避免日志混进二进制消息。
    output=dup(1);
    control=dup(2);
    int null=open("/dev/null",O_WRONLY);
    if (output<0 || control<0 || null<0 || dup2(null,1)<0 || dup2(null,2)<0) return 1;
    close(null);
    if (!isolate()) return 2;
    pthread_t images;
    if (pthread_create(&images, NULL, send_images, NULL)) return 3;
    int firstPlay = 0, broken = 0, isFolder = load_folder();
open_disc:;
    BLURAY *bd=bd_init();
    if (!bd) return 3;
    bd_set_player_setting(bd,BLURAY_PLAYER_SETTING_PERSISTENT_STORAGE,0);
    bd_set_player_setting_str(bd,BLURAY_PLAYER_CACHE_ROOT,getenv("TMPDIR"));
    bd_set_player_setting_str(bd,BLURAY_PLAYER_SETTING_MENU_LANG,"zho");
    bd_set_player_setting_str(bd,BLURAY_PLAYER_SETTING_COUNTRY_CODE,"CN");
    bd_set_player_setting(bd,BLURAY_PLAYER_SETTING_REGION_CODE,region());
    if (!(isFolder ? bd_open_files(bd,NULL,folder_open_dir,folder_open) : bd_open_stream(bd,NULL,blocks))) {
        bd_close(bd);
        return isFolder ? fail(NO_MENU,5) : play_dvd();
    }
    const BLURAY_DISC_INFO *info=bd_get_disc_info(bd);
    // 解密后的原盘常保留 AACS 目录，不能据此判定加密。真正加密的数据会在读取时报告。
    if (!info || !info->bluray_detected || info->no_menu_support) return fail(NO_MENU,5);
    if (!info->top_menu_supported && !info->first_play_supported)
        return fail(info->bdj_detected && !info->bdj_handled ? NO_JAVA : NO_MENU,6);
    if (info->top_menu && info->top_menu->bdj && !info->bdj_handled) return fail(NO_JAVA,6);
    bd_register_overlay_proc(bd,NULL,overlay);
    bd_register_argb_overlay_proc(bd,NULL,argb,NULL);
    if (!bd_play(bd)) return fail(MENU_FAILED,7);
    // Java 首播会自行初始化语言页和主菜单。此时再发主菜单命令会同时启动两个入口。
    int java_start=info->first_play && info->first_play->bdj && info->top_menu && info->top_menu->bdj;
    if (info->top_menu_supported && !firstPlay && !java_start) bd_menu_call(bd,-1);

    unsigned serial=0, playlist=0, audio=0, sub=0, show_sub=0;
    int pending=0, reading=0, waiting=0, still=0, draining=0, notifyEnd=0;
    int menu_open=0, menu_input=0, confirming=0, at_top=0;
    MenuSelection selection={0};
    uint8_t data[61440];
    struct pollfd fd={control,POLLIN,0};
    for (;;) {
        int ready=poll(&fd,1,(pending || reading) ? 0 : 16);
        if (ready<0 || (fd.revents & (POLLHUP|POLLERR|POLLNVAL))) break;
        BD_EVENT ev={0};
        // 静止画面或片段结束后，Java 仍可能打开菜单或切换片段。只取排队的事件，
        // 不推进导航虚拟机，也不向前读取视频，避免短菜单循环重载。
        if (info->bdj_detected && (ready || waiting==1)) bd_get_event(bd,&ev);
        if (waiting==1 && !ready && !ev.event) continue;
        if (ready && !ev.event) {
            uint32_t cmd[3];
            transfer(control,cmd,sizeof(cmd),0);
            if (menu_open && (cmd[0]==CLICK || cmd[0]==KEY)) {
                menu_input=1;
                confirming = cmd[0]==CLICK || cmd[1]==BD_VK_ENTER;
                selection = (MenuSelection){.enabled=UINT32_MAX};
            }
            switch (cmd[0]) {
                case PULL: if (waiting) continue; if (cmd[1]==serial) reading=1; break;
                case CONTINUE:
                    if (cmd[1]==serial && waiting) {
                        draining = waiting == 2;
                        if (still) bd_read_skip_still(bd);
                        waiting=still=0;
                        pending=1;
                    }
                    break;
                case POINTER: case CLICK:
                    bd_mouse_select(bd,-1,cmd[1],cmd[2]);
                    if (cmd[0]==CLICK) bd_user_input(bd,-1,BD_VK_MOUSE_ACTIVATE);
                    break;
                case KEY: bd_user_input(bd,-1,cmd[1]); break;
                case ROOT: waiting=0; bd_menu_call(bd,-1); break;
                case SKIP: {
                    // 跳到末尾再走正常的结束流程，盘内程序才会收到片头播完的通知。
                    uint64_t size=bd_get_title_size(bd);
                    if (cmd[1]!=serial || !serial || pending) break;
                    draining=waiting!=1;
                    if (still) bd_read_skip_still(bd);
                    else if (!waiting && size>6144) bd_seek(bd,size-6144);
                    waiting=still=reading=0;
                    pending=1;
                    break;
                }
                default: return 0;
            }
        }
        // 菜单消息独立于解码器的预读。只有播放端需要数据时才向前读，静止菜单也能接收按键。
        int n=ev.event ? 0 : bd_read_ext(bd,NULL,0,&ev);
        if (!ev.event && notifyEnd) {
            // libbluray 在片头结束后的下一次非空读取才通知 Java 菜单，单独轮询事件不会触发。
            notifyEnd=0;
            n=bd_read_ext(bd,data,sizeof(data),&ev);
            if (ev.event==BD_EVENT_END_OF_TITLE) continue;
        } else if (!ev.event && (pending || reading) && !waiting) {
            // 留住最后一个扇区组，直到画面播完。否则短菜单在预读结束时就不再接受点击。
            uint64_t size=bd_get_title_size(bd), offset=bd_tell(bd);
            unsigned length=sizeof(data);
            if (!pending && !draining && size>offset && size-offset<=length+6144) {
                if (size-offset<=6144) {
                    waiting=2; reading=0;
                    send_packet(END,serial,0,0,NULL,0);
                    continue;
                }
                length=(unsigned)(size-offset-6144);
            }
            n=bd_read_ext(bd,data,length,&ev);
        }
        // 混合盘的 HDMV 主菜单可能只是空指令，必须由首次播放入口启动 Java 菜单。
        // HDMV 指令同步执行完且事件已读空才重试，不能打断已跳转的异步 Java 标题。
        if (ev.event==BD_EVENT_TITLE) at_top=ev.param==BLURAY_TITLE_TOP_MENU;
        int empty_top=at_top && info->top_menu && !info->top_menu->bdj &&
                      !ev.event && !n && !pending && !menu_open;
        int hdmv_error=!info->bdj_detected && (n<0 || ev.event==BD_EVENT_ERROR);
        if (!firstPlay && !serial && info->first_play_supported && info->top_menu_supported &&
            (empty_top || hdmv_error)) {
            firstPlay=1;
            bd_close(bd);
            goto open_disc;
        }
        if (n<0) return fail(UNREADABLE,8);
        if (ev.event >= 0x10000u && ev.event < 0x11000u) {
            if (confirming && menu_open && !pending)
                menu_selection(&selection,ev.event - 0x10000u,ev.param);
        }
        switch (ev.event) {
            case BD_EVENT_ENCRYPTED: return fail(ENCRYPTED,8);
            case BD_EVENT_ERROR: return fail(ev.param==BD_ERROR_BDJ ? JAVA_FAILED : MENU_FAILED,8);
            case BD_EVENT_READ_ERROR:
                // 单个坏块会被跳过，连续读不出来才算失败。
                if (++broken>64) return fail(UNREADABLE,8);
                break;
            case BD_EVENT_PLAYLIST:
                menu_input=confirming=0;
                playlist=ev.param;
                pending=1; reading=waiting=still=draining=notifyEnd=0;
                break;
            case BD_EVENT_SEEK:
                if (playlist || serial) {pending=1; waiting=still=0;}
                break;
            case BD_EVENT_MENU:
                menu_open=ev.param;
                send_packet(MENU,ev.param,0,0,NULL,0);
                break;
            // 部分盘选择后停在设置页，不会立刻打开正片。把变化单独传回，不能用菜单背景的轨道覆盖正片。
            case BD_EVENT_AUDIO_STREAM:
                audio=ev.param;
                if (menu_input && !pending && audio>=1 && audio<=32)
                    send_packet(SELECTION,audio,0,0,NULL,0);
                break;
            case BD_EVENT_PG_TEXTST_STREAM: case BD_EVENT_PG_TEXTST:
                if (ev.event==BD_EVENT_PG_TEXTST_STREAM) sub=ev.param;
                else show_sub=ev.param;
                if (menu_input && !pending && (!show_sub || (sub>=1 && sub<=255)))
                    send_packet(SELECTION,0,show_sub ? sub : 0,1,NULL,0);
                break;
            case BD_EVENT_STILL_TIME: case BD_EVENT_END_OF_TITLE:
                if (draining && ev.event==BD_EVENT_END_OF_TITLE) {
                    draining=0; pending=0; notifyEnd=info->bdj_detected;
                    continue;
                }
                still=ev.event==BD_EVENT_STILL_TIME;
                if (still) draining=0;
                waiting=1; reading=pending=0;
                send_packet(END,serial,still,ev.param,NULL,0);
                break;
            case BD_EVENT_IDLE: usleep(20000); break;
        }
        if (n>0 && !draining) {
            if (pending) {
                pending=0;
                BLURAY_TITLE_INFO *title=bd_get_playlist_info(bd,playlist,0);
                unsigned ms=title ? title->duration/90 : 0;
                // 4K 正片也常配高清菜单，只报告当前播放列表自身的视频格式。
                const BLURAY_CLIP_INFO *clip=title && title->clip_count ? title->clips : NULL;
                const BLURAY_STREAM_INFO *video=clip && clip->video_stream_count ? clip->video_streams : NULL;
                unsigned hd_video=video &&
                    (video->coding_type==BLURAY_STREAM_TYPE_VIDEO_HEVC || video->coding_type==BLURAY_STREAM_TYPE_VIDEO_H264) &&
                    (video->format==BLURAY_VIDEO_FORMAT_720P || video->format==BLURAY_VIDEO_FORMAT_1080P ||
                     video->format==BLURAY_VIDEO_FORMAT_1080I || video->format==BLURAY_VIDEO_FORMAT_2160P);
                if (title) bd_free_title_info(title);
                send_packet(TITLE,title_index(bd,playlist),hd_video,0,NULL,0);
                send_packet(TRACKS,audio,sub,show_sub,NULL,0);
                send_packet(PLAYLIST,++serial,ms,bd_tell_time(bd)/90,NULL,0);
            }
            send_packet(VIDEO,serial,0,0,data,n);
            reading=broken=0;
        }
    }
    return 0;
}
