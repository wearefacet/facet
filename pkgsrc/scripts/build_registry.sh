#!/bin/sh
# Rebuilds tmp/registry/index.json from every tmp/equipment-*.facet-pkg
# archive, signs it with the test key, and copies the archives + their
# signatures into the registry directory.
# Usage: sh pkgsrc/scripts/build_registry.sh
set -e
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"
REG="tmp/registry"
mkdir -p "$REG"

# 1. Refresh the static server's copies — archives, signatures, readmes.
cp tmp/equipment-*.facet-pkg "$REG"/
cp tmp/equipment-*.facet-pkg.sig "$REG"/
mkdir -p "$REG/readmes"
cp pkgsrc/equipment-*/readme.md "$REG/readmes/" 2>/dev/null || true

# 2. Emit the index entries with python (safe JSON quoting).
ENTRIES=$(python3 - << 'EOF'
import glob, hashlib, json

rows = []
for path in sorted(glob.glob("tmp/equipment-*.facet-pkg")):
    name = path.rsplit("/", 1)[-1]
    stem = name[: -len(".facet-pkg")]
    version = stem.rsplit("-", 1)[-1]
    digest = hashlib.sha256(open(path, "rb").read()).hexdigest()
    manifest = open(f"pkgsrc/equipment-{version}/package.yml").read()
    def field(key):
        line = next(l for l in manifest.splitlines() if l.startswith(key + ":"))
        return line.split(":", 1)[1].strip().strip('"')
    rows.append({
        "version": version,
        "facet": field("facet"),
        "sha256": digest,
        "download_url": f"http://marketplace.localhost:8787/{name}",
        "date": "2026-12-09" if version == "1.0.0" else "2026-12-12",
        "notes": "First public release." if version == "1.0.0" else "Adds the Asset portal app and the calendar view.",
    })

# One package entry carries every version, newest last.
entries = [{
    "name": "equipment",
    "title": "Equipment register",
    "summary": "A small asset register - items, status, owner, due dates, with table, board, and calendar views.",
    "publisher": "amplitude",
    "readme_url": "http://marketplace.localhost:8787/readmes/readme.md",
    "tags": ["assets", "register"],
    "license": "Apache-2.0",
    "repository": "https://github.com/wearefacet/pkg-equipment",
    "verified": True,
    "site": "amplitude.solutions",
    "content": {"domains": 1, "role_templates": 0, "apps": 1},
    "versions": rows,
}]
print(json.dumps(entries, indent=2))
EOF
)

# 3. Write the index and sign it. The `.sig` file carries one line of
#    base64 over the raw signature bytes (the shape the app decodes);
#    openssl itself verifies the raw form.
printf '{\n  "generated_at": "%s",\n  "packages": %s\n}\n' \
  "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$ENTRIES" > "$REG/index.json"
openssl pkeyutl -sign -inkey pkgsrc/keys/test_key.pem -rawin -in "$REG/index.json" \
  -out tmp/index.raw.sig
base64 -w0 tmp/index.raw.sig > "$REG/index.json.sig"
openssl pkeyutl -verify -pubin -inkey pkgsrc/keys/test_pub.pem \
  -sigfile tmp/index.raw.sig -rawin -in "$REG/index.json"
rm tmp/index.raw.sig
echo "REGISTRY OK:"
ls "$REG"
