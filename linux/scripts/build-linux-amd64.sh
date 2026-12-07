#!/usr/bin/env bash
# Build the Linux x86_64 native Android-library loader and helper.
# All outputs stay inside caller-selected work/runtime directories.
set -euo pipefail

SRC_ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
REPO_ROOT="$(cd "$SRC_ROOT/.." && pwd)"
SHARED_TP="$REPO_ROOT/third_party"
WORK_ROOT="${1:-$SRC_ROOT/build/linux-amd64}"
RUNTIME_ROOT="${2:-$SRC_ROOT/runtime/linux-amd64}"

case "$WORK_ROOT/$RUNTIME_ROOT" in
  *..*) echo "work/runtime paths must not contain .." >&2; exit 2;;
esac

mkdir -p "$WORK_ROOT" "$RUNTIME_ROOT/hybris-linker" "$RUNTIME_ROOT/rootfs/system/lib64" "$RUNTIME_ROOT/certs"
cp -f "$SHARED_TP/certs/cacert.pem" "$RUNTIME_ROOT/certs/cacert.pem"
WORK_ROOT="$(cd "$WORK_ROOT" && pwd)"
RUNTIME_ROOT="$(cd "$RUNTIME_ROOT" && pwd)"
HYBRIS_BUILD="$WORK_ROOT/hybris"
LINKER_BUILD="$WORK_ROOT/hybris-linker"

for tool in gcc g++ python3 make cmake sha256sum objdump; do
  command -v "$tool" >/dev/null 2>&1 || { echo "missing required tool: $tool" >&2; exit 2; }
done

echo "[build] source:  $SRC_ROOT"
echo "[build] work:    $WORK_ROOT"
echo "[build] runtime: $RUNTIME_ROOT"

# The upstream build script is a Linux/Windows validation script with fixed
# /tmp output paths.  Instantiate a copy with all outputs under WORK_ROOT.
python3 - "$SHARED_TP" "$HYBRIS_BUILD" "$LINKER_BUILD" "$WORK_ROOT" <<'PY'
from pathlib import Path
import sys
shared_tp = Path(sys.argv[1])
hybris_build = sys.argv[2]
linker_build = sys.argv[3]
work_root = sys.argv[4]
source = shared_tp / 'libhybris-win/build-and-test-x86_64.sh'
text = source.read_text(encoding='utf-8')
text = text.replace('ROOT="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"',
                    f'ROOT="{shared_tp}/libhybris-win"')
text = text.replace('BUILD="/tmp/hybris-x86_64-build"', f'BUILD="{hybris_build}"')
text = text.replace('/tmp/hybris-linker', linker_build)
text = text.replace('g++ -shared -fPIC -o ', f"g++ -shared -fPIC -static-libstdc++ -static-libgcc -Wl,-rpath,'$ORIGIN' \"{work_root}/strl_compat.o\" -o ")
# Windows-only branches retain MSYS2-looking fallback strings, but they are not
# executed by this Linux build.  Runtime environment variables explicitly select
# the caller-owned linker directory for the Linux smoke either way.
out = Path(work_root) / 'build-hybris-instantiated.sh'
out.write_text(text, encoding='utf-8')
out.chmod(0o755)
print(out)
PY

# Android framework libraries that are only nominal dependencies for this use.
# libdl.so is needed even for the first linker smoke, so build the stubs before
# running it.  Keep the stubs beside the Android runtime, as in adam-drm's
# packaging.
CC=${CC:-cc}
for name in libandroid.so libOpenSLES.so; do
  "$CC" -shared -fPIC -nostdlib -O2 -Wl,--hash-style=both -Wl,-soname,"$name" \
    "$SRC_ROOT/third_party/adam-drm/stubs/empty_stub.c" \
    -o "$RUNTIME_ROOT/rootfs/system/lib64/$name"
done
"$CC" -shared -fPIC -nostdlib -O2 -Wl,--hash-style=both -Wl,-soname,libdl.so \
  -Wl,--version-script="$SRC_ROOT/third_party/adam-drm/stubs/libdl.map" \
  "$SRC_ROOT/third_party/adam-drm/stubs/empty_stub.c" \
  -o "$RUNTIME_ROOT/rootfs/system/lib64/libdl.so"

cat <<'EOF' > "$WORK_ROOT/strl_compat.c"
#include <stddef.h>

__attribute__((weak))
size_t strlcpy(char *dst, const char *src, size_t size) {
  size_t len = 0;
  while (src[len] != '\0') len++;
  if (size > 0) {
    size_t copy = len >= size ? size - 1 : len;
    for (size_t i = 0; i < copy; i++) dst[i] = src[i];
    dst[copy] = '\0';
  }
  return len;
}

__attribute__((weak))
size_t strlcat(char *dst, const char *src, size_t size) {
  size_t dlen = 0;
  while (dlen < size && dst[dlen] != '\0') dlen++;
  size_t slen = 0;
  while (src[slen] != '\0') slen++;
  if (dlen == size) return size + slen;
  size_t copy = slen >= size - dlen ? size - dlen - 1 : slen;
  for (size_t i = 0; i < copy; i++) dst[dlen + i] = src[i];
  dst[dlen + copy] = '\0';
  return dlen + slen;
}
EOF
"$CC" -O2 -fPIC -c "$WORK_ROOT/strl_compat.c" -o "$WORK_ROOT/strl_compat.o"

# Build q.so and libhybris-core.so.  A successful smoke of Android libm proves
# ELF loading, relocation and a trivial function call, but not Apple-library
# compatibility; that is verified separately by native-helper --mode probe.
# If Android libm.so is not yet populated in RUNTIME_ROOT, skip the smoke test
# here so build-linux-amd64.sh can compile cleanly before package-linux-amd64.sh
# fetches the runtime libraries from AMDL-Web/wrapper.
if [ -f "$RUNTIME_ROOT/rootfs/system/lib64/libm.so" ]; then
  HYBRIS_ROOTFS="$RUNTIME_ROOT/rootfs/system/lib64" \
  HYBRIS_SMOKE_LIBRARY="$RUNTIME_ROOT/rootfs/system/lib64/libm.so" \
  HYBRIS_SMOKE_SYMBOL=cos \
  HYBRIS_SMOKE_OPERATION=cos \
  HYBRIS_LINKER_DIR="$LINKER_BUILD" \
  bash "$WORK_ROOT/build-hybris-instantiated.sh"
else
  HYBRIS_ROOTFS="" \
  HYBRIS_LINKER_DIR="$LINKER_BUILD" \
  bash "$WORK_ROOT/build-hybris-instantiated.sh"
fi

cp -f "$HYBRIS_BUILD/libhybris-core.so" "$RUNTIME_ROOT/libhybris-core.so"
cp -f "$LINKER_BUILD/q.so" "$RUNTIME_ROOT/hybris-linker/q.so"

# Build host Dobby for the R1 instruction-level template capture.  The pinned
# source is vendored under third_party/dobby; native CMake needs explicit
# system/processor values because the project reads them before project().
DOBBY_BUILD="$WORK_ROOT/dobby"
cmake -S "$SHARED_TP/dobby" -B "$DOBBY_BUILD" \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_SYSTEM_NAME=Linux -DCMAKE_SYSTEM_PROCESSOR=x86_64 \
  -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
  -DDOBBY_GENERATE_SHARED=OFF -DDOBBY_DEBUG=OFF >/dev/null
cmake --build "$DOBBY_BUILD" -j "$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)" >/dev/null

DOBBY_LIBS=(
  "$DOBBY_BUILD/libdobby.a"
  "$DOBBY_BUILD/builtin-plugin/SymbolResolver/libsymbol_resolver.a"
  "$DOBBY_BUILD/external/xnucxx/libxnucxx.a"
  "$DOBBY_BUILD/external/logging/liblogging.a"
  "$DOBBY_BUILD/external/misc-helper/libmisc_helper.a"
)

# Build the libdrm client against the external loader (no embedded blob).  This
# is the same compilation shape as InkCitrus scripts/rebuild_linux_client.py,
# plus the real host Dobby needed by the key-template capture path.
CLIENT_BUILD="$WORK_ROOT/linux-client"
mkdir -p "$CLIENT_BUILD"
COMMON_FLAGS=(
  -O2 -fPIC -DMyRelease -D_GNU_SOURCE -DDRM_LIB_BUILD -DMYGO_EXTERNAL_HYBRIS
  -include sys/time.h
  -I"$SRC_ROOT/third_party/adam-drm"
  -I"$SRC_ROOT/third_party/adam-drm/native"
)
objects=()
for name in \
  drm_linux.c drm_hybris.c embedded_loader.c \
  native/main.c native/cmdline.c native/hybris_stubs.c native/drm_lib.c \
  native/cJSON.c native/android_shim.c native/main.cpp native/guard.cpp; do
  obj="$CLIENT_BUILD/${name//\//_}.o"
  if [[ "$name" == *.cpp ]]; then
    compiler=${CXX:-c++}; std=(-std=c++17)
  else
    compiler=${CC:-cc}; std=(-std=gnu11)
  fi
  extra=()
  if [[ "$name" == native/hybris_stubs.c ]]; then
    extra=(
      -Dandroid_dlopen=aml_android_dlopen
      -Dandroid_dlsym=aml_android_dlsym
      -Dandroid_dlerror=aml_android_dlerror
      -Dandroid_update_LD_LIBRARY_PATH=aml_android_update_LD_LIBRARY_PATH
    )
  fi
  "$compiler" "${COMMON_FLAGS[@]}" "${std[@]}" "${extra[@]}" \
    -c "$SRC_ROOT/third_party/adam-drm/$name" -o "$obj"
  objects+=("$obj")
done
CXX_COMPAT_FLAGS=(-static-libstdc++ -static-libgcc)
${CXX:-c++} -shared "${CXX_COMPAT_FLAGS[@]}" -Wl,-rpath,'$ORIGIN' -o "$RUNTIME_ROOT/libdrm_client.so" "${objects[@]}" \
  "${DOBBY_LIBS[@]}" -lpthread -ldl -lm

mkdir -p "$WORK_ROOT/helper"
${CC:-cc} -O2 -c "$SHARED_TP/cJSON.c" -o "$WORK_ROOT/helper/cjson.o"
${CXX:-c++} -O2 -std=c++17 "${CXX_COMPAT_FLAGS[@]}" -Wl,-rpath,'$ORIGIN' \
  "$SRC_ROOT/native/x64/native_helper.cpp" "$WORK_ROOT/helper/cjson.o" \
  -ldl -lpthread -o "$RUNTIME_ROOT/native-helper"
${CXX:-c++} -O2 -std=c++17 -I"$SRC_ROOT" "${CXX_COMPAT_FLAGS[@]}" -Wl,-rpath,'$ORIGIN' \
  "$SRC_ROOT/key_capture_harness.cpp" -ldl -lpthread \
  -o "$RUNTIME_ROOT/key-capture-harness"
${CXX:-c++} -O2 -std=c++17 "${CXX_COMPAT_FLAGS[@]}" -Wl,-rpath,'$ORIGIN' \
  "$SRC_ROOT/m3u8_url_harness.cpp" -ldl -lpthread \
  -o "$RUNTIME_ROOT/m3u8-url-harness"
${CXX:-c++} -O2 -std=c++17 -I"$SRC_ROOT" -I"$SHARED_TP" "${CXX_COMPAT_FLAGS[@]}" -Wl,-rpath,'$ORIGIN' \
  "$SRC_ROOT/native_lite_server.cpp" "$SRC_ROOT/native_apple_api.cpp" \
  "$WORK_ROOT/helper/cjson.o" -ldl -lpthread \
  -o "$RUNTIME_ROOT/native-lite-server"

"$CC" -shared -fPIC -nostdlib -fno-stack-protector -O2 -Wl,--hash-style=both \
  -o "$RUNTIME_ROOT/rootfs/system/lib64/libguest_sync_fixture.so" \
  "$SRC_ROOT/fixtures/guest_sync_fixture.c"
${CXX:-c++} -O2 -std=c++17 "${CXX_COMPAT_FLAGS[@]}" -Wl,-rpath,'$ORIGIN' "$SRC_ROOT/guest_sync_fixture_harness.cpp" \
  -ldl -lpthread -o "$RUNTIME_ROOT/guest-sync-fixture-harness"

# Host unit tests for shared headers (no Apple account or session required).
${CXX:-c++} -O2 -std=c++17 -Wall -Wextra -Werror \
  "$SRC_ROOT/../common/token_refresh_scheduler_tests.cpp" \
  -lpthread -o "$WORK_ROOT/token-refresh-scheduler-tests"
"$WORK_ROOT/token-refresh-scheduler-tests"

${CXX:-c++} -O2 -std=c++17 -Wall -Wextra -Werror \
  "$SRC_ROOT/../common/cli_v2_tests.cpp" \
  -lpthread -o "$WORK_ROOT/cli-v2-tests"
"$WORK_ROOT/cli-v2-tests"

${CXX:-c++} -O2 -std=c++17 -Wall -Wextra -Werror \
  "$SRC_ROOT/../common/fairplay_aes_extract_tests.cpp" \
  -o "$WORK_ROOT/fairplay-aes-extract-tests"
"$WORK_ROOT/fairplay-aes-extract-tests"

${CXX:-c++} -O2 -std=c++17 -Wall -Wextra -Werror \
  "$SRC_ROOT/../common/tls_and_vector_tests.cpp" \
  -o "$WORK_ROOT/tls-and-vector-tests"
"$WORK_ROOT/tls-and-vector-tests"

${CXX:-c++} -O2 -std=c++17 -I"$SRC_ROOT" -I"$SHARED_TP" \
  "$SRC_ROOT/tls_curl_probe.cpp" "$SRC_ROOT/native_apple_api.cpp" \
  "$WORK_ROOT/helper/cjson.o" -ldl -lpthread \
  -o "$WORK_ROOT/tls-curl-probe"
python3 "$SRC_ROOT/tls_curl_live_test.py" "$WORK_ROOT/tls-curl-probe" "$SHARED_TP/certs/cacert.pem"

MAX_GLIBC_VERSION="${MAX_GLIBC_VERSION:-2.31}"
if [ -n "$MAX_GLIBC_VERSION" ] && [ "$MAX_GLIBC_VERSION" != "0" ]; then
  python3 - "$MAX_GLIBC_VERSION" \
    "$RUNTIME_ROOT/libhybris-core.so" \
    "$RUNTIME_ROOT/hybris-linker/q.so" \
    "$RUNTIME_ROOT/libdrm_client.so" \
    "$RUNTIME_ROOT/native-helper" \
    "$RUNTIME_ROOT/key-capture-harness" \
    "$RUNTIME_ROOT/m3u8-url-harness" \
    "$RUNTIME_ROOT/native-lite-server" \
    "$RUNTIME_ROOT/guest-sync-fixture-harness" <<'PY'
import re, subprocess, sys

max_ver = tuple(int(x) for x in sys.argv[1].split("."))
bad = []
for path in sys.argv[2:]:
    out = subprocess.check_output(["objdump", "-p", path], text=True, stderr=subprocess.STDOUT)
    vers = sorted(set(re.findall(r"\bGLIBC_(\d+(?:\.\d+)+)\b", out)), key=lambda v: tuple(int(x) for x in v.split(".")))
    too_new = [v for v in vers if tuple(int(x) for x in v.split(".")) > max_ver]
    if too_new:
        bad.append(f"{path}: {','.join('GLIBC_' + v for v in too_new)}")
if bad:
    sys.stderr.write(f"GLIBC version exceeds {sys.argv[1]}:\n" + "\n".join(bad) + "\n")
    sys.exit(1)
PY
fi

echo "[build] complete"
ls -l "$RUNTIME_ROOT/libhybris-core.so" \
      "$RUNTIME_ROOT/hybris-linker/q.so" \
      "$RUNTIME_ROOT/libdrm_client.so" \
      "$RUNTIME_ROOT/native-helper" \
      "$RUNTIME_ROOT/native-lite-server" \
      "$RUNTIME_ROOT/guest-sync-fixture-harness" \
      "$RUNTIME_ROOT/rootfs/system/lib64/libguest_sync_fixture.so"
