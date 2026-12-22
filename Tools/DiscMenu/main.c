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

enum { BLOCK = 1, IMAGE, PLAYLIST, VIDEO, END, ERROR_DISC, TRACKS, MENU, DVD_STILL };
enum { PULL = 1, CONTINUE, POINTER, CLICK, KEY, ROOT };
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

static int blocks(void *ctx, void *buf, int lba, int count) {
    if (lba < 0 || count < 1) return -1;
    pthread_mutex_lock(&disk_lock);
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
    pthread_mutex_unlock(&disk_lock);
    return done;
}

typedef struct { unsigned w, h; uint32_t *pixels; } Plane;
static Plane ig, java, background;

static void resize(Plane *p, unsigned w, unsigned h) {
    free(p->pixels);
    *p = (Plane){0};
    if (!w || !h || w > 4096 || h > 2160) return;
    p->pixels = calloc(w * h, 4);
    if (p->pixels) { p->w = w; p->h = h; }
}

static void display(Plane *p) {
    send_packet(IMAGE, p->w, p->h, p == &background, p->pixels, p->w * p->h * 4);
}

static unsigned clamp(int n) { return n < 0 ? 0 : n > 255 ? 255 : n; }

// YCrCb 调色板转成 RGBA，菜单按钮按原盘坐标覆盖在视频上。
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
        return;
    }
    if (o->x + o->w > p->w || o->y + o->h > p->h) return;
    if (o->cmd == BD_OVERLAY_WIPE) {
        for (int y=0; y<o->h; y++) memset(p->pixels+(y+o->y)*p->w+o->x, 0, o->w*4);
        return;
    }
    if (o->cmd != BD_OVERLAY_DRAW || !o->palette || !o->img) return;
    uint32_t colors[256] = {0};
    for (int i=0; i<255; i++) {
        BD_PG_PALETTE_ENTRY c = o->palette[i];
        int y=298*(c.Y-16), r=c.Cr-128, b=c.Cb-128;
        colors[i] = clamp((y+459*r+128)>>8) | clamp((y-55*b-136*r+128)>>8)<<8 |
                    clamp((y+541*b+128)>>8)<<16 | (uint32_t)c.T<<24;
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
            for (unsigned y=0;y<o->h;y++) for (unsigned x=0;x<o->w;x++) {
                uint32_t c=o->argb[y*o->stride+x];
                p->pixels[(o->y+y)*p->w+o->x+x]=(c&0xff00ff00)|((c&255)<<16)|((c>>16)&255);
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

int main(void) {
    // 留出标准输出和错误输出给 JVM，避免日志混进二进制消息。
    output=dup(1);
    control=dup(2);
    int null=open("/dev/null",O_WRONLY);
    if (output<0 || control<0 || null<0 || dup2(null,1)<0 || dup2(null,2)<0) return 1;
    close(null);
    if (!isolate()) return 2;
    int firstPlay = 0;
open_disc:;
    BLURAY *bd=bd_init();
    if (!bd) return 3;
    bd_set_player_setting(bd,BLURAY_PLAYER_SETTING_PERSISTENT_STORAGE,0);
    bd_set_player_setting_str(bd,BLURAY_PLAYER_CACHE_ROOT,getenv("TMPDIR"));
    bd_set_player_setting_str(bd,BLURAY_PLAYER_SETTING_MENU_LANG,"zho");
    bd_set_player_setting_str(bd,BLURAY_PLAYER_SETTING_COUNTRY_CODE,"CN");
    if (!bd_open_stream(bd,NULL,blocks)) {
        bd_close(bd);
        return play_dvd();
    }
    const BLURAY_DISC_INFO *info=bd_get_disc_info(bd);
    if (!info || !info->bluray_detected || info->no_menu_support ||
        info->aacs_detected || info->bdplus_detected) return 5;
    if ((!info->top_menu_supported && !info->first_play_supported) ||
        (info->top_menu && info->top_menu->bdj && !info->bdj_handled)) {
        send_packet(ERROR_DISC,info->bdj_detected,0,0,NULL,0);
        return 6;
    }
    bd_register_overlay_proc(bd,NULL,overlay);
    bd_register_argb_overlay_proc(bd,NULL,argb,NULL);
    if (!bd_play(bd)) return 7;
    if (info->top_menu_supported && !firstPlay) bd_menu_call(bd,0);

    unsigned serial=0, playlist=0, audio=0, sub=0, show_sub=0;
    int pending=0, reading=0, waiting=0, still=0, draining=0, notifyEnd=0;
    uint8_t data[61440];
    struct pollfd fd={control,POLLIN,0};
    for (;;) {
        int ready=poll(&fd,1,(pending || reading) ? 0 : 30);
        if (ready<0 || (fd.revents & (POLLHUP|POLLERR|POLLNVAL))) break;
        // 暂停导航虚拟机，等待解码器把已读取的画面播完，避免短菜单循环重载。
        if (waiting==1 && !ready) continue;
        if (ready) {
            uint32_t cmd[3];
            transfer(control,cmd,sizeof(cmd),0);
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
                    bd_mouse_select(bd,0,cmd[1],cmd[2]);
                    if (cmd[0]==CLICK) bd_user_input(bd,0,BD_VK_MOUSE_ACTIVATE);
                    break;
                case KEY: bd_user_input(bd,0,cmd[1]); break;
                case ROOT: waiting=0; bd_menu_call(bd,0); break;
                default: return 0;
            }
        }
        // 菜单消息独立于解码器的预读。只有播放端需要数据时才向前读，静止菜单也能接收按键。
        BD_EVENT ev={0};
        int n=bd_read_ext(bd,NULL,0,&ev);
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
        // 部分 HDMV 光盘必须先运行片头中的初始化指令。直达菜单失败时，从干净的导航状态重试一次。
        if ((n<0 || ev.event==BD_EVENT_ERROR) && !firstPlay && !serial &&
            !info->bdj_detected && info->first_play_supported && info->top_menu_supported) {
            firstPlay=1;
            bd_close(bd);
            goto open_disc;
        }
        if (n<0) break;
        switch (ev.event) {
            case BD_EVENT_ERROR: case BD_EVENT_ENCRYPTED: case BD_EVENT_READ_ERROR: return 8;
            case BD_EVENT_PLAYLIST:
                playlist=ev.param;
                pending=1; reading=waiting=still=draining=notifyEnd=0;
                break;
            case BD_EVENT_SEEK:
                if (playlist || serial) {pending=1; waiting=still=0;}
                break;
            case BD_EVENT_MENU: send_packet(MENU,ev.param,0,0,NULL,0); break;
            case BD_EVENT_AUDIO_STREAM: audio=ev.param; break;
            case BD_EVENT_PG_TEXTST_STREAM: sub=ev.param; break;
            case BD_EVENT_PG_TEXTST: show_sub=ev.param; break;
            case BD_EVENT_STILL_TIME: case BD_EVENT_END_OF_TITLE:
                if (draining && ev.event==BD_EVENT_END_OF_TITLE) {
                    draining=0; pending=0; notifyEnd=info->bdj_detected;
                    continue;
                }
                still=ev.event==BD_EVENT_STILL_TIME;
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
                if (title) bd_free_title_info(title);
                send_packet(TRACKS,audio,sub,show_sub,NULL,0);
                send_packet(PLAYLIST,++serial,ms,bd_tell_time(bd)/90,NULL,0);
            }
            send_packet(VIDEO,serial,0,0,data,n);
            reading=0;
        }
    }
    return 0;
}
