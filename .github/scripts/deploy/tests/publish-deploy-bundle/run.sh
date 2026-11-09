#!/usr/bin/env bash
# Tests for deploy/publish-deploy-bundle.sh's ORAS install: downloaded and
# verified once, kept in the tool cache, reused without a download, re-checked
# on every use, and never used when its checksum fails. A stub aws and curl,
# a fake ORAS release, and a local OCI layout: no AWS, no network.
# Run: run.sh
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/../../publish-deploy-bundle.sh"
VERSION="$(sed -n 's/^ORAS_VERSION="\(.*\)"$/\1/p' "$SCRIPT")"
failures=0

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
case "$(uname -m)" in x86_64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) echo "unsupported CPU"; exit 1 ;; esac

# A fake ORAS release: a binary that reports the pinned version and records
# pushes, its tarball, and the checksums file next to it.
mkdir -p "$work/release" "$work/fake"
cat > "$work/fake/oras" <<FAKE
#!/usr/bin/env bash
case "\$1" in
  version) echo "Version:    $VERSION" ;;
  push) shift; [ "\$1" = --oci-layout ] && shift; echo "\$1" >> "\${PUSH_LOG:?}" ;;
  *) ;;
esac
FAKE
chmod +x "$work/fake/oras"
file="oras_${VERSION}_linux_${arch}.tar.gz"
tar -czf "$work/release/$file" -C "$work/fake" oras
(cd "$work/release" && sha256sum "$file" > "oras_${VERSION}_checksums.txt")

# A PATH with the stubs and the tools the script needs, but never a real oras.
mkdir -p "$work/path"
for tool in bash sh env git python3 tar gzip sha256sum mktemp cp mv mkdir rm cat grep sed sort dirname basename uname chmod tr head printf; do
  real="$(command -v "$tool")" && ln -sf "$real" "$work/path/$tool"
done

# run <cache dir> [VAR=value...]: publish dev into a local OCI layout.
run() {
  local cache="$1"; shift
  : > "$work/curl.log"; : > "$work/push.log"
  env -i PATH="$HERE/bin:$work/path" HOME="$work/home" AWS_REGION=ap-southeast-1 GITHUB_SHA=abc123 \
    BUNDLE_OCI_LAYOUT="$work/layout" ORAS_CACHE_DIR="$cache" FIXTURES="$work/release" \
    CURL_LOG="$work/curl.log" PUSH_LOG="$work/push.log" "$@" \
    bash "$SCRIPT" dev > "$work/out.log" 2>&1
}
downloads() { grep -c . "$work/curl.log" || true; }
pushed() { grep -c . "$work/push.log" || true; }

check() {
  local name="$1" ok="$2"
  if [ "$ok" = 1 ]; then echo "ok   $name"; else failures=$((failures + 1)); echo "FAIL $name"; sed 's/^/     | /' "$work/out.log"; fi
}

cache="$work/cache"
run "$cache"; code=$?
check "first run downloads ORAS, verifies it and publishes" \
  "$([ $code = 0 ] && [ "$(downloads)" = 2 ] && [ "$(pushed)" = 1 ] && echo 1)"
check "the verified binary and its digest are kept in the cache" \
  "$([ -x "$cache/oras" ] && [ -f "$cache/oras.sha256" ] && echo 1)"

run "$cache" CURL_FAIL=1; code=$?
check "next run uses the cache: no download, publishes even with GitHub unreachable" \
  "$([ $code = 0 ] && [ "$(downloads)" = 0 ] && [ "$(pushed)" = 1 ] && echo 1)"

printf '\n# tampered\n' >> "$cache/oras"
run "$cache"; code=$?
check "a cached binary that fails its digest is not used: downloaded again" \
  "$([ $code = 0 ] && [ "$(downloads)" = 2 ] && [ "$(pushed)" = 1 ] && (cd "$cache" && sha256sum -c --quiet oras.sha256) && echo 1)"

run "$work/empty-cache" CURL_FAIL=1; code=$?
check "no cache and GitHub unreachable: fails, publishes nothing" \
  "$([ $code != 0 ] && [ "$(pushed)" = 0 ] && echo 1)"

cp "$work/release/oras_${VERSION}_checksums.txt" "$work/checksums.good"
sed -i 's/^[0-9a-f]\{8\}/00000000/' "$work/release/oras_${VERSION}_checksums.txt"
run "$work/other-cache"; code=$?
check "a download that fails its checksum is never used or cached" \
  "$([ $code != 0 ] && [ "$(pushed)" = 0 ] && [ ! -e "$work/other-cache/oras" ] && echo 1)"
cp "$work/checksums.good" "$work/release/oras_${VERSION}_checksums.txt"

mkdir -p "$work/readonly" && chmod 0555 "$work/readonly"
run "$work/readonly/cache"; code=$?
# (As root the directory stays writable; on CI's non-root runner it is not.)
check "a cache that cannot be written still publishes" \
  "$([ $code = 0 ] && [ "$(pushed)" = 1 ] && echo 1)"
chmod 0755 "$work/readonly"

[ "$failures" -eq 0 ] && echo "all publish-deploy-bundle tests passed" || { echo "$failures failed"; exit 1; }
