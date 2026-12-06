#!/bin/bash
# Sourced by build.sh. All release downloads are verified before extraction.
LIBUSB_VERSION=1.0.30
LIBUSB_ARCHIVE="libusb-$LIBUSB_VERSION.tar.bz2"
LIBUSB_SHA=fea36f34f9156400209595e300840767ab1a385ede1dc7ee893015aea9c6dbaf
LIBMTP_VERSION=1.1.23
LIBMTP_ARCHIVE="libmtp-$LIBMTP_VERSION.tar.gz"
LIBMTP_SHA=74a2b6e8cb4a0304e95b995496ea3ac644c29371649b892b856e22f12a0bdeed
PYTHON_VERSION=3.13.18
PYTHON_RELEASE=20261201

fetch() {
    local url=$1 checksum=$2 name=$3
    local file="$cache/$name" temporary="$cache/.$name.$$"
    if [[ ! -f "$file" ]] || ! printf '%s  %s\n' "$checksum" "$file" | shasum -a 256 -c --status; then
        curl --fail --silent --show-error --location --retry 4 --retry-all-errors --connect-timeout 15 "$url" --output "$temporary"
        if ! printf '%s  %s\n' "$checksum" "$temporary" | shasum -a 256 -c --status; then
            rm -f "$temporary"
            printf 'Checksum mismatch for %s\n' "$name" >&2
            return 1
        fi
        mv "$temporary" "$file"
    fi
}

fetch_sources() {
    fetch "https://github.com/libusb/libusb/releases/download/v$LIBUSB_VERSION/$LIBUSB_ARCHIVE" "$LIBUSB_SHA" "$LIBUSB_ARCHIVE"
    fetch "https://github.com/libmtp/libmtp/releases/download/v$LIBMTP_VERSION/$LIBMTP_ARCHIVE" "$LIBMTP_SHA" "$LIBMTP_ARCHIVE"
}

fetch_python() {
    local target checksum
    case "$arch" in
        arm64) target=aarch64; checksum=2b0c3a141c5af9ea19383ecfc42fd52158e9ef74cfdaf5a18050534436bf27b1 ;;
        x86_64) target=x86_64; checksum=2ed9f2af4634f6bf424ef4b0f931a8df5fca11c5f2bf102f1663b7c10dc5b423 ;;
        *) echo "Unsupported architecture: $arch" >&2; return 1 ;;
    esac
    python_archive="cpython-$PYTHON_VERSION+$PYTHON_RELEASE-$target-apple-darwin-install_only.tar.gz"
    fetch "https://github.com/astral-sh/python-build-standalone/releases/download/$PYTHON_RELEASE/$python_archive" "$checksum" "$python_archive"
}
