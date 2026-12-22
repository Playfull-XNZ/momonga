#!/usr/bin/env bash
# Make librime's penalty for a reading guessed from a neighbouring key (拼音容错) 100 times
# stricter: kCorrectionCredibility in src/rime/algo/syllabifier.cc goes from log(0.01) to
# log(0.0001). With log(0.01) one word picked before, or 长句增强, was enough to turn a
# correct reading into a guessed one. The pinned universal librime.1.dylib 1.17.0 is
# changed in place, in both slices, and every byte is checked before and after.
#
#   bash scripts/patch-librime.sh librime.1.dylib
set -euo pipefail
dylib="$1"
before=8de2bcbaa30a838d42f42987e9fb1345260f36c97aa7a20b6749970f46dcf6b8
after=8cb406b933f6f63688604a06d18dd7fa7769c8d18ebf340ee59a2540eb337dc8
sha() { shasum -a 256 "$dylib" | cut -d ' ' -f1; }
[[ "$(sha)" == "$before" ]] || { echo "Unexpected librime.1.dylib" >&2; exit 1; }
# Each change: file offset, old bytes, new bytes (hex). The double is the same for both
# chips: log(0.01) = 0xc0126bb1bbb55515, log(0.0001) = 0xc0226bb1bbb55515. Only its top
# 16 bits differ.
#  x86_64 slice at 0x4000: `movabsq $0xc0126bb1bbb55515, %rax` at 0x8133e in
#    Syllabifier::BuildSyllableGraph; the immediate is the 8 bytes at 0x81340.
#  arm64 slice at 0x388000: `mov x8, #0x5515; movk x8, #0xbbb5, lsl #16; movk x8, #0x6bb1,
#    lsl #32; movk x8, #0xc012, lsl #48` at 0x7f770 in the same function; the last one,
#    at 0x7f77c, becomes `movk x8, #0xc022, lsl #48`.
# kCorrectionPenalty in calculus.cc (spelling rules marked as corrections) has the same
# value in other places, which stay as they are.
changes=(
  "$((0x4000 + 0x81340)) 1555b5bbb16b12c0 1555b5bbb16b22c0"
  "$((0x388000 + 0x7f770)) a8a28ad2a876b7f22876cdf24802f8f2 a8a28ad2a876b7f22876cdf24804f8f2"
)
bytes() { dd if="$dylib" bs=1 skip="$1" count="$2" 2>/dev/null | xxd -p | tr -d '\n'; }
for change in "${changes[@]}"; do
  read -r offset old new <<< "$change"
  [[ "$(bytes "$offset" $((${#old} / 2)))" == "$old" ]] || { echo "librime.1.dylib: unexpected bytes at $offset" >&2; exit 1; }
done
for change in "${changes[@]}"; do
  read -r offset old new <<< "$change"
  printf '%s' "$new" | xxd -r -p | dd of="$dylib" bs=1 seek="$offset" conv=notrunc 2>/dev/null
done
[[ "$(sha)" == "$after" ]] || { echo "librime.1.dylib: patch result differs" >&2; exit 1; }
