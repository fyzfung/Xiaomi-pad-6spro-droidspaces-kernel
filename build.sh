#!/usr/bin/env bash
set -Eeuo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
BUILD_DIR="$ROOT/build"
RELEASE_DIR=${RELEASE_DIR:-"$ROOT/releases"}

# shellcheck source=build/config.env
source "$BUILD_DIR/config.env"

# Required and recommended GKI settings from the Droidspaces kernel guide,
# plus Xiaomi vendor-module compatibility settings (Vanilla / no built-in KSU).
readonly -a ENABLED_CONFIGS=(
  SYSVIPC POSIX_MQUEUE IPC_NS PID_NS DEVTMPFS NETFILTER_XT_MATCH_ADDRTYPE
  USER_NS IP_NF_TARGET_REJECT NETFILTER_XT_TARGET_LOG NETFILTER_XT_MATCH_RECENT
  IP_SET IP_SET_HASH_IP IP_SET_HASH_NET NETFILTER_XT_SET
  TMPFS_POSIX_ACL TMPFS_XATTR
  CGROUP_PIDS CFS_BANDWIDTH
  MODULE_ALLOW_BTF_MISMATCH
)

log() { printf '[6sp] %s\n' "$*"; }
die() { printf '[6sp] ERROR: %s\n' "$*" >&2; exit 1; }

require_command() {
  command -v "$1" >/dev/null 2>&1 || die "missing host tool: $1"
}

require_line() {
  grep -Fqx -- "$2" "$1" || die "missing configuration: $2"
}

verify_config() {
  local config=$1 final=${2:-false} symbol

  for symbol in "${ENABLED_CONFIGS[@]}"; do
    require_line "$config" "CONFIG_$symbol=y"
  done

  if [[ "$final" == true ]]; then
    require_line "$config" 'CONFIG_MODVERSIONS=y'
    require_line "$config" 'CONFIG_TRIM_UNUSED_KSYMS=y'
    require_line "$config" 'CONFIG_EXT4_FS=y'
    require_line "$config" 'CONFIG_LTO=y'
    require_line "$config" 'CONFIG_LTO_CLANG=y'
    require_line "$config" '# CONFIG_LTO_CLANG_THIN is not set'
    require_line "$config" 'CONFIG_LTO_CLANG_FULL=y'
  fi
}

check_host() {
  [[ $(uname -s) == Linux && $(uname -m) == x86_64 ]] ||
    die "kernel builds require Linux x86_64"

  local command
  for command in git repo rsync zip unzip make curl jq patch perl file bc bison flex openssl realpath sha256sum; do
    require_command "$command"
  done
}

sync_sources() {
  local workspace=$1 manifest=6sp.xml

  mkdir -p -- "$workspace"
  (
    cd "$workspace"
    repo init --depth=1 \
      -u https://android.googlesource.com/kernel/manifest \
      -b "$MANIFEST_COMMIT" \
      --no-clone-bundle --no-tags
    cp -- "$BUILD_DIR/manifest.xml" ".repo/manifests/$manifest"
    repo init --depth=1 -m "$manifest" --no-clone-bundle --no-tags
    repo sync --current-branch --no-clone-bundle --no-tags --fail-fast \
      -j "${SYNC_JOBS:-8}"
  )

  [[ -d "$workspace/common/.git" && -f "$workspace/build/build.sh" ]] ||
    die "AOSP source sync is incomplete"
}

fetch_dependencies() {
  local anykernel="$TEMP_DIR/AnyKernel3"

  git init -q "$anykernel"
  git -C "$anykernel" fetch --depth=1 --no-tags "$AK3_REPOSITORY" "$AK3_COMMIT"
  git -C "$anykernel" checkout --detach FETCH_HEAD
  [[ $(git -C "$anykernel" rev-parse HEAD) == "$AK3_COMMIT" ]] ||
    die "unexpected AnyKernel3 revision"
}

prepare_sources() {
  local workspace=$1 common="$1/common" defconfig tool constants clang_version
  local clang_bin build_tools pahole config_out symbol

  printf '%s\n' "$SCMVERSION" > "$common/.scmversion"
  git -C "$common" apply --check "$BUILD_DIR/kabi.patch"
  git -C "$common" apply "$BUILD_DIR/kabi.patch"

  defconfig="$common/arch/arm64/configs/gki_defconfig"
  tool="$common/scripts/config"
  [[ -x "$tool" && -f "$defconfig" ]] || die "kernel configuration tools are missing"

  for symbol in "${ENABLED_CONFIGS[@]}"; do
    "$tool" --file "$defconfig" -e "$symbol"
  done

  constants="$common/build.config.constants"
  clang_version=$(sed -n 's/^CLANG_VERSION=//p' "$constants" | head -n 1)
  clang_bin="$workspace/prebuilts/clang/host/linux-x86/clang-$clang_version/bin"
  build_tools="$workspace/prebuilts/kernel-build-tools/linux-x86/bin"
  pahole="$build_tools/pahole"
  [[ -x "$clang_bin/clang" && -x "$pahole" ]] ||
    die "pinned AOSP clang or pahole is missing"

  config_out="$TEMP_DIR/config"
  mkdir -p -- "$config_out"
  PATH="$clang_bin:$build_tools:$PATH" PAHOLE="$pahole" \
    make -s -C "$common" O="$config_out" ARCH=arm64 LLVM=1 gki_defconfig
  PATH="$clang_bin:$build_tools:$PATH" PAHOLE="$pahole" \
    make -s -C "$common" O="$config_out" ARCH=arm64 LLVM=1 savedefconfig
  cp -- "$config_out/defconfig" "$defconfig"
  PATH="$clang_bin:$build_tools:$PATH" PAHOLE="$pahole" \
    make -s -C "$common" O="$config_out" ARCH=arm64 LLVM=1 gki_defconfig
  verify_config "$config_out/.config"
}

build_kernel() {
  local workspace=$1 output="$1/out-6sp" build_out dist config release

  build_out="$output/custom"
  dist="$output/dist-custom"
  mkdir -p -- "$build_out" "$dist"
  (
    cd "$workspace"
    LTO="$LTO_MODE" \
      BUILD_CONFIG="$AOSP_BUILD_CONFIG" \
      GKI_BUILD_CONFIG_FRAGMENT="$BUILD_DIR/output.config" \
      OUT_DIR="$build_out" \
      DIST_DIR="$dist" \
      ./build/build.sh
  )

  config="$build_out/common/.config"
  release="$build_out/common/include/config/kernel.release"
  [[ -f "$dist/Image" && -f "$release" ]] || die "kernel build did not produce Image"
  verify_config "$config" true
  [[ $(tr -d '\r\n' < "$release") == "$KERNEL_RELEASE" ]] ||
    die "unexpected kernel release: $(tr -d '\r\n' < "$release")"
}

package_kernel() {
  local image="$1/out-6sp/dist-custom/Image"
  local anykernel="$TEMP_DIR/AnyKernel3"
  local staging archive checksum temporary digest artifact_name lto_label

  lto_label=${LTO_MODE^}
  artifact_name="$TARGET"

  staging="$TEMP_DIR/package"
  mkdir -p -- "$staging/META-INF/com/google/android" "$staging/tools" "$RELEASE_DIR"
  cp -- "$anykernel/LICENSE" "$staging/"
  cp -- "$anykernel/META-INF/com/google/android/update-binary" \
    "$anykernel/META-INF/com/google/android/updater-script" \
    "$staging/META-INF/com/google/android/"
  cp -- "$anykernel/tools/ak3-core.sh" "$anykernel/tools/busybox" \
    "$anykernel/tools/magiskboot" "$staging/tools/"
  sed -e "s/@LTO_LABEL@/$lto_label/" \
    "$BUILD_DIR/anykernel.sh" > "$staging/anykernel.sh"
  cp -- "$image" "$staging/Image"
  printf '%s\n' "$artifact_name" > "$staging/version"

  archive="$RELEASE_DIR/$artifact_name-anykernel3.zip"
  checksum="$RELEASE_DIR/$artifact_name-SHA256SUMS.txt"
  temporary="$TEMP_DIR/$artifact_name-anykernel3.zip"
  (cd "$staging" && zip -q -9 -r "$temporary" .)
  unzip -tq "$temporary" >/dev/null
  mv -f -- "$temporary" "$archive"

  digest=$(sha256sum "$archive" | awk '{print $1}')
  printf '%s  %s\n' "$digest" "$(basename "$archive")" > "$checksum"
  log "artifact: $archive"
  log "SHA-256: $digest"
}

main() {
  (($# == 1)) || die "usage: $0 /path/to/aosp-workspace"
  check_host

  local workspace
  workspace=$(realpath -m -- "$1")
  log "syncing pinned AOSP source (5.15.194 / f4321180a397)"
  sync_sources "$workspace"
  log "fetching AnyKernel3"
  fetch_dependencies
  log "applying Droidspaces configuration (vanilla, no KSU)"
  prepare_sources "$workspace"
  log "building $TARGET with ${LTO_MODE^} LTO"
  build_kernel "$workspace"
  log "packaging AnyKernel3 artifact"
  package_kernel "$workspace"
  if [[ -n ${GITHUB_STEP_SUMMARY:-} ]]; then
    printf '%s\n' \
      '## Build summary' \
      '' \
      "- Kernel \`$KERNEL_RELEASE\`" \
      "- Mode: Vanilla Droidspaces (no built-in KSU/SuSFS, Magisk-compatible)" \
      >> "$GITHUB_STEP_SUMMARY"
  fi
}

TEMP_DIR=$(mktemp -d -t 6sp-build.XXXXXXXX)
trap 'rm -rf -- "$TEMP_DIR"' EXIT
main "$@"
