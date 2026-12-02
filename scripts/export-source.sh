#!/usr/bin/env bash
# Export a selected committed tree without Git history or ignored local files.
set -euo pipefail
if [[ $# != 2 ]]; then
  echo "usage: bash scripts/export-source.sh <git-ref> <output-directory>" >&2
  exit 2
fi
root=$(git -C "$(dirname "${BASH_SOURCE[0]}")/.." rev-parse --show-toplevel)
commit=$(git -C "$root" rev-parse --verify --end-of-options "$1^{commit}")
mkdir -p "$2"
output=$(cd "$2" && pwd -P)
case "$output/" in
  "$root/"*) echo "Choose an output directory outside the checkout." >&2; exit 2 ;;
esac
name="kosmoy-zig-ai-gateway-source-${commit:0:12}.tar.gz"
if [[ -e "$output/$name" || -e "$output/$name.sha256" ]]; then
  echo "Output already exists; choose another directory." >&2
  exit 2
fi
(
  set -o noclobber
  git -C "$root" archive --format=tar.gz --prefix=kosmoy-zig-ai-gateway/ "$commit" > "$output/$name"
  python3 "$root/scripts/check-public-evidence.py" "$output/$name"
  cd "$output"
  sha256sum "$name" > "$name.sha256"
)
echo "Source candidate: $output/$name"
echo "Verify with: (cd '$output' && sha256sum --check '$name.sha256')"
