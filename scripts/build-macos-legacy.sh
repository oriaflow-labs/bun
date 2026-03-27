#!/usr/bin/env bash
# =============================================================================
# build-macos-legacy.sh
# Build Bun for macOS on CPUs without AVX2 (e.g. Ivy Bridge, Sandy Bridge)
#
# These older CPUs support SSE4.2 + AVX but NOT AVX2 (Haswell+).
# The official Bun binary requires AVX2, so it crashes with EXC_BAD_INSTRUCTION.
# This script produces a "baseline" binary using -march=nehalem.
#
# Requirements:
#   - macOS 10.15+ (Catalina or newer)
#   - Xcode Command Line Tools  (xcode-select --install)
#   - Docker Desktop (running)  — used to bootstrap codegen
#   - CMake 3.28+               (brew install cmake)
#   - Ninja                     (brew install ninja)
#   - Node.js 16+               (for gen-sources.mjs)
#   - LLVM/Clang 18+            (brew install llvm@18)
#   - Rust (stable)             (https://rustup.rs)
#
# CPU support:
#   Sandy Bridge (2011), Ivy Bridge (2012), Haswell+ already works with official
#
# Usage:
#   bash scripts/build-macos-legacy.sh [--install] [--skip-codegen]
#
#   --install       Copy the resulting binary to ~/.bun/bin/bun
#   --skip-codegen  Skip Docker codegen step (use if already generated)
# =============================================================================
set -euo pipefail

BUN_VERSION="1.3.11"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUN_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
BUILD_DIR="$BUN_ROOT/build/release-baseline"
CODEGEN_DIR="$BUILD_DIR/codegen"

# --- Flags ---
FLAG_INSTALL=0
FLAG_SKIP_CODEGEN=0
for arg in "$@"; do
  case "$arg" in
    --install)      FLAG_INSTALL=1 ;;
    --skip-codegen) FLAG_SKIP_CODEGEN=1 ;;
  esac
done

# ── Color output ──────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
step()  { echo -e "${CYAN}==> $*${NC}"; }
ok()    { echo -e "${GREEN}    OK: $*${NC}"; }
warn()  { echo -e "${YELLOW}    WARN: $*${NC}"; }
die()   { echo -e "${RED}ERROR: $*${NC}"; exit 1; }

# ── Prerequisites ─────────────────────────────────────────────────────────────
check_prereqs() {
  step "Checking prerequisites"
  local missing=()

  command -v cmake  >/dev/null 2>&1 || missing+=("cmake (brew install cmake)")
  command -v ninja  >/dev/null 2>&1 || missing+=("ninja (brew install ninja)")
  command -v node   >/dev/null 2>&1 || missing+=("node (brew install node)")
  command -v docker >/dev/null 2>&1 || missing+=("docker (Docker Desktop from docker.com)")
  command -v cargo  >/dev/null 2>&1 || missing+=("cargo (curl https://sh.rustup.rs | sh)")

  if ! xcode-select -p >/dev/null 2>&1; then
    missing+=("Xcode CLT (run: xcode-select --install)")
  fi

  if [[ ${#missing[@]} -gt 0 ]]; then
    echo -e "${RED}Missing prerequisites:${NC}"
    for m in "${missing[@]}"; do echo "  - $m"; done
    exit 1
  fi

  # Docker must be running
  docker info >/dev/null 2>&1 || die "Docker is not running. Start Docker Desktop and retry."

  ok "All prerequisites found"
}

# ── Generate cmake/sources/*.txt from filesystem (Node.js, no Bun needed) ────
gen_sources() {
  step "Generating cmake/sources/*.txt (node scripts/gen-sources.mjs)"
  node "$BUN_ROOT/scripts/gen-sources.mjs"
  ok "Sources generated"
}

# ── Generate all codegen via Docker ──────────────────────────────────────────
gen_codegen() {
  step "Generating codegen via Docker (oven/bun:$BUN_VERSION)"
  mkdir -p "$CODEGEN_DIR/node-fallbacks" "$CODEGEN_DIR/bindgen_generated"

  docker run --rm \
    -v "$BUN_ROOT:/bun" \
    -w /bun \
    "oven/bun:$BUN_VERSION" \
    bash -euo pipefail -c "
      CODEGEN=/bun/build/release-baseline/codegen

      echo '  [1/6] bundle-modules (WebCoreJSBuiltins, InternalModuleRegistry*...)'
      bun run src/codegen/bundle-modules.ts --debug=false /bun/build/release-baseline

      echo '  [2/6] node-fallbacks'
      cd src/node-fallbacks
      bun install --frozen-lockfile --silent
      cd /bun
      SOURCES=\$(cat cmake/sources/NodeFallbacksSources.txt | tr '\n' ' ')
      bun run src/node-fallbacks/build-fallbacks.ts \$CODEGEN/node-fallbacks \$SOURCES

      echo '  [3/6] node-fallbacks/react-refresh.js'
      bun build src/node-fallbacks/node_modules/react-refresh/cjs/react-refresh-runtime.development.js \
        --outfile=\$CODEGEN/node-fallbacks/react-refresh.js \
        --target=browser --format=cjs --minify \
        '--define:process.env.NODE_ENV=\"'\''development'\''\"'

      echo '  [4/6] cppbind (cpp.zig) — filtered to existing files'
      FILTERED=/tmp/CxxSources-filtered.txt
      while IFS= read -r line; do
        if [[ -z \"\$line\" ]] || [[ \"\$line\" == \\#* ]] || [[ -f \"/bun/\$line\" ]]; then
          echo \"\$line\"
        fi
      done < cmake/sources/CxxSources.txt > \$FILTERED
      bun src/codegen/cppbind.ts src \$CODEGEN \$FILTERED

      echo '  [5/6] ci_info.zig'
      bun src/codegen/ci_info.ts \$CODEGEN/ci_info.zig

      echo '  [6/6] bindgen-v2'
      SOURCES=\$(cat cmake/sources/BindgenV2Sources.txt | sed 's|^|/bun/|' | tr '\n' ',')
      bun run src/codegen/bindgenv2/script.ts \
        --command=generate \
        --sources=\"\$SOURCES\" \
        --codegen-path=\$CODEGEN

      echo '  Codegen complete'
    "

  ok "Codegen generated"
}

# ── Create a path-translating Docker wrapper used for cmake configure ─────────
#
# cmake's execute_process() needs to run:
#   bun run bindgenv2/script.ts --command=list-outputs --sources=<abs-paths>
# during configuration. We can't use the official bun (needs AVX2).
# This wrapper translates local paths → /bun, runs in Docker, translates back.
# ─────────────────────────────────────────────────────────────────────────────
create_cmake_bun_wrapper() {
  step "Creating cmake bun wrapper (Docker path translator)"

  local wrapper="$BUILD_DIR/bun-cmake-wrapper.sh"
  cat > "$wrapper" << WRAPPER_EOF
#!/usr/bin/env bash
# Auto-generated by build-macos-legacy.sh — do not edit manually.
# Translates local absolute paths to Docker /bun paths, runs oven/bun:${BUN_VERSION},
# then translates output paths back.
set -euo pipefail
BUN_ROOT="${BUN_ROOT}"
TRANSLATED_ARGS=()
for arg in "\$@"; do
  TRANSLATED_ARGS+=("\${arg//\${BUN_ROOT}//bun}")
done
OUTPUT=\$(docker run --rm -v "\${BUN_ROOT}:/bun" -w /bun "oven/bun:${BUN_VERSION}" bun "\${TRANSLATED_ARGS[@]}" 2>/dev/null)
echo "\${OUTPUT///bun/\${BUN_ROOT}}"
WRAPPER_EOF

  chmod +x "$wrapper"
  ok "Wrapper created: $wrapper"
}

# ── cmake configure ───────────────────────────────────────────────────────────
configure() {
  step "Configuring cmake (ENABLE_BASELINE=ON, SKIP_CODEGEN=ON)"

  cmake -S "$BUN_ROOT" -B "$BUILD_DIR" \
    -DCMAKE_TOOLCHAIN_FILE=cmake/toolchains/darwin-x64-baseline.cmake \
    -DCMAKE_BUILD_TYPE=Release \
    -DENABLE_BASELINE=ON \
    -DZIG_OPTIMIZE=ReleaseFast \
    -DSKIP_CODEGEN=ON \
    -DBUN_EXECUTABLE="$BUILD_DIR/bun-cmake-wrapper.sh" \
    -GNinja

  ok "cmake configured"
}

# ── ninja build ───────────────────────────────────────────────────────────────
build() {
  local jobs
  jobs=$(sysctl -n hw.logicalcpu 2>/dev/null || echo 4)
  step "Building bun (ninja -j$jobs)"
  ninja -C "$BUILD_DIR" bun -j"$jobs"
  ok "Build complete: $BUILD_DIR/bun"
}

# ── Verify binary ─────────────────────────────────────────────────────────────
verify() {
  step "Verifying binary"
  local bun="$BUILD_DIR/bun"
  local ver
  ver=$("$bun" --version) || die "Binary failed to start"
  ok "Version: $ver"

  "$bun" -e "require('events'); require('path'); require('fs'); require('net'); console.log('modules OK')" \
    || die "Module loading test failed"
  ok "Module loading test passed"
}

# ── Install ───────────────────────────────────────────────────────────────────
install_bun() {
  step "Installing to ~/.bun/bin/bun"
  mkdir -p ~/.bun/bin
  cp "$BUILD_DIR/bun" ~/.bun/bin/bun
  ok "Installed: $(~/.bun/bin/bun --version)"
}

# ── Main ──────────────────────────────────────────────────────────────────────
main() {
  echo ""
  echo "  Bun $BUN_VERSION — macOS legacy build (no AVX2 / -march=nehalem)"
  echo "  Target: $BUILD_DIR/bun"
  echo ""

  check_prereqs

  gen_sources

  if [[ $FLAG_SKIP_CODEGEN -eq 0 ]]; then
    gen_codegen
  else
    warn "Skipping codegen (--skip-codegen)"
  fi

  create_cmake_bun_wrapper
  configure
  build
  verify

  if [[ $FLAG_INSTALL -eq 1 ]]; then
    install_bun
  fi

  echo ""
  echo -e "${GREEN}Done! Binary: $BUILD_DIR/bun${NC}"
  echo ""
  echo "  To install as system bun:"
  echo "    cp $BUILD_DIR/bun ~/.bun/bin/bun"
  echo ""
  echo "  To build opencode for legacy macOS:"
  echo "    cd <opencode-repo>/packages/opencode"
  echo "    bun run build --single --baseline --skip-install"
  echo ""
}

main
