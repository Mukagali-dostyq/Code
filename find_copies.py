#!/usr/bin/env python3
"""Ищет на диске лишние копии вида «IMG_0001 2.JPG», «IMG_0001 3.JPG».

Файл считается копией, только если выполнены все условия:
  1. имя заканчивается на пробел и число от 2 до 99;
  2. в той же папке есть оригинал: то же имя и расширение, но без этого числа;
  3. содержимое копии и оригинала совпадает байт в байт.

Если имя совпало, а содержимое нет (прерванная загрузка или другое фото с тем
же номером), файл попадает в отчёт с пометкой «ПРОВЕРИТЬ» и не трогается.

Поиск (ничего не меняет на диске):
    python find_copies.py E:\\
    python3 find_copies.py /Volumes/KINGSTON

Убрать копии из готового отчёта в папку «_Копии на удаление» на том же диске:
    python find_copies.py E:\\ --move kopii.csv

Сам скрипт ничего не удаляет: папку с копиями удаляет человек.
"""

import argparse
import csv
import os
import re
import sys
import unicodedata

COPY_NAME = re.compile(r"^(?P<base>.*\S) (?P<number>[2-9]|[1-9]\d)$")
HOLDING_DIR = "_Копии на удаление"
SKIP_DIRS = {"$recycle.bin", "system volume information", HOLDING_DIR.casefold()}
EXACT = "КОПИЯ"
CHECK = "ПРОВЕРИТЬ"
CHUNK = 1024 * 1024


def key(name):
    """Имя без учёта регистра и способа записи букв (й, ё) на Mac и Windows."""
    return unicodedata.normalize("NFC", name).casefold()


def original_name(name):
    """«IMG_0001 2.JPG» -> «IMG_0001.JPG»; None, если в конце нет числа."""
    stem, ext = os.path.splitext(name)
    match = COPY_NAME.match(stem)
    return match["base"] + ext if match else None


def same_content(a, b):
    if os.path.getsize(a) != os.path.getsize(b):
        return False
    with open(a, "rb") as fa, open(b, "rb") as fb:
        while True:
            chunk = fa.read(CHUNK)
            if chunk != fb.read(CHUNK):
                return False
            if not chunk:
                return True


def warn(error):
    print(f"  Не удалось прочитать: {error}", file=sys.stderr)


def scan(root):
    """Возвращает строки отчёта: (статус, копия, оригинал, размеры обоих)."""
    rows = []
    for folder, dirs, files in os.walk(root, onerror=warn):
        dirs[:] = sorted(
            d for d in dirs if not d.startswith(".") and key(d) not in SKIP_DIRS
        )
        visible = [f for f in files if not f.startswith(".")]
        by_key = {key(f): f for f in visible}
        for name in sorted(visible):
            wanted = original_name(name)
            original = by_key.get(key(wanted)) if wanted else None
            if original is None:
                continue
            copy_path = os.path.join(folder, name)
            original_path = os.path.join(folder, original)
            try:
                exact = same_content(copy_path, original_path)
                sizes = os.path.getsize(copy_path), os.path.getsize(original_path)
            except OSError as error:
                warn(error)
                continue
            rows.append((
                EXACT if exact else CHECK,
                os.path.relpath(copy_path, root),
                os.path.relpath(original_path, root),
                *sizes,
            ))
            if len(rows) % 50 == 0:
                print(f"  Найдено: {len(rows)}...", file=sys.stderr)
    return rows


def megabytes(size):
    return f"{size / 1_000_000:.1f} МБ"


def report(rows, path):
    with open(path, "x", encoding="utf-8-sig", newline="") as out:
        writer = csv.writer(out, delimiter=";")
        writer.writerow(
            ["Статус", "Копия", "Оригинал", "Размер копии", "Размер оригинала"]
        )
        writer.writerows(rows)
    for status, title in (
        (EXACT, "Точные копии, оригинал есть"),
        (CHECK, "Имя совпало, содержимое разное: не трогаем, проверить вручную"),
    ):
        group = [r for r in rows if r[0] == status]
        print(f"\n{title}: {len(group)}, {megabytes(sum(r[3] for r in group))}")
        for _, copy, original, copy_size, original_size in group:
            print(f"  {copy}  ({megabytes(copy_size)})"
                  f"  <-  {original}  ({megabytes(original_size)})")
    print(f"\nПолный список: {os.path.abspath(path)}")


def move(root, path):
    with open(path, encoding="utf-8-sig", newline="") as source:
        rows = [r for r in csv.reader(source, delimiter=";") if r and r[0] == EXACT]
    moved = freed = 0
    # Сначала длинные имена: «A 2 2» проверяется, пока «A 2» ещё на месте.
    for _, copy, original, *_ in sorted(rows, key=lambda r: -len(r[1])):
        source_path = os.path.join(root, copy)
        target = os.path.join(root, HOLDING_DIR, copy)
        try:
            # Диск мог измениться после отчёта, поэтому всё проверяется заново.
            expected = original_name(os.path.basename(copy))
            if (
                expected is None
                or key(os.path.join(os.path.dirname(copy), expected)) != key(original)
                or not same_content(source_path, os.path.join(root, original))
            ):
                print(f"  Пропущен, уже не точная копия: {copy}")
                continue
            if os.path.lexists(target):
                print(f"  Пропущен, такой файл уже перенесён раньше: {copy}")
                continue
            os.makedirs(os.path.dirname(target), exist_ok=True)
            size = os.path.getsize(source_path)
            os.rename(source_path, target)
        except OSError as error:
            warn(error)
            continue
        moved += 1
        freed += size
    print(f"\nПеренесено: {moved} из {len(rows)}, {megabytes(freed)}")
    print(f"Папка: {os.path.join(root, HOLDING_DIR)}")
    print("Место освободится, когда вы удалите эту папку.")


def main():
    for stream in (sys.stdout, sys.stderr):
        stream.reconfigure(errors="replace")
    parser = argparse.ArgumentParser(
        description="Поиск копий вида «имя 2», «имя 3», у которых есть оригинал."
    )
    parser.add_argument("disk", help="диск или папка, например E:\\")
    parser.add_argument("--report", default="kopii.csv", help="куда записать список")
    parser.add_argument("--move", metavar="СПИСОК",
                        help="перенести точные копии из этого списка")
    args = parser.parse_args()
    if not os.path.isdir(args.disk):
        parser.error(f"нет такого диска или папки: {args.disk}")
    if args.move:
        move(args.disk, args.move)
        return
    if os.path.exists(args.report):
        parser.error(f"файл {args.report} уже есть, укажите другое имя в --report")
    report(scan(args.disk), args.report)


if __name__ == "__main__":
    main()
