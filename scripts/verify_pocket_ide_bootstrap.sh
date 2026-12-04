#!/usr/bin/env bash
set -euo pipefail

ZIP_PATH="${1:-bootstrap-aarch64.zip}"
APP_ID="${2:-com.pocket.ide}"
EXPECT_OPENSSH="${EXPECT_OPENSSH:-false}"
EXPECTED_PREFIX="/data/data/${APP_ID}/files/usr"
FORBIDDEN_PREFIX="/data/data/com.termux"

if [ ! -f "$ZIP_PATH" ]; then
    echo "[FAIL] Bootstrap archive not found: $ZIP_PATH" >&2
    exit 1
fi

SIZE_BYTES=$(wc -c < "$ZIP_PATH" | tr -d '[:space:]')
SHA256_SUM=$(sha256sum "$ZIP_PATH" | awk '{print $1}')
echo "[INFO] Archive: $ZIP_PATH"
echo "[INFO] Size: ${SIZE_BYTES} bytes ($(numfmt --to=iec-i --suffix=B "$SIZE_BYTES" 2>/dev/null || echo "${SIZE_BYTES}B"))"
echo "[INFO] SHA-256: $SHA256_SUM"

echo "[1/7] Testing ZIP integrity (unzip -tq)..."
unzip -tq "$ZIP_PATH"

TMP_DIR=$(realpath "$(mktemp -d)")
trap 'rm -rf "$TMP_DIR"' EXIT

echo "[2/7] Extracting archive to temporary directory..."
unzip -q "$ZIP_PATH" -d "$TMP_DIR"

echo "[3/7] Verifying SYMLINKS.txt and core binaries..."
if [ ! -s "$TMP_DIR/SYMLINKS.txt" ]; then
    echo "[FAIL] SYMLINKS.txt is missing or empty" >&2
    exit 1
fi
SYMLINK_COUNT=$(wc -l < "$TMP_DIR/SYMLINKS.txt" | tr -d '[:space:]')
echo "[INFO] SYMLINKS.txt entries: $SYMLINK_COUNT"

if grep -qF "$FORBIDDEN_PREFIX" "$TMP_DIR/SYMLINKS.txt"; then
    echo "[FAIL] Found forbidden prefix '$FORBIDDEN_PREFIX' in SYMLINKS.txt:" >&2
    grep -F "$FORBIDDEN_PREFIX" "$TMP_DIR/SYMLINKS.txt" | head -n 20 >&2
    exit 1
fi

REQUIRED_ENTRIES=(
    bin/bash
    bin/apt
    bin/dpkg
    bin/curl
    bin/git
    bin/rg
    bin/netcat-openbsd
    lib/libtermux-exec-ld-preload.so
    lib/libtermux-exec.so
)
if [ "$EXPECT_OPENSSH" = "true" ]; then
    REQUIRED_ENTRIES+=(bin/ssh)
fi

for req in "${REQUIRED_ENTRIES[@]}"; do
    if [ ! -e "$TMP_DIR/$req" ] && ! awk -F'←' -v link="./${req}" '$2 == link { found=1; exit } END { exit !found }' "$TMP_DIR/SYMLINKS.txt"; then
        echo "[FAIL] Expected bootstrap entry missing: $req" >&2
        exit 1
    fi
done
echo "[OK] Core tools verified (${REQUIRED_ENTRIES[*]})."

echo "[4/7] Checking APT repository safety..."
if [ -L "$TMP_DIR/etc/apt/sources.list" ]; then
    echo "[FAIL] etc/apt/sources.list must not be a symlink" >&2
    exit 1
fi
if [ ! -f "$TMP_DIR/etc/apt/sources.list" ]; then
    echo "[FAIL] etc/apt/sources.list is missing" >&2
    exit 1
fi
if grep -nE '^[[:space:]]*[^#[:space:]]' "$TMP_DIR/etc/apt/sources.list"; then
    echo "[FAIL] Active repository configuration found in etc/apt/sources.list" >&2
    exit 1
fi
if [ -d "$TMP_DIR/etc/apt/sources.list.d" ]; then
    SOURCES_LIST_D_SYMLINKS=$(find "$TMP_DIR/etc/apt/sources.list.d" -type l 2>/dev/null || true)
    if [ -n "$SOURCES_LIST_D_SYMLINKS" ]; then
        echo "[FAIL] Unexpected symlink(s) found in etc/apt/sources.list.d:" >&2
        echo "$SOURCES_LIST_D_SYMLINKS" >&2
        exit 1
    fi
    if grep -rnE '^[[:space:]]*[^#[:space:]]' "$TMP_DIR/etc/apt/sources.list.d"; then
        echo "[FAIL] Active configuration found in etc/apt/sources.list.d" >&2
        exit 1
    fi
fi
if [ -d "$TMP_DIR/etc/termux/mirrors" ]; then
    MIRROR_SYMLINKS=$(find "$TMP_DIR/etc/termux/mirrors" -type l 2>/dev/null || true)
    if [ -n "$MIRROR_SYMLINKS" ]; then
        echo "[FAIL] Unexpected symlink(s) found in etc/termux/mirrors:" >&2
        echo "$MIRROR_SYMLINKS" >&2
        exit 1
    fi
    if grep -rnE '^[[:space:]]*[^#[:space:]]' "$TMP_DIR/etc/termux/mirrors"; then
        echo "[FAIL] Active non-comment configuration found in etc/termux/mirrors" >&2
        exit 1
    fi
fi
echo "[OK] APT sources.list and mirrors contain no active official com.termux repositories."

echo "[5/7] Confirming custom prefix '$EXPECTED_PREFIX', ELF RUNPATH/NEEDED, and binary literals..."
if ! grep -rnqF "$EXPECTED_PREFIX" "$TMP_DIR/etc" "$TMP_DIR/var/lib/dpkg" 2>/dev/null; then
    echo "[FAIL] Custom prefix '$EXPECTED_PREFIX' was not found in etc/ or var/lib/dpkg/" >&2
    exit 1
fi

if ! command -v readelf >/dev/null 2>&1; then
    echo "[FAIL] readelf is required for ELF verification but was not found in PATH" >&2
    exit 1
fi

resolve_symlink_target_exists() {
    local link_rel="$1"
    local max_depth=10
    local depth=0
    local cur_rel="$link_rel"

    while [ "$depth" -lt "$max_depth" ]; do
        local sym_line
        sym_line=$(awk -F'←' -v link="./${cur_rel}" '$2 == link { print $0; exit }' "$TMP_DIR/SYMLINKS.txt")
        if [ -z "$sym_line" ]; then
            [ -e "$TMP_DIR/$cur_rel" ]
            return $?
        fi
        local target="${sym_line%%←*}"
        if [ -z "$target" ]; then
            return 1
        fi
        local resolved_abs=""
        if [[ "$target" == "${EXPECTED_PREFIX}/"* ]]; then
            resolved_abs="$TMP_DIR/${target#"${EXPECTED_PREFIX}/"}"
        elif [[ "$target" == /* ]]; then
            return 1
        else
            local cur_dir
            cur_dir=$(dirname "$TMP_DIR/$cur_rel")
            resolved_abs=$(realpath -m "$cur_dir/$target")
        fi
        local next_rel
        next_rel=$(realpath -m --relative-to="$TMP_DIR" "$resolved_abs")
        if [[ "$next_rel" == ".." || "$next_rel" == ../* || "$next_rel" == /* ]]; then
            return 1
        fi
        cur_rel="$next_rel"
        depth=$((depth + 1))
    done
    return 1
}

# Collect available top-level shared object names in lib/ (direct children and verified SYMLINKS.txt entries under ./lib/)
AVAILABLE_LIBS=""
{
    while IFS= read -r -d '' direct_lib; do
        if [ -L "$direct_lib" ] && [ ! -e "$direct_lib" ]; then
            echo "[FAIL] Broken symlink in lib/: $direct_lib" >&2
            exit 1
        fi
        AVAILABLE_LIBS+="$(basename "$direct_lib")"$'\n'
    done < <(find "$TMP_DIR/lib" -maxdepth 1 \( -type f -o -type l \) -print0 2>/dev/null || true)

    while IFS= read -r sym_entry; do
        [ -z "$sym_entry" ] && continue
        sym_link="${sym_entry#*←./}"
        if ! resolve_symlink_target_exists "$sym_link"; then
            echo "[FAIL] Dangling or escaping SYMLINKS.txt library target: $sym_entry" >&2
            exit 1
        fi
        AVAILABLE_LIBS+="${sym_link#lib/}"$'\n'
    done < <(grep -E '^[^←]*←\./lib/[^/]+$' "$TMP_DIR/SYMLINKS.txt" || true)
}
AVAILABLE_LIBS=$(sort -u <<< "$AVAILABLE_LIBS")

ANDROID_SYSTEM_LIBS_REGEX='^(libc|libdl|libm|liblog|libz|libandroid|libstdc\+\+|ld-android|libdl_android|libbinder_ndk|libnativewindow|libmediandk|libvulkan|libEGL|libGLESv1_CM|libGLESv2|libGLESv3|libOpenSLES|libjnigraphics|libaaudio|libamidi|libcamera2ndk)\.so$'
EXPECTED_LIBDIR_REGEX="(^|[[:space:]:\[])${EXPECTED_PREFIX//./\\.}/lib(:|\]|$)"

ELF_COUNT=0
DYNAMIC_ELF_COUNT=0
NONSYSTEM_ELF_COUNT=0
STATIC_ELF_COUNT=0
while IFS= read -r -d '' bin_file; do
    magic=$(od -An -tx1 -N4 "$bin_file" 2>/dev/null | tr -d ' \n' || true)
    if [ "$magic" = "7f454c46" ]; then
        ELF_COUNT=$((ELF_COUNT + 1))
        if ! readelf -h "$bin_file" >/dev/null 2>&1; then
            echo "[FAIL] Corrupt or unreadable ELF header: $bin_file" >&2
            exit 1
        fi
        # Scan compiled ELF binary contents directly (grep -rnIF in step 6 skips binary files)
        if grep -qaF "$FORBIDDEN_PREFIX" "$bin_file"; then
            echo "[FAIL] Hardcoded '$FORBIDDEN_PREFIX' literal found in ELF binary: $bin_file" >&2
            exit 1
        fi

        phdr_info=$(readelf -l "$bin_file" 2>/dev/null)
        # Validate PT_INTERP for executables; shared libraries without PT_INTERP are accepted
        interp=$(sed -ne 's/.*\[Requesting program interpreter: \(.*\)\].*/\1/p' <<< "$phdr_info")
        if [ -n "$interp" ] && [ "$interp" != "/system/bin/linker64" ]; then
            echo "[FAIL] Unexpected ELF interpreter '$interp' in $bin_file (expected /system/bin/linker64)" >&2
            exit 1
        fi

        if grep -qE '^[[:space:]]*DYNAMIC[[:space:]]' <<< "$phdr_info"; then
            DYNAMIC_ELF_COUNT=$((DYNAMIC_ELF_COUNT + 1))
            if ! dyn_info=$(readelf -d "$bin_file" 2>/dev/null) || [ -z "$dyn_info" ]; then
                echo "[FAIL] Missing or unreadable dynamic section for dynamic ELF: $bin_file" >&2
                exit 1
            fi
            runpath_lines=$(grep -E 'RPATH|RUNPATH' <<< "$dyn_info" || true)
            if grep -qF "$FORBIDDEN_PREFIX" <<< "$runpath_lines"; then
                echo "[FAIL] Forbidden RUNPATH/RPATH in $bin_file: $runpath_lines" >&2
                exit 1
            fi
            # Check DT_NEEDED shared library closure against top-level lib/ and Android system libraries
            has_nonsystem_needed=0
            while IFS= read -r needed_lib; do
                [ -z "$needed_lib" ] && continue
                if [[ "$needed_lib" =~ $ANDROID_SYSTEM_LIBS_REGEX ]]; then
                    continue
                fi
                has_nonsystem_needed=1
                if ! grep -qxF "$needed_lib" <<< "$AVAILABLE_LIBS"; then
                    echo "[FAIL] Unresolved DT_NEEDED library '$needed_lib' required by $bin_file" >&2
                    exit 1
                fi
            done < <(sed -ne 's/.*NEEDED.*\[\(.*\)\].*/\1/p' <<< "$dyn_info")
            if [ "$has_nonsystem_needed" -eq 1 ]; then
                NONSYSTEM_ELF_COUNT=$((NONSYSTEM_ELF_COUNT + 1))
                if ! grep -qE "$EXPECTED_LIBDIR_REGEX" <<< "$runpath_lines"; then
                    echo "[FAIL] ELF binary with non-system DT_NEEDED lacks '${EXPECTED_PREFIX}/lib' in RUNPATH/RPATH: $bin_file ($runpath_lines)" >&2
                    exit 1
                fi
            fi
        else
            STATIC_ELF_COUNT=$((STATIC_ELF_COUNT + 1))
        fi
    fi
done < <(find "$TMP_DIR/bin" "$TMP_DIR/lib" "$TMP_DIR/libexec" -type f -print0 2>/dev/null)
if [ "$ELF_COUNT" -eq 0 ]; then
    echo "[FAIL] No ELF binaries found in bin/, lib/, or libexec/" >&2
    exit 1
fi
echo "[OK] Inspected $ELF_COUNT ELF files ($DYNAMIC_ELF_COUNT dynamic, $NONSYSTEM_ELF_COUNT with custom RUNPATH, $STATIC_ELF_COUNT static): headers, dynamic sections, DT_NEEDED closure, linker64 interp, and ELF literals verified."

if [ -f "$TMP_DIR/libexec/termux-am/am.apk" ]; then
    if unzip -p "$TMP_DIR/libexec/termux-am/am.apk" classes.dex | grep -qaF "$FORBIDDEN_PREFIX"; then
        echo "[FAIL] Forbidden path literal '$FORBIDDEN_PREFIX' found in libexec/termux-am/am.apk" >&2
        exit 1
    fi
    if ! unzip -p "$TMP_DIR/libexec/termux-am/am.apk" classes.dex | grep -qaF "$APP_ID"; then
        echo "[FAIL] Custom package identity '$APP_ID' missing from libexec/termux-am/am.apk classes.dex" >&2
        exit 1
    fi
    echo "[OK] Nested libexec/termux-am/am.apk verified for '$APP_ID'."
fi

echo "[6/7] Scanning extracted bootstrap text/config files for any stray '$FORBIDDEN_PREFIX' references..."
STRAY_HITS=$(grep -rnIF "$FORBIDDEN_PREFIX" "$TMP_DIR" 2>/dev/null || true)
if [ -n "$STRAY_HITS" ]; then
    echo "[FAIL] Found stray '$FORBIDDEN_PREFIX' references in bootstrap:" >&2
    echo "$STRAY_HITS" | head -n 40 >&2
    exit 1
fi

echo "[7/7] All Pocket IDE Stage 3 bootstrap verification checks passed."
