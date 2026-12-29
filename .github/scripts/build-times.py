"""只恢复内容没变的构建输入时间，避免新检出把所有 Swift 文件标成已修改。"""
import hashlib
import json
from pathlib import Path
import os
import subprocess
import sys

stamp = Path("build/input-times.json")


def inputs():
    files = subprocess.check_output([
        "git", "ls-files", "-z", "--", "App/Sources", "App/Resources", "App/Info.plist",
        "App/ELEnglish.entitlements", "Packages/*/Sources/*", "Packages/*/Package.swift", "project.yml",
    ])
    for name in files.split(b"\0"):
        if name:
            yield Path(os.fsdecode(name))
    yield Path("ELEnglish.xcodeproj/project.pbxproj")
    for checkout in Path("build/DerivedData/SourcePackages/checkouts").glob("*/"):
        # LibDovi 的头文件在包根目录的框架内，时间变化也会触发播放引擎重编。
        for root in (checkout / "Sources", *checkout.glob("*.xcframework")):
            for ext in ("*.swift", "*.h", "*.modulemap"):
                yield from root.rglob(ext)


def main(command):
    if command == "restore" and not stamp.exists():
        return
    previous = json.loads(stamp.read_text()) if command == "restore" else {}
    current = {}
    restored = 0
    for path in inputs():
        if path.is_symlink() or not path.is_file():
            continue
        digest = hashlib.sha256(path.read_bytes()).hexdigest()
        stat = path.stat()
        entry = previous.get(str(path))
        if entry and entry[0] == digest:
            os.utime(path, ns=(stat.st_atime_ns, entry[1]))
            restored += 1
        if command == "save":
            current[str(path)] = (digest, stat.st_mtime_ns)
    if command == "save":
        stamp.parent.mkdir(parents=True, exist_ok=True)
        stamp.write_text(json.dumps(current))
        print(f"保存了 {len(current)} 个构建输入的时间")
    else:
        print(f"恢复了 {restored} 个未改动文件的时间")


if __name__ == "__main__":
    if sys.argv[1:] not in (["save"], ["restore"]):
        raise SystemExit("用法：build-times.py save|restore")
    main(sys.argv[1])
