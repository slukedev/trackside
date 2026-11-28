#!/bin/sh
# Checks the tags packaging/docker/image-tags.sh prints. Run by .github/workflows/ci.yml:
#
#   packaging/docker/image-tags.test.sh

set -eu

script="$(dirname "$0")/image-tags.sh"
failures=0

# expect "<expected lines, space-separated>" <image-tags.sh arguments>...
expect() {
  want=$1
  shift
  got=$("$script" "$@" | tr '\n' ' ' | sed 's/ $//')
  if [ "$got" != "$want" ]; then
    echo "FAIL image-tags.sh $*" >&2
    echo "  want: $want" >&2
    echo "  got:  $got" >&2
    failures=$((failures + 1))
  fi
}

# refuse <image-tags.sh arguments>...
refuse() {
  if "$script" "$@" > /dev/null 2>&1; then
    echo "FAIL image-tags.sh $* should have been refused" >&2
    failures=$((failures + 1))
  fi
}

sha=4818ff9a0b1c2d3e4f5a6b7c8d9e0f1a2b3c4d5e

expect "1.2.3 1.2 1 latest" standard release 1.2.3 true
expect "1.2.3-slim 1.2-slim 1-slim latest-slim slim" slim release 1.2.3 true
expect "1.2.3-acquire 1.2-acquire 1-acquire latest-acquire acquire" acquire release 1.2.3 true
expect "1.2.3 1.2 1" standard release 1.2.3 false
expect "0.4.0-slim 0.4-slim" slim release 0.4.0 false
expect "0.4.0 0.4 latest" standard release 0.4.0 true
expect "1.2.3-rc.1" standard release 1.2.3-rc.1 true
expect "1.2.3-rc.1-acquire" acquire release 1.2.3-rc.1 true

expect "edge-4818ff9 edge" standard edge "$sha"
expect "edge-4818ff9-slim edge-slim" slim edge "$sha"
expect "edge-4818ff9-acquire edge-acquire" acquire edge "$sha"
expect "edge-4818ff9 edge" standard edge 4818ff9
for variant in standard slim acquire; do
  if "$script" "$variant" edge "$sha" | grep -Eq '^(latest|slim$|acquire$|[0-9])'; then
    echo "FAIL image-tags.sh $variant edge prints latest or a version tag" >&2
    failures=$((failures + 1))
  fi
done

refuse standard edge
refuse standard edge 4818ff
refuse standard edge 4818FF9
refuse standard edge main
refuse standard edge "$sha"0
refuse standard release v1.2.3 true
refuse standard release 1.2.3 maybe
refuse standard nightly "$sha"
refuse tiny edge "$sha"

if [ "$failures" -ne 0 ]; then
  echo "$failures image-tags.sh check(s) failed" >&2
  exit 1
fi
echo "image-tags.sh checks passed"
