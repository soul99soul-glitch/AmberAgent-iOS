#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
exec python3 - "$@" <<'PY'
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import sys

parser = argparse.ArgumentParser(prog="sync_amber_manual.sh",
    description="默认镜像 Amber 手册至 Android 和鸿蒙，仅清理各自 amber-manual 目录中的多余文件。")
mode = parser.add_mutually_exclusive_group()
mode.add_argument("--check", action="store_true", help="只读比对三仓文件列表和 SHA-256")
mode.add_argument("--check-source", action="store_true", help="只校验手册源文件与章节索引")
mode.add_argument("--check-lengths", action="store_true", help="只读检查云端 use_skill 返回长度")
args = parser.parse_args()
source = Path("docs/skills/amber-manual")
root = Path(os.environ.get("AMBER_REPOS_ROOT") or Path.cwd().parent).expanduser().absolute()
targets = [
    root / "amberagent-Android/app/src/main/assets/builtin-skills/amber-manual",
    root / "amber-harmony-preview/harmony/entry/src/main/resources/rawfile/builtin-skills/amber-manual",
]

def manifest(folder):
    if folder.is_symlink() or not folder.is_dir():
        sys.exit(f"手册目录缺失或为符号链接 {folder}")
    result = {}
    for file in sorted(folder.rglob("*")):
        if file.is_symlink():
            sys.exit(f"手册不允许符号链接 {file}")
        if file.is_file():
            result[file.relative_to(folder).as_posix()] = hashlib.sha256(file.read_bytes()).hexdigest()
    return result

expected = manifest(source)
if "SKILL.md" not in expected:
    sys.exit("源手册缺少 SKILL.md")
index = (source / "SKILL.md").read_text(encoding="utf-8")
header, separator, _ = index.partition("\n---\n")
refs = sorted(file.relative_to(source).as_posix() for file in source.glob("references/*.md"))
if (len(refs) != 9 or set(expected) != {"SKILL.md", *refs}
        or not separator or not header.startswith("---\n") or "name: amber-manual" not in header.splitlines()
        or header.partition("\nread-resources:\n")[2].splitlines() != [f"  - {ref}" for ref in refs]
        or any(not ref.startswith(f"references/{number:02}-")
               or not (source / ref).read_text(encoding="utf-8").strip() for number, ref in enumerate(refs, 1))):
    sys.exit("源手册应仅包含 SKILL.md 和索引列出的 01–09 九章")
print("源手册校验通过，含 9 章")
# Match CloudManual.tool and Kotlin String.length (UTF-16 code units, including JSON escaping).
REGULAR_LIMIT = 8000
HARD_LIMIT = 10000
lengths = {}
for path in ["SKILL.md", *refs]:
    content = (source / path).read_bytes().decode("utf-8")
    payload = json.dumps({"ok": True, "path": path, "content": content}, ensure_ascii=False, separators=(",", ":"))
    lengths[path] = len(payload.encode("utf-16-le")) // 2
    if args.check_lengths:
        note = ""
        if lengths[path] > HARD_LIMIT:
            note = f" [超出硬上限 {HARD_LIMIT}]"
        elif lengths[path] > REGULAR_LIMIT:
            note = f" [提示：超出常规 {REGULAR_LIMIT}]"
        print(f"{path} {lengths[path]}/{REGULAR_LIMIT}（硬上限 {HARD_LIMIT}）{note}")
    elif lengths[path] > HARD_LIMIT:
        print(f"{path} {lengths[path]}/{HARD_LIMIT}")
    elif lengths[path] > REGULAR_LIMIT:
        print(f"提示：{path} {lengths[path]}/{REGULAR_LIMIT}（未超硬上限 {HARD_LIMIT}）")
longest = max(lengths, key=lengths.get)
if lengths[longest] > HARD_LIMIT:
    sys.exit(f"云端 use_skill 返回超出硬上限 {HARD_LIMIT} 字符，请精简手册")
print(f"最长 {longest} {lengths[longest]}/{REGULAR_LIMIT}（硬上限 {HARD_LIMIT}）")
if args.check_source or args.check_lengths:
    sys.exit(0)

for target in targets:
    if target.resolve() != target or not target.parent.parent.is_dir():
        sys.exit(f"请检查目标仓路径 {target}")
    if target.exists():
        manifest(target)
failed = False
for target in targets:
    if not args.check:
        target.mkdir(parents=True, exist_ok=True)
        shutil.copytree(source, target, dirs_exist_ok=True)
        for item in sorted(target.rglob("*"), reverse=True):
            if not (source / item.relative_to(target)).exists():
                if item.is_dir():
                    item.rmdir()
                else:
                    item.unlink()
    actual = manifest(target)
    for name in sorted(expected.keys() | actual.keys()):
        if expected.get(name) != actual.get(name):
            print(f"不一致 {target / name}", file=sys.stderr)
            failed = True
if failed:
    sys.exit(1)
print("三仓手册文件列表与 SHA-256 一致")
PY
