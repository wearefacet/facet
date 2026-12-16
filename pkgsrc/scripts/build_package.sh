#!/bin/sh
# Rebuilds the equipment demo package and re-signs it with the test key,
# then rezips deterministically (the crystal zip carries data descriptors
# and a live clock, which breaks `openssl pkeyutl -rawin` round-trips).
# Usage: sh pkgsrc/scripts/build_package.sh [version]
set -e
VERSION="${1:-1.0.0}"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"

SRC="pkgsrc/equipment-${VERSION}"
OUT="tmp/equipment-${VERSION}.facet-pkg"

# 1. Copy the 1.0.0 source and bump the manifest version when the caller
#    asked for a version that has no source directory yet.
if [ ! -d "$SRC" ]; then
  cp -r pkgsrc/equipment-1.0.0 "$SRC"
  sed -i "s/^version: .*/version: ${VERSION}/" "$SRC/package.yml"
fi

# 2. Build with the facet CLI (validates the manifest and every section).
./build/facet package:build "$SRC" --output "$OUT"

# 3. Deterministic rezip: same entry order, fixed timestamp, no data
#    descriptors. Without this the crystal zip's live timestamps and data
#    descriptors make the detached signature fragile to re-verify.
python3 - "$OUT" << 'EOF'
import sys, zipfile, os, shutil
path = sys.argv[1]
with zipfile.ZipFile(path) as src:
    names = src.namelist()
    payload = {n: src.read(n) for n in names}
tmp = path + ".rezip"
with zipfile.ZipFile(tmp, "w", zipfile.ZIP_DEFLATED) as z:
    for name in names:
        info = zipfile.ZipInfo(name, date_time=(2026, 12, 9, 0, 0, 0))
        info.external_attr = 0o644 << 16
        info.compress_type = zipfile.ZIP_DEFLATED
        z.writestr(info, payload[name])
shutil.move(tmp, path)
print("rezipped:", path, os.path.getsize(path), "bytes")
EOF

# 4. Sign and verify round-trip. The `.sig` file holds one line of
#    standard base64 over the 64 raw signature bytes (that is the shape
#    `Package::Signature` decodes); `openssl pkeyutl -sigfile` itself
#    wants the raw bytes, so keep both forms during the check.
openssl pkeyutl -sign -inkey pkgsrc/keys/test_key.pem -rawin -in "$OUT" -out "${OUT}.raw.sig"
base64 -w0 "${OUT}.raw.sig" > "${OUT}.sig"
openssl pkeyutl -verify -pubin -inkey pkgsrc/keys/test_pub.pem \
  -sigfile "${OUT}.raw.sig" -rawin -in "$OUT"
rm "${OUT}.raw.sig"
echo "SIGNED + VERIFIED: $OUT"
