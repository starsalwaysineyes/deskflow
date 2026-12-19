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
xcrun swiftc -O -warnings-as-errors -target "$(uname -m)-apple-macosx12.0" \
    "$source_dir/StreamWindow.swift" "$source_dir/Crypto.swift" "$source_dir/Session.swift" \
    "$source_dir/Relay.swift" "$source_dir/main.swift" -o "$1/DeskflowDualPath"
codesign --force --sign - "$1/DeskflowDualPath"
