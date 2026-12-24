#!/usr/bin/env python3
"""生成菜单端到端测试用的小型蓝光盘，不含任何影片内容。依赖 ffmpeg、hdiutil，先运行 Tools/DiscMenu/build.sh。

menu/  图形菜单：正片 90 秒、加长版 80 秒、花絮 25 秒，附带一个残留的 AACS 目录
intro/ 同上，但打开菜单前先播放 8 秒片头
java/  Java 菜单
mixed/ 直达主菜单无动作，需由首次播放指令启动 Java 菜单
still-java/ 背景停在静止画面后，Java 才显示按钮
loop-java/ Java 菜单循环 3 秒背景，同时持续绘制动画
menu.iso 与 menu/ 内容相同
audio.iso 两条立即出声和一条延迟 6 秒的 5.1 测试音轨
"""
from pathlib import Path
from struct import pack
import shutil
import subprocess
import sys

here = Path(__file__).resolve().parent
build = here.parents[2] / 'build' / 'DiscMenu'
out = build / 'test'
PLAYLISTS = {1: 90, 2: 25, 3: 25, 4: 80, 5: 8}
MENU = 3


def w(n): return pack('>H', n)
def l(n): return pack('>I', n)
def n3(n): return l(n)[1:]
def size2(x): return w(len(x)) + x
def size4(x): return l(len(x)) + x
def nav(op, x): return pack('>III', op, x, 0)
def play(n): return nav(0x22800000, n)
def jump_title(n): return nav(0x21810000, n)
def program(*commands): return w(0) + w(len(commands)) + b''.join(commands)
def hdmv(n): return l(1 << 30) + w(0 if n else 0x4000) + w(n) + l(0)
def bdj(name): return l(2 << 30) + w(0xC000) + name + bytes(1)


def index(first, top, titles):
    return b'INDX0200' + l(78) + bytes(28) + size4(bytes(34)) + size4(first + top + w(len(titles)) + b''.join(titles))


# 三个按钮从上到下依次是正片、花絮、加长版，正常状态和选中状态用两种颜色。
def button(n, y):
    up, down = (n - 2) % 3 + 1, n % 3 + 1
    return (w(n) + b'\x01' + pack('>HHBHHHHHH', n, n, 0, 80, y, up, down, n, n)
            + w(1) + w(65535) + bytes([0, 255]) + w(2) + w(65535) + bytes([0, 255]) + w(2) + w(65535)
            + w(1) + jump_title(n))


def menu_graphics():
    page = bytes(14) + pack('>BHHBB', 0, 1, 65535, 0, 3) + button(1, 60) + button(2, 150) + button(3, 240)
    composition = bytes([128, 0, 0, 0, 1]) + page
    composition = pack('>HHBHBB', 640, 360, 32, 0, 128, 192) + n3(len(composition)) + composition
    counter, result = 0, b''

    def segment(kind, data): return bytes([kind]) + size2(data)

    def bitmap(n):
        shape = w(120) + w(44) + bytes([0, 192, 120, n, 0, 0]) * 44
        return segment(0x15, w(n) + bytes([0, 192]) + n3(len(shape)) + shape)

    palette = segment(0x14, bytes([0, 0, 1, 82, 128, 128, 255, 2, 205, 64, 102, 255]))
    for data in [segment(0x18, composition), palette, bitmap(1), bitmap(2), segment(128, b'')]:
        pes = b'\0\0\1\xbd' + size2(bytes.fromhex('8080052100010001') + data)
        for i in range(0, len(pes), 184):
            part = pes[i:i + 184]
            fill = 184 - len(part)
            head = bytes([71, 84 if i == 0 else 20, 0, (48 if fill else 16) + counter % 16])
            result += bytes(4) + head + ((bytes([fill - 1]) + b'\0' * (fill - 1)) if fill else b'') + part
            counter += 1
    return result + (bytes(4) + bytes.fromhex('471fff10') + bytes(184)) * (-len(result) // 192 % 32)


def video(seconds):
    path = out / f'{seconds}.m2ts'
    subprocess.run(['ffmpeg', '-v', 'error', '-y', '-f', 'lavfi', '-i', f'testsrc=size=640x360:rate=24:duration={seconds}',
                    '-c:v', 'libx264', '-preset', 'veryfast', '-crf', '34', '-g', '24', '-bf', '0', '-pix_fmt', 'yuv420p',
                    '-muxdelay', '0', '-muxpreload', '0', '-mpegts_m2ts_mode', '1', '-streamid', '0:4113',
                    '-f', 'mpegts', str(path)], check=True)
    data = path.read_bytes()
    path.unlink()
    return data + (bytes(4) + bytes.fromhex('471fff10') + bytes(184)) * (-(len(data) // 192) % 32)


def write_streams(base, clips, still=False, playlists=PLAYLISTS):
    for name in ('PLAYLIST', 'CLIPINF', 'STREAM'):
        (base / name).mkdir(parents=True)
    for number, seconds in playlists.items():
        name, ticks, menu = f'{number:05d}', seconds * 45000, number == MENU
        clip = (menu_graphics() if menu else b'') + clips[seconds]
        (base / 'STREAM' / f'{name}.m2ts').write_bytes(clip)
        info = size4(bytes([0, 0, 1, 1]) + l(0) + l(1000000) + l(len(clip) // 192) + bytes(130))
        sequence = size4(bytes([0, 1]) + l(0) + bytes([1, 0]) + w(0x1001) + l(0) + l(0) + l(ticks))
        streams = size4(bytes([0, 1]) + l(0) + w(256) + bytes([1, 0]) + w(0x1011) + bytes([5, 27, 0x62, 0x30, 0, 0]))
        points = size4(w(1) + w(1) + w(0x1011) + w(4) + l((1 << 18) + 1) + l(14) + l(12) + l(0) + l(0) + l(0))
        a = 40 + len(info)
        b, c = a + len(sequence), a + len(sequence) + len(streams)
        (base / 'CLIPINF' / f'{name}.clpi').write_bytes(
            b'HDMV0200' + l(a) + l(b) + l(c) + l(c + len(points)) + bytes(16) + info + sequence + streams + points + l(0))
        table = size2(bytes([0, 0, 1, 0, 0, int(menu)]) + bytes(8) + bytes.fromhex('03011011021b62')
                      + (bytes.fromhex('030114000491656e67') if menu else b''))
        entry = name.encode() + b'M2TS' + w(1) + bytes(1) + l(0) + l(ticks)
        # Java 测试盘在片头末尾无限静止，按钮稍后才出现。
        mode = 2 if still and number == 5 else 0
        item = size2(entry + bytes(9) + bytes([mode]) + w(0) + table)
        items = size4(w(0) + w(1) + w(0) + item)
        marks = size4(w(1) + bytes([0, 1]) + w(0) + l(0) + w(65535) + l(0))
        (base / 'PLAYLIST' / f'{name}.mpls').write_bytes(
            b'MPLS0200' + l(58) + l(58 + len(items)) + bytes(24) + size4(bytes([0, 1]) + bytes(12)) + items + marks)


def audio_disc():
    # 恒定码率使第三轨首包落在 4～8 MB 之间，验证逐级探测和跨线路切换。
    clip = out / 'audio.m2ts'
    silence = ['-f', 'lavfi', '-i', 'anullsrc=r=48000:cl=5.1']
    subprocess.run(['ffmpeg', '-v', 'error', '-y', '-f', 'lavfi', '-i', 'testsrc2=size=1280x720:rate=24',
                    *silence, '-itsoffset', '6', *silence, '-map', '0:v', '-map', '1:a', '-map', '1:a', '-map', '2:a',
                    '-t', '36', '-c:v', 'libx264', '-preset', 'ultrafast', '-g', '24', '-b:v', '7M',
                    '-minrate', '7M', '-maxrate', '7M', '-bufsize', '1M', '-x264-params', 'nal-hrd=cbr',
                    '-c:a', 'ac3', '-b:a', '384k', '-muxdelay', '0', '-muxpreload', '0', '-mpegts_m2ts_mode', '1',
                    clip], check=True)
    root = out / 'audio'
    write_streams(root / 'BDMV', {36: clip.read_bytes()}, playlists={1: 36})
    clip.unlink()
    subprocess.run(['hdiutil', 'makehybrid', '-quiet', '-udf', '-udf-volume-name', 'PIXONTEST',
                    '-o', out / 'audio.iso', root], check=True)
    shutil.rmtree(root)


def graphic_disc(root, clips, intro):
    base = root / 'BDMV'
    write_streams(base, clips)
    (base / 'index.bdmv').write_bytes(index(hdmv(0), hdmv(0), [hdmv(1), hdmv(2), hdmv(3)]))
    top = program(*([play(5)] if intro else []), play(MENU), jump_title(0))
    objects = [top] + [program(play(n), jump_title(0)) for n in (1, 2, 4)]
    (base / 'MovieObject.bdmv').write_bytes(b'MOBJ0200' + bytes(32) + size4(l(0) + w(len(objects)) + b''.join(objects)))


def mixed_disc(root):
    shutil.copytree(out / 'java', root)
    base = root / 'BDMV'
    (base / 'index.bdmv').write_bytes(index(hdmv(0), hdmv(1), [bdj(b'00000')]))
    objects = program(jump_title(1)) + program(nav(0, 0))
    (base / 'MovieObject.bdmv').write_bytes(b'MOBJ0200' + bytes(32) + size4(l(0) + w(2) + objects))


def java_disc(root, clips, still=False, name=b'TestMenu', playlists=PLAYLISTS):
    base = root / 'BDMV'
    write_streams(base, clips, still=still, playlists=playlists)
    (base / 'index.bdmv').write_bytes(index(bdj(b'00000'), bdj(b'00000'), [bdj(b'00000')]))
    (base / 'MovieObject.bdmv').write_bytes(b'MOBJ0200' + bytes(32) + size4(l(0) + w(1) + program(play(1))))
    app = (b'\x01\x10' + l(0x7fff0001) + w(0x4000) + bytes(10) + w(0x1000) + w(1) + bytes([1, 0, 0, 0])
           + b'\xff\xf0' + w(0) + bytes(2) + w(0) + b'\x0500000' + bytes(2)
           + bytes([len(name)]) + name + bytes(1) + bytes(2))
    (base / 'BDJO').mkdir()
    (base / 'BDJO' / '00000.bdjo').write_bytes(
        b'BDJO0200' + bytes(40) + size4(b'00000' + b'\x10' + bytes(4)) + size4(b'\x01\x00' + b'\x0100000***' + bytes(3))
        + size4(l(1 << 20)) + size4(b'\x01\x00' + app) + bytes(4) + w(1) + b'.')
    home = next(build.glob(f'jdk-*-{subprocess.check_output(["uname", "-m"], text=True).strip()}')) / 'Contents/Home/bin'
    library = next((build / 'Contents/Resources/DiscMenu').glob('libbluray-j2se-*.jar'))
    classes = out / 'classes'
    subprocess.run([home / 'javac', '-nowarn', '-source', '8', '-target', '8', '-encoding', 'UTF-8', '-cp', library,
                    '-d', classes, here / 'TestMenu.java', here / 'StillMenu.java', here / 'LoopMenu.java'], check=True)
    (base / 'JAR').mkdir()
    subprocess.run([home / 'jar', 'cf', base / 'JAR' / '00000.jar', '-C', classes, '.'], check=True)
    shutil.rmtree(classes)


if __name__ == '__main__':
    if out.exists():
        shutil.rmtree(out)
    out.mkdir(parents=True)
    clips = {seconds: video(seconds) for seconds in sorted(set(PLAYLISTS.values()))}
    graphic_disc(out / 'menu', clips, intro=False)
    # 解密后的原盘常保留这个目录，不应被当成加密盘。
    (out / 'menu' / 'AACS').mkdir()
    (out / 'menu' / 'AACS' / 'Unit_Key_RO.inf').write_bytes(bytes(64))
    subprocess.run(['hdiutil', 'makehybrid', '-quiet', '-udf', '-udf-volume-name', 'PIXONTEST',
                    '-o', out / 'menu.iso', out / 'menu'], check=True)
    audio_disc()
    graphic_disc(out / 'intro', clips, intro=True)
    java_disc(out / 'java', clips)
    mixed_disc(out / 'mixed')
    java_disc(out / 'still-java', clips, still=True, name=b'StillMenu')
    java_disc(out / 'loop-java', clips | {3: video(3)}, name=b'LoopMenu', playlists={1: 90, 6: 3})
    print('测试原盘已生成：', out, file=sys.stderr)
