# Building Bun on Legacy macOS (no AVX2)

This guide explains how to build Bun for macOS machines with CPUs that do **not** support AVX2 instructions — specifically Intel CPUs from the Sandy Bridge and Ivy Bridge generations (2011–2012).

## Affected hardware

| CPU generation | Example machines | AVX2 |
|---|---|---|
| Sandy Bridge (2011) | MacBook Pro 8,x / iMac 12,x | ✗ |
| **Ivy Bridge (2012)** | **MacBook Pro 9,x / Mac mini 6,x** | ✗ |
| Haswell (2013) onwards | MacBook Pro 10,x and later | ✓ |

The official Bun binary targets Haswell (`-march=haswell`, requires AVX2). Running it on Ivy Bridge or older causes an immediate `EXC_BAD_INSTRUCTION` crash.

## How this works

Bun's build system supports a **baseline** target (`ENABLE_BASELINE=ON`) that compiles to `-march=nehalem` (SSE4.2 + AVX, no AVX2). This is used for Linux x86-64 but was not wired up for macOS. This fork adds that support.

### Changes from upstream

1. **`cmake/tools/SetupWebKit.cmake`** — one-line fix: prevents cmake from trying to download a non-existent `bun-webkit-macos-amd64-baseline` artifact (macOS uses the same prebuilt WebKit regardless of baseline mode):

   ```diff
   -if(ENABLE_BASELINE AND WEBKIT_ARCH STREQUAL "amd64")
   +if(ENABLE_BASELINE AND WEBKIT_ARCH STREQUAL "amd64" AND NOT APPLE)
   ```

2. **`cmake/toolchains/darwin-x64-baseline.cmake`** — new toolchain file for macOS x64 baseline builds.

3. **`scripts/gen-sources.mjs`** — Node.js script to regenerate `cmake/sources/*.txt` from the actual filesystem (needed because the generated files may include HEAD-only source files that don't exist in older checkouts).

4. **`scripts/build-macos-legacy.sh`** — automated build script (see below).

## The bootstrap problem

To build Bun you normally need Bun (to run codegen scripts). But the official Bun binary requires AVX2, so it won't run on the target machine. Solution: **use Docker to generate all codegen** on a Linux x86-64 environment, then compile natively on macOS using Zig, Clang, and Ninja (which don't require Bun at build time).

```
┌─────────────────────────────────────────────────────┐
│                    Build machine                     │
│              (macOS, Ivy Bridge CPU)                 │
│                                                      │
│  Docker (Linux x64)  ──codegen──>  build/*/codegen/  │
│                                          │           │
│  Zig + Clang + Ninja  <────────────────  │           │
│       compile                            │           │
│          │                               │           │
│          └──────>  build/release-baseline/bun        │
└─────────────────────────────────────────────────────┘
```

## Automated build (recommended)

```bash
# Clone this fork
git clone <this-repo> bun
cd bun
git checkout bun-v1.3.11  # or the tag you want

# Build (requires Docker to be running)
bash scripts/build-macos-legacy.sh

# Build and install as system bun
bash scripts/build-macos-legacy.sh --install
```

The script will:
1. Check prerequisites
2. Generate `cmake/sources/*.txt` with `node scripts/gen-sources.mjs`
3. Generate all codegen via `docker run oven/bun:1.3.11`
4. Configure cmake with `ENABLE_BASELINE=ON` and `SKIP_CODEGEN=ON`
5. Build with Ninja
6. Verify the binary works

## Manual build (step by step)

### Prerequisites

```bash
# Xcode Command Line Tools
xcode-select --install

# Homebrew packages
brew install cmake ninja llvm@18 node

# Rust (for Bun's JS parser)
curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh
source "$HOME/.cargo/env"

# Docker Desktop — must be running
# Download from https://www.docker.com/products/docker-desktop/
```

### 1. Clone and check out the stable tag

```bash
git clone <this-repo> ~/dev/bun
cd ~/dev/bun
git checkout bun-v1.3.11
```

### 2. Generate cmake source lists

This regenerates `cmake/sources/CxxSources.txt`, `ZigSources.txt`, etc. from the
actual files on disk, ensuring HEAD-only files (which may not exist in older tags)
are not included:

```bash
node scripts/gen-sources.mjs
```

### 3. Generate codegen via Docker

All JavaScript codegen scripts are run inside Docker (using the official Linux Bun
binary) because the official macOS Bun binary requires AVX2:

```bash
BUN_ROOT="$(pwd)"
BUILD_DIR="build/release-baseline"
CODEGEN="$BUILD_DIR/codegen"
mkdir -p "$CODEGEN/node-fallbacks" "$CODEGEN/bindgen_generated"

docker run --rm -v "$BUN_ROOT:/bun" -w /bun oven/bun:1.3.11 bash -c '
  CODEGEN=/bun/build/release-baseline/codegen

  # JavaScript modules (WebCoreJSBuiltins, InternalModuleRegistry*, NativeModuleImpl, etc.)
  bun run src/codegen/bundle-modules.ts --debug=false /bun/build/release-baseline

  # node-fallbacks (polyfills for Node.js built-ins in browser environments)
  cd src/node-fallbacks && bun install --frozen-lockfile --silent && cd /bun
  SOURCES=$(cat cmake/sources/NodeFallbacksSources.txt | tr "\n" " ")
  bun run src/node-fallbacks/build-fallbacks.ts $CODEGEN/node-fallbacks $SOURCES

  # react-refresh bundle
  bun build src/node-fallbacks/node_modules/react-refresh/cjs/react-refresh-runtime.development.js \
    --outfile=$CODEGEN/node-fallbacks/react-refresh.js \
    --target=browser --format=cjs --minify \
    "--define:process.env.NODE_ENV=\"'"'"'development'"'"'\""

  # C++ → Zig bindings (cpp.zig)
  FILTERED=/tmp/CxxSources-filtered.txt
  while IFS= read -r line; do
    [[ -z "$line" ]] || [[ "$line" == \#* ]] || [[ -f "/bun/$line" ]] && echo "$line"
  done < cmake/sources/CxxSources.txt > $FILTERED
  bun src/codegen/cppbind.ts src $CODEGEN $FILTERED

  # CI info
  bun src/codegen/ci_info.ts $CODEGEN/ci_info.zig

  # bindgen v2 (socket config, SSL config, etc.)
  SOURCES=$(cat cmake/sources/BindgenV2Sources.txt | sed "s|^|/bun/|" | tr "\n" ",")
  bun run src/codegen/bindgenv2/script.ts \
    --command=generate \
    --sources="$SOURCES" \
    --codegen-path=$CODEGEN
'
```

### 4. Create the cmake bun wrapper

cmake needs to call `bun bindgenv2 --command=list-outputs` during configuration.
Since the official macOS bun doesn't work, we create a wrapper that runs it via Docker,
translating absolute paths to/from the Docker `/bun` mount:

```bash
cat > build/release-baseline/bun-cmake-wrapper.sh << 'EOF'
#!/usr/bin/env bash
BUN_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TRANSLATED_ARGS=()
for arg in "$@"; do
  TRANSLATED_ARGS+=("${arg//$BUN_ROOT//bun}")
done
OUTPUT=$(docker run --rm -v "$BUN_ROOT:/bun" -w /bun oven/bun:1.3.11 bun "${TRANSLATED_ARGS[@]}" 2>/dev/null)
echo "${OUTPUT///bun/$BUN_ROOT}"
EOF
chmod +x build/release-baseline/bun-cmake-wrapper.sh
```

### 5. Configure cmake

```bash
cmake -S . -B build/release-baseline \
  -DCMAKE_TOOLCHAIN_FILE=cmake/toolchains/darwin-x64-baseline.cmake \
  -DCMAKE_BUILD_TYPE=Release \
  -DENABLE_BASELINE=ON \
  -DZIG_OPTIMIZE=ReleaseFast \
  -DSKIP_CODEGEN=ON \
  -DBUN_EXECUTABLE="$(pwd)/build/release-baseline/bun-cmake-wrapper.sh" \
  -GNinja
```

Expected output ends with:
```
-- Configuring done
-- Generating done
-- Build files have been written to: .../build/release-baseline
```

### 6. Build

```bash
ninja -C build/release-baseline bun
```

This will take 20–60 minutes on an Ivy Bridge machine (C++ compilation, Zig compilation, WebKit linking).

### 7. Verify

```bash
./build/release-baseline/bun --version
# 1.3.11

./build/release-baseline/bun -e "require('events'); require('path'); require('fs'); console.log('OK')"
# OK
```

### 8. Install

```bash
cp build/release-baseline/bun ~/.bun/bin/bun
bun --version
```

## Building opencode for legacy macOS

Once you have a working baseline Bun installed:

```bash
# Clone opencode
git clone https://github.com/opencode-ai/opencode
cd opencode
bun install

# Build the standalone binary for legacy macOS
cd packages/opencode
bun run build --single --baseline --skip-install

# The binary is at:
ls dist/opencode-darwin-x64-baseline/bin/opencode
```

## Troubleshooting

### `EXC_BAD_INSTRUCTION` crash
The binary contains AVX2 instructions. Make sure `ENABLE_BASELINE=ON` was set during
cmake configure. Check `build/release-baseline/CMakeCache.txt`:
```
grep ENABLE_BASELINE build/release-baseline/CMakeCache.txt
# Should show: ENABLE_BASELINE:BOOL=ON
```

### `SKIP_CODEGEN: Cannot skip ... - missing outputs`
Not all codegen files were generated. Run step 3 (Docker codegen) again. Check which
file is missing and verify the corresponding Docker script ran without errors.

### cmake `execute_process` fails with SIGTRAP
The `BUN_EXECUTABLE` is pointing to the official macOS bun (AVX2 required). Make sure
you're passing `-DBUN_EXECUTABLE=.../bun-cmake-wrapper.sh` to cmake.

### `cannot execute binary file` (esbuild)
`node_modules/.bin/esbuild` is a Linux binary from a previous Docker-based install.
Fix with:
```bash
bun install  # reinstalls platform-native esbuild
```
(Run this with your newly built baseline bun, not Docker.)

### WebKit download fails
The build is trying to download `bun-webkit-macos-amd64-baseline.tar.gz` which doesn't
exist. Verify the `SetupWebKit.cmake` fix is applied:
```bash
grep "AND NOT APPLE" cmake/tools/SetupWebKit.cmake
```

## Notes

- The resulting binary is **~62 MB** (vs ~58 MB for the official release)
- Version reports as `1.3.11` — identical to the official release for that tag
- The WebKit prebuilt (`bun-webkit-macos-amd64`) contains AVX2 code in the JIT
  compiler path. This is expected and works correctly on Ivy Bridge — the crash
  we're fixing is in Zig/Bun code, not WebKit JIT. If you encounter WebKit-related
  crashes, please open an issue.
- Performance will be slightly lower than on Haswell+ machines due to lack of AVX2
  SIMD optimizations, but functionally identical
