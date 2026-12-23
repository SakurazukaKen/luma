#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
(
    cd /private/tmp/luma26-demo26-qa
    for file in demo/01-maple.jpg demo/02-flowers.jpg demo/03-moon.jpg demo/04-wind.jpg; do
        test ! -L "$file" && test -f "$file"
        shasum -a 256 "$file"
    done | cmp - SHA256SUMS
)
work=$(mktemp -d /private/tmp/luma-crop.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
swiftc Sources/NormalizedBox.swift Sources/SubjectPose.swift Tests/PoseVision/UpperBodyProbe.swift \
    Tests/PoseVision/CropCheck.swift -o "$work/check"
"$work/check"
