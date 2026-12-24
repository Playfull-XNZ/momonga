#!/usr/bin/python3 -I
"""Packs 长句增强's Neural Engine form into the archive the app downloads.

Usage: pack-language-model.py FOLDER OUTPUT.zip

FOLDER holds gpt2_ane.mlmodelc and gpt2_ane_aux.bin, as MomongaIME/lm-rerank/tools/gguf_to_coreml.py
writes them. The archive is a zip with LZMA entries, which the libarchive in macOS unpacks
(UpdateArchive.extract): its files in a fixed order, with a fixed date and mode, and no folders.
LanguageModel.swift pins the archive and every file in it. /usr/bin/python3 on macOS 27 makes the
pinned bytes; another Python may compress differently, and then the pins change with it.
"""
import hashlib
import os
import sys
import zipfile


def files(folder):
    """gpt2_ane.mlmodelc's files, each folder's own files before its subfolders, then the tables."""
    for root, dirs, names in os.walk(os.path.join(folder, "gpt2_ane.mlmodelc")):
        dirs.sort()
        for name in sorted(names):
            yield os.path.relpath(os.path.join(root, name), folder)
    yield "gpt2_ane_aux.bin"


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    folder, output = sys.argv[1], sys.argv[2]
    if os.path.exists(output):
        sys.exit(f"{output} exists")
    with zipfile.ZipFile(output, "x", compression=zipfile.ZIP_LZMA) as archive:
        for path in files(folder):
            source = os.path.join(folder, path)
            if os.path.islink(source) or not os.path.isfile(source):
                sys.exit(f"{path} is not a regular file")
            info = zipfile.ZipInfo(path, date_time=(2026, 12, 24, 0, 0, 0))
            info.compress_type = zipfile.ZIP_LZMA
            info.external_attr = 0o644 << 16
            with open(source, "rb") as data:
                content = data.read()
            archive.writestr(info, content)
            print(f"{path}\t{len(content)}\tsha256:{hashlib.sha256(content).hexdigest()}")
    with open(output, "rb") as data:
        digest = hashlib.sha256(data.read()).hexdigest()
    print(f"{output}\t{os.path.getsize(output)}\tsha256:{digest}")


if __name__ == "__main__":
    main()
