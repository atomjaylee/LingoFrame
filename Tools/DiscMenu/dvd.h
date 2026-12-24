// DVD 菜单的背景和按钮文字在 VOB 视频里，光盘导航包另行提供按键区域与跳转命令。
#include <dvdnav/dvdnav.h>

static int dvd_seek(void *opaque, uint64_t offset) {
    if (offset % 2048 || offset / 2048 > INT_MAX) return -1;
    *(int *)opaque = (int)(offset / 2048);
    return 0;
}

static int dvd_read(void *opaque, void *buffer, int length) {
    int *position = opaque;
    if (length <= 0 || length % 2048 || *position > INT_MAX - length / 2048) return -1;
    int count = blocks(NULL, buffer, *position, length / 2048);
    if (count <= 0) return -1;
    *position += count;
    return 2048 * count;
}

typedef struct {
    dvdnav_t *nav;
    unsigned width, height, canvas, serial;
    int selected;
} DVDMenu;

static int dvd_buttons(pci_t *pci) {
    return pci && pci->hli.hl_gi.hli_ss && pci->hli.hl_gi.btn_ns > 0 && pci->hli.hl_gi.btn_ns <= 36;
}

static void dvd_focus(DVDMenu *m) {
    pci_t *pci = dvdnav_get_current_nav_pci(m->nav);
    int32_t selected = 0;
    dvdnav_highlight_area_t area;
    if (!dvd_buttons(pci) || !m->canvas || !m->width ||
        dvdnav_get_current_highlight(m->nav, &selected) != DVDNAV_STATUS_OK ||
        selected == m->selected ||
        dvdnav_get_highlight_area(pci, selected, 0, &area) != DVDNAV_STATUS_OK) return;
    m->selected = selected;
    if (ig.w != m->canvas || ig.h != m->height) resize(&ig, m->canvas, m->height);
    if (!ig.pixels) return;
    memset(ig.pixels, 0, ig.w * ig.h * 4);
    mark(&ig, 0, 0, ig.w, ig.h);
    unsigned left = area.sx * ig.w / m->width, right = area.ex * ig.w / m->width;
    for (unsigned y = area.sy; y <= area.ey && y < ig.h; y++) {
        for (unsigned x = left; x <= right && x < ig.w; x++) {
            int edge = x-left < 2 || right-x < 2 || y-area.sy < 2 || area.ey-y < 2;
            ig.pixels[y*ig.w+x] = premultiply(edge ? 0xffffdf5a : 0x30ffdf5a);
        }
    }
    display(&ig);
}

// 返回 1 表示导航跳转，需要重新开始送视频。
static int dvd_command(DVDMenu *m, uint32_t cmd[3]) {
    dvdnav_t *nav = m->nav;
    pci_t *pci = dvdnav_get_current_nav_pci(nav);
    if (cmd[0] == ROOT || (cmd[0] == KEY && cmd[1] == BD_VK_POPUP)) {
        return dvdnav_menu_call(nav, DVD_MENU_Root) == DVDNAV_STATUS_OK ||
               dvdnav_menu_call(nav, DVD_MENU_Title) == DVDNAV_STATUS_OK;
    }
    if (cmd[0] == SKIP) return cmd[1] == m->serial && dvdnav_next_pg_search(nav) == DVDNAV_STATUS_OK;
    if (!dvd_buttons(pci)) return 0;
    if (cmd[0] == POINTER || cmd[0] == CLICK) {
        if (!m->canvas || cmd[1] >= m->canvas || cmd[2] >= m->height) return 0;
        int x = cmd[1] * m->width / m->canvas;
        if (cmd[0] == CLICK) return dvdnav_mouse_activate(nav, pci, x, cmd[2]) == DVDNAV_STATUS_OK;
        dvdnav_mouse_select(nav, pci, x, cmd[2]);
    } else if (cmd[0] == KEY) {
        switch (cmd[1]) {
            case BD_VK_LEFT: dvdnav_left_button_select(nav, pci); break;
            case BD_VK_RIGHT: dvdnav_right_button_select(nav, pci); break;
            case BD_VK_UP: dvdnav_upper_button_select(nav, pci); break;
            case BD_VK_DOWN: dvdnav_lower_button_select(nav, pci); break;
            case BD_VK_ENTER: return dvdnav_button_activate(nav, pci) == DVDNAV_STATUS_OK;
        }
    }
    dvd_focus(m);
    return 0;
}

static int play_dvd(void) {
    DVDMenu m = {0};
    int pos = 0;
    dvdnav_stream_cb cb = {.pf_seek=dvd_seek, .pf_read=dvd_read};
    if (dvdnav_open_stream(&m.nav, &pos, &cb) != DVDNAV_STATUS_OK) {
        send_packet(ERROR_DISC,0,0,0,NULL,0); // NO_MENU
        return 10;
    }
    dvdnav_t *nav = m.nav;
    dvdnav_menu_language_select(nav,"zh");
    dvdnav_set_readahead_flag(nav,1);
    struct pollfd fd = {control,POLLIN,0};
    static unsigned char video[512 * 1024];
    unsigned used = 0, duration = 0, start = 0;
    int reading = 1, waiting = 0, pending = 1, title = 0, tried = 0;
    for (;;) {
        int ready = poll(&fd,1,reading ? 0 : -1);
        if (ready < 0 || (fd.revents & (POLLHUP|POLLERR|POLLNVAL))) break;
        if (ready) {
            uint32_t cmd[3];
            transfer(control,cmd,sizeof(cmd),0);
            if (cmd[0] == PULL) {
                if (cmd[1] == m.serial && !waiting) reading = 1;
            } else if (cmd[0] == CONTINUE) {
                if (cmd[1] == m.serial && waiting) {
                    if (waiting == DVDNAV_STILL_FRAME) dvdnav_still_skip(nav);
                    else dvdnav_wait_skip(nav);
                    reading = pending = 1;
                    waiting = 0;
                }
            } else if (dvd_command(&m,cmd)) {
                reading = pending = 1;
                waiting = used = 0;
            }
        }
        if (!reading) continue;
        int32_t event, length;
        union { unsigned char bytes[2048]; dvdnav_cell_change_event_t cell; dvdnav_still_event_t still; } block;
        if (dvdnav_get_next_block(nav,block.bytes,&event,&length) != DVDNAV_STATUS_OK) break;
        switch (event) {
            case DVDNAV_CELL_CHANGE: {
                int32_t part = 0;
                dvdnav_current_title_info(nav,&title,&part);
                if (!tried) {
                    tried = 1;
                    if (dvdnav_menu_call(nav,DVD_MENU_Root) == DVDNAV_STATUS_OK) continue;
                }
                duration = block.cell.pgc_length > 0 ? block.cell.pgc_length/90 : 0;
                int64_t ticks = dvdnav_get_current_time(nav);
                start = ticks > 0 ? ticks / 90 : 0;
                dvdnav_get_video_resolution(nav,&m.width,&m.height);
                m.canvas = m.height * (dvdnav_get_video_aspect(nav) == 3 ? 16 : 12) / 9;
                break;
            }
            case DVDNAV_HOP_CHANNEL: case DVDNAV_VTS_CHANGE:
                pending = 1; used = 0;
                if (m.selected) {
                    m.selected = 0;
                    resize(&ig,0,0);
                    display(&ig);
                    send_packet(MENU,0,0,0,NULL,0);
                }
                break;
            case DVDNAV_HIGHLIGHT: dvd_focus(&m); break;
            case DVDNAV_NAV_PACKET: {
                pci_t *pci = dvdnav_get_current_nav_pci(nav);
                if (dvd_buttons(pci) && !m.selected) {
                    send_packet(MENU,1,0,0,NULL,0);
                    dvd_focus(&m);
                }
                break;
            }
            case DVDNAV_BLOCK_OK:
                if (length != 2048) return 11;
                memcpy(video+used,block.bytes,2048);
                used += 2048;
                break;
            case DVDNAV_WAIT:
                // 静态菜单只有一帧。先确认同步点，不能把紧随其后的静止指令一起跳过。
                if (pending) dvdnav_wait_skip(nav);
                else waiting = event;
                break;
            case DVDNAV_STILL_FRAME:
                if (pending && used && m.selected) {
                    send_packet(DVD_STILL,++m.serial,block.still.length,0,video,used);
                    waiting = event;
                    reading = used = 0;
                    continue;
                }
                if (!pending || used) waiting = event;
                else dvdnav_still_skip(nav);
                break;
            case DVDNAV_STOP: return 0;
        }
        if (used == sizeof(video) || (used >= 61440 && (!pending || !m.selected)) || (waiting && used)) {
            if (pending) {
                int audio = dvdnav_get_active_audio_stream(nav);
                int sub = dvdnav_get_active_spu_stream(nav);
                send_packet(TRACKS,audio+1,sub+1,sub>=0,NULL,0);
                send_packet(PLAYLIST,++m.serial,duration,start,NULL,0);
                pending = 0;
            }
            for (unsigned i=0; i<used; i+=61440)
                send_packet(VIDEO,m.serial,0,0,video+i,used-i<61440 ? used-i : 61440);
            used = reading = 0;
        }
        if (waiting) {
            int freeze = waiting == DVDNAV_STILL_FRAME;
            unsigned seconds = freeze && block.still.length < 255 ? block.still.length : 0;
            send_packet(END,m.serial,freeze,seconds,NULL,0);
            reading = 0;
        }
    }
    dvdnav_close(nav);
    return 0;
}
