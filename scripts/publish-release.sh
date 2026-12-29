#!/usr/bin/env bash
# Signs a release and publishes it. The Release workflow leaves it as a draft.
#
#   scripts/publish-release.sh v0.4.16
#
# Zarp installs an update only with this signature (src/updater.zig). The private key stays on the
# computer of the maintainer. Never put it in the repository or in the secrets of GitHub: whoever
# took over the account could then send an update to every Zarp. Only this clone knows where it is:
#
#   git config zarp.releaseKey <path>
set -euo pipefail

REPO="elpeakyblinder/zarp"
TAG="${1:-}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
KEY="${ZARP_RELEASE_KEY:-$(git -C "$ROOT" config --type=path --get zarp.releaseKey || true)}"

stop() {
  echo "$1 Nothing was published." >&2
  exit 1
}

[[ "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || stop "Usage: scripts/publish-release.sh v0.4.16."
[[ -f "$KEY" ]] || stop "The release key is not there: git config zarp.releaseKey <path>."
COMMIT="$(git -C "$ROOT" rev-parse --verify --quiet "refs/tags/$TAG^{commit}")" || stop "This clone has no tag $TAG."

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
cd "$WORK"
gh release download "$TAG" --repo "$REPO" || stop "The files of $TAG could not be downloaded."
rm -f SHA256SUMS.txt.sig

# What gets signed: files that the workflow of this repository built from the commit that the tag
# has in this clone. A tag that somebody moved on GitHub stops here. After a manual run of the
# workflow this needs it to run on the tag: gh workflow run release.yml --ref <tag> -f tag=<tag>
shasum -a 256 --check --strict SHA256SUMS.txt || stop "A package does not match SHA256SUMS.txt."
while read -r _ name; do
  gh attestation verify "$name" --repo "$REPO" \
    --signer-workflow "$REPO/.github/workflows/release.yml" \
    --source-ref "refs/tags/$TAG" --source-digest "$COMMIT" </dev/null >/dev/null ||
    stop "GitHub has no proof that $name was built from $TAG ($COMMIT)."
done < SHA256SUMS.txt

ssh-keygen -Y sign -f "$KEY" -n "zarp-release-$TAG" SHA256SUMS.txt
# With any other key, no Zarp would take the release.
{ printf 'zarp '; git -C "$ROOT" show "$TAG:src/release_key.pub"; } > signers
ssh-keygen -Y verify -f signers -I zarp -n "zarp-release-$TAG" -s SHA256SUMS.txt.sig < SHA256SUMS.txt ||
  stop "The release key is not the one of src/release_key.pub."

gh release upload "$TAG" SHA256SUMS.txt.sig --repo "$REPO" --clobber
gh release edit "$TAG" --repo "$REPO" --draft=false --latest
echo "Published $TAG. A Zarp that is open offers it within an hour."
