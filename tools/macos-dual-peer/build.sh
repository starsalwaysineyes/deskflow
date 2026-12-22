#!/bin/sh
# SPDX-FileCopyrightText: 2026 starsalwaysineyes
# SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception
set -eu

if [ "$#" -ne 1 ]; then
    printf 'Usage: sh %s <output-directory>\n' "$0" >&2
    exit 2
fi

source_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
mkdir -p "$1"
output_dir=$(CDPATH='' cd -- "$1" && pwd)
bundle="$output_dir/Deskflow Peer.app"
mkdir -p "$bundle/Contents/MacOS"
cp -X "$source_dir/Info.plist" "$bundle/Contents/Info.plist"
xcrun swiftc -O -warnings-as-errors -target "$(uname -m)-apple-macosx12.0" \
    "$source_dir/Protocol.swift" \
    "$source_dir/Crypto.swift" \
    "$source_dir/PeerController.swift" \
    "$source_dir/DualTransport.swift" \
    "$source_dir/MacHID.swift" \
    "$source_dir/PeerUI.swift" \
    "$source_dir/main.swift" \
    -o "$bundle/Contents/MacOS/DeskflowPeer"
xattr -cr "$bundle"
sign_id="${DESKFLOW_SIGN_IDENTITY:-}"
if [ -z "$sign_id" ]; then
    if security find-identity -v -p codesigning 2>/dev/null | grep -Fq '"Deskflow Peer Local"'; then
        sign_id="Deskflow Peer Local"
    else
        sign_id="-"
    fi
fi
if [ "$sign_id" = "-" ]; then
    codesign --force --sign - "$bundle"
else
    codesign --force --sign "$sign_id" --timestamp=none "$bundle"
fi
printf '%s\n' "$bundle"
