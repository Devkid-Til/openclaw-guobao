#!/usr/bin/env python3
"""
file_edit.py — 安全文件编辑工具

替代 edit 工具，支持大段精确替换和正则替换，自动备份，出错恢复。

用法:
  python3 file_edit.py <文件路径> --replace "旧文本" "新文本"
  python3 file_edit.py <文件路径> --replace-regex "模式" "替换"
  python3 file_edit.py <文件路径> --replace "旧" "新" --dry-run
  python3 file_edit.py --help
"""

import sys
import os
import re
import shutil
import argparse
from datetime import datetime

VERSION = "2026-05-03 v1"


def backup_file(filepath: str) -> str:
    """创建备份文件，返回备份路径。"""
    bak_path = f"{filepath}.bak"
    shutil.copy2(filepath, bak_path)
    return bak_path


def restore_from_backup(filepath: str, bak_path: str) -> None:
    """从备份恢复文件。"""
    if os.path.exists(bak_path):
        shutil.copy2(bak_path, filepath)
        os.remove(bak_path)


def do_exact_replace(content: str, old_text: str, new_text: str) -> tuple[str, int]:
    """精确文本替换，返回 (新内容, 替换次数)。"""
    count = content.count(old_text)
    if count == 0:
        return content, 0
    new_content = content.replace(old_text, new_text)
    return new_content, count


def do_regex_replace(content: str, pattern: str, replacement: str) -> tuple[str, int]:
    """正则替换，返回 (新内容, 替换次数)。"""
    try:
        new_content, count = re.subn(pattern, replacement, content)
        return new_content, count
    except re.error as e:
        raise ValueError(f"正则表达式错误: {e}")


def show_diff(content: str, new_content: str, filepath: str, max_lines: int = 20) -> None:
    """显示差异摘要。"""
    old_lines = content.split("\n")
    new_lines = new_content.split("\n")
    changes = 0
    shown = 0

    for i, (old, new_) in enumerate(zip(old_lines, new_lines)):
        if old != new_:
            if changes == 0:
                print(f"\n  {filepath} 中的变更:")
            if shown < max_lines:
                print(f"  - 行 {i+1}:  {old}")
                print(f"  + 行 {i+1}:  {new_}")
                shown += 1
            changes += 1

    if changes > max_lines:
        print(f"  ... 及另外 {changes - max_lines} 处变更")

    # 处理行数不一致的情况
    if len(new_lines) > len(old_lines):
        extra = len(new_lines) - len(old_lines)
        if shown < max_lines:
            for i in range(len(old_lines), len(new_lines)):
                print(f"  + 行 {i+1} (新增):  {new_lines[i]}")
                shown += 1
                if shown >= max_lines:
                    break
        if extra > max_lines - shown + 1:
            print(f"  ... 及另外 {extra - (max_lines - shown + 1)} 行新增")
    elif len(old_lines) > len(new_lines):
        removed = len(old_lines) - len(new_lines)
        print(f"  ... 删除了 {removed} 行")


def main():
    parser = argparse.ArgumentParser(
        description="安全文件编辑工具 — 替代 edit/sed，支持自动备份与恢复",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=f"""
示例:
  %(prog)s workspace/AGENTS.md --replace "旧文本" "新文本"
  %(prog)s workspace/AGENTS.md --replace-regex "### 6\\\\\\\\.\\\\d+" "### 7.0"
  %(prog)s workspace/AGENTS.md --replace "旧" "新" --dry-run

版本: {VERSION}
        """,
    )
    parser.add_argument("filepath", nargs="?", help="要修改的文件路径")
    parser.add_argument("--replace", nargs=2, metavar=("OLD", "NEW"), help="精确文本替换")
    parser.add_argument("--replace-regex", nargs=2, metavar=("PATTERN", "REPL"), help="正则替换")
    parser.add_argument("--dry-run", action="store_true", help="预览不改动")
    parser.add_argument("--no-backup", action="store_true", help="不创建备份（默认创建）")
    parser.add_argument("--version", action="version", version=VERSION)

    args = parser.parse_args()

    # --- 参数校验 ---

    if not args.filepath and not args.replace and not args.replace_regex:
        parser.print_help()
        sys.exit(0)

    if not args.filepath:
        print("❌ 错误: 未指定文件路径")
        sys.exit(1)

    if not args.replace and not args.replace_regex:
        print("❌ 错误: 未指定替换操作 (--replace 或 --replace-regex)")
        sys.exit(1)

    filepath = os.path.abspath(args.filepath)

    if not os.path.exists(filepath):
        print(f"❌ 错误: 文件不存在: {filepath}")
        sys.exit(1)

    if not os.path.isfile(filepath):
        print(f"❌ 错误: 路径不是文件: {filepath}")
        sys.exit(1)

    # --- 读取文件 ---

    try:
        with open(filepath, "r", encoding="utf-8") as f:
            content = f.read()
    except Exception as e:
        print(f"❌ 错误: 无法读取文件: {e}")
        sys.exit(1)

    # --- 执行替换 ---

    new_content = content
    total_count = 0

    try:
        if args.replace:
            old_text, new_text = args.replace
            new_content, count = do_exact_replace(content, old_text, new_text)
            total_count += count
            if count == 0:
                print(f"⚠️ 未找到匹配的文本 (共 {len(old_text)} 字符)")
                print(f"   提示: 检查文本是否完全一致，包括空格和换行")
                sys.exit(1)

        if args.replace_regex:
            pattern, repl = args.replace_regex
            new_content, count = do_regex_replace(new_content, pattern, repl)
            total_count += count
            if count == 0:
                print(f"⚠️ 正则未匹配: {pattern}")
                sys.exit(1)
    except ValueError as e:
        print(f"❌ 错误: {e}")
        sys.exit(1)

    # --- 预览或执行 ---

    if args.dry_run:
        print(f"🔍 预览模式: {filepath}")
        print(f"   匹配 {total_count} 处")
        show_diff(content, new_content, filepath)
        print(f"\n✅ 预览完成，未修改文件")
        sys.exit(0)

    # --- 创建备份 ---

    bak_path = None
    if not args.no_backup:
        bak_path = backup_file(filepath)
        print(f"📦 备份: {bak_path}")

    # --- 写入 ---

    try:
        with open(filepath, "w", encoding="utf-8") as f:
            f.write(new_content)
    except Exception as e:
        if bak_path:
            restore_from_backup(filepath, bak_path)
            print(f"❌ 写入失败，已从备份恢复: {e}")
        else:
            print(f"❌ 写入失败（无备份）: {e}")
        sys.exit(1)

    # --- 成功 ---

    show_diff(content, new_content, filepath)
    print(f"\n✅ 成功: 替换 {total_count} 处，已写入 {filepath}")


if __name__ == "__main__":
    main()
