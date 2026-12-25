#!/usr/bin/env bash
# Build, sign and verify the updater package of a release, or report why it cannot be built.
# Used by the build workflow and the signing test workflow.
#
#   fwupdate-package.sh <tag> <out.tar.gz> <config> [<min-release>]
#
# With FWUPDATE_SIGN_KEY set (the secret key content) the package is signed with it; the key
# is written only to a private temporary file that is removed on every exit and is never
# printed. The public keys come from CONFIG_FWUPDATE_PUBKEYS of <config>. Without the secret,
# without keys or when signing or verification fails, a ::warning:: says which and the script
# exits 0 without the output file: the release matters more than the package. On success the
# output file is written and, when GITHUB_OUTPUT is set, package=<out> is appended to it.

set -u

if [ "$#" -lt 3 ]; then
    echo "usage: $0 <tag> <out.tar.gz> <config> [<min-release>]" >&2
    exit 2
fi

TAG="$1"
OUT="$2"
CONFIG="$3"
MIN_RELEASE="${4:-}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT" || exit 1

keyfile=""
work=""
logfile=""

cleanup() {
    [ -n "$keyfile" ] && rm -f "$keyfile"
    [ -n "$work" ] && rm -rf "$work"
    [ -n "$logfile" ] && rm -f "$logfile"
}
trap cleanup EXIT INT TERM HUP

warn_without() {
    echo "::warning::$1; the release goes out without the updater package" >&2
}

if [ -z "${FWUPDATE_SIGN_KEY:-}" ]; then
    warn_without "FWUPDATE_SIGN_KEY is not set"
    exit 0
fi

keys="$(sed -n 's/^CONFIG_FWUPDATE_PUBKEYS="\(.*\)"$/\1/p' "$CONFIG")"
if [ -z "$keys" ]; then
    warn_without "CONFIG_FWUPDATE_PUBKEYS is empty in $CONFIG"
    exit 0
fi

usign="${FWUPDATE_USIGN:-}"
if [ -z "$usign" ]; then
    if [ -x staging_dir/host/bin/usign ]; then
        usign="staging_dir/host/bin/usign"
    else
        work="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/fwupdate-usign.XXXXXX")" || exit 1
        commit="$(sed -n 's/^PKG_SOURCE_VERSION:=//p' package/system/usign/Makefile)"
        if [ -z "$commit" ] ||
           ! git clone -q https://git.openwrt.org/project/usign.git "$work/src" ||
           ! git -C "$work/src" checkout -q "$commit" ||
           ! cmake -S "$work/src" -B "$work/build" -DUSE_LIBUBOX=off >/dev/null ||
           ! cmake --build "$work/build" -j2 >/dev/null; then
            warn_without "usign from the pinned commit could not be built"
            exit 0
        fi
        usign="$work/build/usign"
    fi
fi

keyfile="$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/fwupdate-key.XXXXXX")" || exit 1
chmod 600 "$keyfile"
printf '%s' "$FWUPDATE_SIGN_KEY" > "$keyfile"
if [ "$(tail -c 1 "$keyfile" | wc -l)" -eq 0 ]; then
    printf '\n' >> "$keyfile"
fi

logfile="$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/fwupdate-log.XXXXXX")" || exit 1
mkdir -p "$(dirname "$OUT")"
rm -f "$OUT"

# The module's directory differs per build: there is one package/*/luci-app-fwupdate
src="$(ls -d package/*/luci-app-fwupdate 2>/dev/null | head -n 1)"
if [ -z "$src" ] || [ ! -d "$src" ]; then
    warn_without "no package/*/luci-app-fwupdate in this tree"
    exit 0
fi

python3 .github/scripts/fwupdate-updater.py \
    --src "$src" --config "$CONFIG" --tag "$TAG" --out "$OUT" \
    --min-release "$MIN_RELEASE" --sign-key "$keyfile" --verify-keys "$keys" \
    --usign "$usign" >"$logfile" 2>&1
rc=$?

if [ "$rc" -ne 0 ]; then
    cat "$logfile" >&2
    rm -f "$OUT"
    if grep -Eq 'verification key|no verification key matches' "$logfile"; then
        warn_without "the updater package did not verify against CONFIG_FWUPDATE_PUBKEYS"
    elif grep -q 'could not sign' "$logfile"; then
        warn_without "the updater package could not be signed with FWUPDATE_SIGN_KEY"
    else
        warn_without "the updater package could not be built"
    fi
    exit 0
fi

if [ -n "${GITHUB_OUTPUT:-}" ]; then
    echo "package=$OUT" >> "$GITHUB_OUTPUT"
    echo "tag=$TAG" >> "$GITHUB_OUTPUT"
fi
exit 0
