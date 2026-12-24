#!/usr/bin/env bash
# Builds librime-lm-rerank.dylib, 长句增强's language model filter (MomongaIME/lm-rerank), for
# Apple silicon with the Command Line Tools alone. Nova's scorer is in the repository; ggml and the
# headers of librime and Boost come from pinned archives, checked and kept in a cache. ggml gets one
# change, MomongaIME/lm-rerank/ggml-worker-qos.patch (see the README there).
#
#   bash scripts/build-lm-rerank.sh LIBRIME_DYLIB OUTPUT
#
# LIBRIME_DYLIB is the librime.1.dylib the plugin will run with (1.17.0, from the pinned Squirrel).
# MOMONGA_LM_CACHE: where the checked archives stay (default ~/Library/Caches/app.momonga.build).
set -euo pipefail
[[ $# -eq 2 ]] || { echo "Usage: $0 LIBRIME_DYLIB OUTPUT" >&2; exit 2; }
# The SDK's headers go into the machine code: the macOS 27 SDK gives other bytes than 26.5, with
# which the filter that ships was built and measured. So it is this SDK whatever SDKROOT says, and
# no build without it. The same bytes also take the same compiler: the Command Line Tools' Apple
# clang 21.0.0 (clang-2100.4.1.1).
SDK=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
[[ -d "$SDK" ]] || { echo "No macOS 26.5 SDK at $SDK: the language model filter is built with it only" >&2; exit 1; }
export SDKROOT="$SDK"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CACHE="${MOMONGA_LM_CACHE:-$HOME/Library/Caches/app.momonga.build}"
mkdir -p "$CACHE"

GGML_COMMIT=1b7fc2e968acd728a254926a97e673ce375e0942  # ggml v1.3.0
GGML_SHA=599f23a93a771419598462322a404708e2d41a243600f31dca6fd79bb43d7c5a
LIBRIME_COMMIT=33e78140250125871856cdc5b42ddc6a5fcd3cd4  # librime 1.17.0, as the pinned Squirrel ships
LIBRIME_SHA=d3f48c2c58f718402229031d8d95fde9cac07ababa8fecf7d18b91946f27fee6
BOOST_VERSION=1.89.0  # what librime 1.17.0 is built with: signals2 objects cross into the plugin
BOOST_SHA=875cc413afa6b86922b6df3b2ad23dec4511c8a741753e57c1129e7fa753d700
# The plugin uses librime's classes beyond its public API and a stand-in for marisa.h, both checked
# against this commit only (MomongaIME/lm-rerank/README.md). A new pin stops here until they are
# checked again.
LIBRIME_CHECKED=33e78140250125871856cdc5b42ddc6a5fcd3cd4
[[ "$LIBRIME_COMMIT" == "$LIBRIME_CHECKED" ]] || {
  echo "librime's pin changed: check MomongaIME/lm-rerank/README.md's list and marisa.h's stand-in, then LIBRIME_CHECKED" >&2
  exit 1
}

fetch() {  # URL SHA256 NAME
  local file="$CACHE/$3"
  if [[ ! -f "$file" ]]; then
    curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' --retry 2 \
      -o "$file.part" "$1"
    mv "$file.part" "$file"
  fi
  [[ "$(shasum -a 256 "$file" | cut -d ' ' -f1)" == "$2" ]] || { echo "Checksum mismatch: $1" >&2; rm -f "$file"; exit 1; }
  echo "$file"
}
ggml_tar="$(fetch "https://github.com/ggml-org/ggml/archive/$GGML_COMMIT.tar.gz" "$GGML_SHA" "ggml-$GGML_COMMIT.tar.gz")"
rime_tar="$(fetch "https://github.com/rime/librime/archive/$LIBRIME_COMMIT.tar.gz" "$LIBRIME_SHA" "librime-$LIBRIME_COMMIT.tar.gz")"
boost_tar="$(fetch "https://github.com/boostorg/boost/releases/download/boost-$BOOST_VERSION/boost-$BOOST_VERSION-b2-nodocs.tar.xz" \
  "$BOOST_SHA" "boost-$BOOST_VERSION-b2-nodocs.tar.xz")"

work="$(mktemp -d "${TMPDIR:-/tmp}/momonga-lm-rerank.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
tar -xzf "$ggml_tar" -C "$work"
tar -xzf "$rime_tar" -C "$work" "librime-$LIBRIME_COMMIT/src" "librime-$LIBRIME_COMMIT/include/darts.h"
tar -xJf "$boost_tar" -C "$work" "boost-$BOOST_VERSION/boost"
ggml="$work/ggml-$GGML_COMMIT"
# A batch's workers get the QoS class of the thread that runs the batch with them.
patch -s -t -N -F 0 -p1 -d "$ggml" -i "$ROOT/MomongaIME/lm-rerank/ggml-worker-qos.patch"
grep -q 'pthread_attr_set_qos_class_np(&qos_attr' "$ggml/src/ggml-cpu/ggml-cpu.c" ||
  { echo "ggml-worker-qos.patch didn't apply" >&2; exit 1; }
mkdir -p "$work/gen/rime" "$work/obj"
# What CMake would generate. librime's logging stays off: LOG() compiles to nothing.
printf '#pragma once\n#define GGML_VERSION "1.3.0"\n#define GGML_COMMIT "%s"\n#define GGML_VERSION_MAJOR (1)\n#define GGML_VERSION_MINOR (3)\n#define GGML_VERSION_PATCH (0)\n' \
  "${GGML_COMMIT:0:8}" > "$work/gen/ggml-version.h"
printf '#ifndef RIME_BUILD_CONFIG_H_\n#define RIME_BUILD_CONFIG_H_\n#endif\n' > "$work/gen/rime/build_config.h"
# The written sentence reads librime's dictionary (rime/dict/dictionary.h). Its headers include
# darts.h, which the librime archive has, and marisa.h for the string table of a compiled table,
# which the plugin never touches: these names are all it needs. That holds while marisa's types
# appear only in rime/dict/string_table.h, inside StringTable and StringTableBuilder, and other
# types hold those only through the<>, a pointer: then no type the plugin uses has them inside.
(cd "$work/librime-$LIBRIME_COMMIT/src" && [[ "$(grep -rl --include='*.h' marisa rime)" == rime/dict/string_table.h ]] &&
  ! grep -r --include='*.h' StringTable rime | grep -v -e '^rime/dict/string_table\.h:' -e 'the<StringTable\(Builder\)\{0,1\}> ') ||
  { echo "librime's headers use marisa's types elsewhere: the stand-in for marisa.h no longer fits" >&2; exit 1; }
printf '#pragma once\nnamespace marisa {\nclass Trie {};\nclass Keyset {};\nclass Agent {};\n}  // namespace marisa\n' \
  > "$work/gen/marisa.h"

# ggml's CPU backend as its CMake build makes it for Apple silicon without -DGGML_NATIVE: the M1's
# instructions (dot product, half floats), the repacked weight layouts, Accelerate, no OpenMP.
# The temporary folder's name stays out of the binary, so that the same sources give the same bytes.
target=(-arch arm64 -mmacosx-version-min=15.0 -march=armv8.2-a+dotprod+fp16 -O3 -DNDEBUG -fvisibility=hidden
        "-ffile-prefix-map=$work=." "-ffile-prefix-map=$ROOT=.")
defines=(-DGGML_SCHED_MAX_COPIES=4 -D_DARWIN_C_SOURCE -D_XOPEN_SOURCE=600)
cpu=(-DGGML_USE_ACCELERATE -DACCELERATE_NEW_LAPACK -DACCELERATE_LAPACK_ILP64 -DGGML_USE_CPU_REPACK
     -I "$ggml/src/ggml-cpu")
for source in ggml.c ggml.cpp ggml-alloc.c ggml-backend.cpp ggml-backend-meta.cpp ggml-threading.cpp \
              ggml-quants.c gguf.cpp ggml-backend-reg.cpp ggml-backend-dl.cpp \
              ggml-cpu/{ggml-cpu.c,ggml-cpu.cpp,repack.cpp,quants.c,traits.cpp,binary-ops.cpp,unary-ops.cpp} \
              ggml-cpu/{vec.cpp,ops.cpp,tiled/tiled.cpp,tiled/tiled-kernel.cpp,arch/arm/quants.c,arch/arm/repack.cpp}; do
  flags=("${target[@]}" "${defines[@]}" -I "$ggml" -I "$ggml/src" -I "$work/gen" -I "$ggml/include")
  case "$source" in
    ggml-backend-reg.cpp) flags+=(-DGGML_USE_CPU) ;;
    ggml-cpu/*) flags+=("${cpu[@]}") ;;
  esac
  case "$source" in
    *.c) compiler=(clang -std=gnu11) ;;
    *) compiler=(clang++ -std=gnu++17) ;;
  esac
  "${compiler[@]}" "${flags[@]}" -c "$ggml/src/$source" -o "$work/obj/${source//\//-}.o"
done

clang++ -std=c++17 "${target[@]}" -DACCELERATE_NEW_LAPACK -Wno-deprecated-declarations \
  -I "$work/gen" -I "$work/librime-$LIBRIME_COMMIT/src" -I "$work/librime-$LIBRIME_COMMIT/include" \
  -I "$work/boost-$BOOST_VERSION" -I "$ggml/include" \
  -c "$ROOT/MomongaIME/lm-rerank/lm_rerank.cc" -o "$work/lm_rerank.o"
# Nova's Core ML backend, which the plugin uses where Core ML's form of the model is there and Core ML
# lists a Neural Engine.
clang++ -std=c++17 -fobjc-arc "${target[@]}" -c "$ROOT/MomongaIME/lm-rerank/ane_tree_lm.mm" -o "$work/ane_tree_lm.o"
mkdir -p "$(dirname "$2")"
clang++ -dynamiclib "${target[@]}" -Wl,-dead_strip -install_name @rpath/librime-lm-rerank.dylib \
  "$work/lm_rerank.o" "$work/ane_tree_lm.o" "$work"/obj/*.o "$1" -framework Accelerate -framework CoreML \
  -framework Foundation -o "$2"
