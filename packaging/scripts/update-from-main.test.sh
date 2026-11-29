#!/bin/sh
# Checks update-from-main.sh's arguments, refusals and the Docker commands it runs, against a
# fake docker and git that only log what they are asked. Run by .github/workflows/ci.yml:
#
#   packaging/scripts/update-from-main.test.sh

set -eu

script="$(cd "$(dirname "$0")" && pwd)/update-from-main.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
failures=0

main_sha=1111111111111111111111111111111111111111
tag_object=2222222222222222222222222222222222222222
tag_commit=3333333333333333333333333333333333333333

mkdir "$work/bin" "$work/project"
cat > "$work/bin/git" << 'FAKE'
#!/bin/sh
echo "git $*" >> "$FAKE_STATE/log"
[ "$1" = ls-remote ] || exit 1
cat << REFS
1111111111111111111111111111111111111111	refs/heads/main
2222222222222222222222222222222222222222	refs/tags/trackside-v1.2.0
3333333333333333333333333333333333333333	refs/tags/trackside-v1.2.0^{}
REFS
FAKE

# State lives in files under $FAKE_STATE: builder (the builder exists), buildkit (its image
# was pulled), built (the new image exists), removed-<id> (an image was removed).
cat > "$work/bin/docker" << 'FAKE'
#!/bin/sh
s=$FAKE_STATE
echo "docker $*" >> "$s/log"
last=""
for a in "$@"; do last=$(echo "$a" | tr '/:@' '___'); done
case "$*" in
  info* | version*) exit 0 ;;
  "compose version") [ -z "${FAKE_NO_COMPOSE:-}" ] ;;
  "buildx version") [ -z "${FAKE_NO_BUILDX:-}" ] ;;
  "compose build --help") echo "      --builder string          Set builder to use" ;;
  "compose config trackside")
    if [ -n "${FAKE_NOT_OPTED_IN:-}" ]; then
      printf 'services:\n  trackside:\n    image: ghcr.io/slukedev/trackside:latest\n'
      exit 0
    fi
    printf 'services:\n  trackside:\n    image: trackside:local\n    build:\n'
    printf '      context: https://github.com/slukedev/trackside.git#%s\n' \
      "${TRACKSIDE_BUILD_COMMIT:-${TRACKSIDE_BUILD_REF:-main}}"
    printf '      dockerfile: packaging/docker/Dockerfile\n      args:\n        VERSION: x\n'
    printf '      target: %s\n    volumes:\n      - type: volume\n        target: /data\n' \
      "${TRACKSIDE_BUILD_TARGET:-standard}"
    ;;
  "compose ps"*) [ -z "${FAKE_RUNNING:-}" ] || echo container1 ;;
  "inspect --format {{.Image}} container1") echo sha256:old ;;
  "image inspect --format {{.Id}} trackside:local")
    if [ -e "$s/built" ]; then echo sha256:new; elif [ -n "${FAKE_RUNNING:-}" ]; then echo sha256:old; else exit 1; fi ;;
  "image inspect --format {{.Id}} docker.io/moby/buildkit"*)
    [ -e "$s/buildkit" ] && [ ! -e "$s/removed-$last" ] && echo sha256:buildkit ;;
  *"org.opencontainers.image.revision"*) echo "${FAKE_OLD_REVISION:-}" ;;
  *"io.github.slukedev.trackside.target"*) echo "${FAKE_OLD_TARGET:-standard}" ;;
  *"org.opencontainers.image.title"*) echo Trackside ;;
  *RepoTags*) echo "" ;;
  "image inspect sha256:"*) [ ! -e "$s/removed-$last" ] ;;
  "buildx inspect trackside-build") [ -e "$s/builder" ] ;;
  "buildx create"*) touch "$s/builder" "$s/buildkit" ;;
  "buildx du"*) echo "Total:		5.1GB" ;;
  "buildx rm"*) rm -f "$s/builder" ;;
  "compose build --builder"*)
    echo "build-env commit=${TRACKSIDE_BUILD_COMMIT:-} ref=${TRACKSIDE_BUILD_REF:-} target=${TRACKSIDE_BUILD_TARGET:-}" >> "$s/log"
    [ -z "${FAKE_BUILD_FAILS:-}" ] || exit 1
    touch "$s/built"
    ;;
  "compose up"*) exit 0 ;;
  "ps --all --quiet"*) exit 0 ;;
  "image rm"*) touch "$s/removed-$last" ;;
  "image ls --quiet"*) [ -z "${FAKE_DANGLING:-}" ] || echo sha256:dangling ;;
  "image ls"*) echo 61.2MB ;;
  "image prune"*) exit 0 ;;
  *) echo "fake docker: unexpected: $*" >&2; exit 99 ;;
esac
FAKE
chmod +x "$work/bin/git" "$work/bin/docker"

# run <expected status> [VAR=value...] -- <update-from-main.sh arguments>...
# Leaves the fake's log in $work/state/log and the output in $work/out.
run() {
  want=$1
  shift
  rm -rf "$work/state"
  mkdir "$work/state"
  vars=""
  while [ "$1" != -- ]; do
    vars="$vars $1"
    shift
  done
  shift
  got=0
  # shellcheck disable=SC2086 # $vars is a list of VAR=value words.
  (cd "$work/project" && env -u TRACKSIDE_BUILD_REF -u TRACKSIDE_BUILD_TARGET \
    PATH="$work/bin:$PATH" FAKE_STATE="$work/state" $vars "$script" "$@") \
    > "$work/out" 2>&1 || got=$?
  touch "$work/state/log"
  if [ "$got" != "$want" ]; then
    echo "FAIL update-from-main.sh $* ($vars): exit $got, want $want" >&2
    sed 's/^/  | /' "$work/out" >&2
    failures=$((failures + 1))
    return 1
  fi
}

# has <file> <fixed string>: the file contains the string.
has() {
  if ! grep -qF -- "$2" "$1"; then
    echo "FAIL: $(basename "$1") lacks: $2" >&2
    failures=$((failures + 1))
  fi
}

lacks() {
  if grep -qF -- "$2" "$1"; then
    echo "FAIL: $(basename "$1") should not have: $2" >&2
    failures=$((failures + 1))
  fi
}

# before <first> <second>: in the log, a line with <first> comes before one with <second>.
before() {
  a=$(grep -nF -- "$1" "$work/state/log" | head -n 1 | cut -d: -f1)
  b=$(grep -nF -- "$2" "$work/state/log" | head -n 1 | cut -d: -f1)
  if [ -z "$a" ] || [ -z "$b" ] || [ "$a" -ge "$b" ]; then
    echo "FAIL: '$1' should come before '$2'" >&2
    failures=$((failures + 1))
  fi
}

log=$work/state/log
out=$work/out

# Arguments.
run 0 -- --help && has "$out" "usage: update-from-main.sh"
for args in "--bogus" "--variant" "--variant huge" "--variant=" "--ref" "--ref=" "--ref -x" \
  "--ref a..b" "--ref main/" "--ref /main" "--ref a@{1}" "--ref x.lock" "--ref a;b" "--dir"; do
  # shellcheck disable=SC2086 # split the arguments on purpose.
  run 2 -- $args || continue
  lacks "$log" "docker"
done
run 2 -- --ref "a b" || true

# Refusals.
run 1 FAKE_NO_COMPOSE=1 -- && has "$out" "Docker Compose v2"
run 1 FAKE_NO_BUILDX=1 -- && has "$out" "BuildKit"
run 1 FAKE_NOT_OPTED_IN=1 -- && has "$out" "COMPOSE_FILE=compose.yaml:compose.build.yaml"
run 1 -- --ref nonexistent && has "$out" "no branch or tag named nonexistent"
lacks "$log" "buildx create"

# An update: build, restart, then remove the builder and the replaced image.
if run 0 FAKE_RUNNING=1 FAKE_DANGLING=1 FAKE_OLD_REVISION=0000000000000000000000000000000000000000 --; then
  has "$log" "buildx create --name trackside-build --driver docker-container --driver-opt image=docker.io/moby/buildkit:v"
  has "$log" "build-env commit=$main_sha ref= target="
  before "compose build --builder trackside-build trackside" "compose up --detach --no-build trackside"
  before "compose build --builder" "buildx rm --force trackside-build"
  has "$log" "image rm docker.io/moby/buildkit:v"
  has "$log" "image rm sha256:old"
  has "$log" "image prune --force --filter label=io.github.slukedev.trackside.build=local"
  has "$out" "Removing builder trackside-build and its build cache (5.1GB)"
fi

# A first install: nothing to replace.
if run 0 -- --variant slim; then
  has "$log" "build-env commit=$main_sha ref= target=slim"
  lacks "$log" "image rm sha256:old"
  has "$log" "compose up --detach --no-build trackside"
fi

# A release tag builds the commit it points to, not the tag object.
run 0 -- --ref trackside-v1.2.0 --variant=acquire &&
  has "$log" "build-env commit=$tag_commit ref=trackside-v1.2.0 target=acquire"
lacks "$log" "commit=$tag_object"

# A full commit hash needs no lookup.
run 0 -- --ref "$tag_object" && has "$log" "build-env commit=$tag_object"
lacks "$log" "git ls-remote"

# --keep-cache leaves the builder.
run 0 FAKE_RUNNING=1 -- --keep-cache && lacks "$log" "buildx rm"
has "$out" "Kept builder trackside-build"

# Already on that commit and variant: no build, but the server is still started.
if run 0 FAKE_RUNNING=1 FAKE_OLD_REVISION=$main_sha --; then
  has "$out" "Already running"
  lacks "$log" "buildx create"
  lacks "$log" "compose build --builder"
  has "$log" "compose up --detach --no-build trackside"
fi
run 0 FAKE_RUNNING=1 FAKE_OLD_REVISION=$main_sha -- --variant slim && has "$log" "compose build --builder"
run 0 FAKE_RUNNING=1 FAKE_OLD_REVISION=$main_sha -- --force && has "$log" "compose build --builder"

# A failed build leaves the server as it was and still removes the builder.
if run 1 FAKE_RUNNING=1 FAKE_BUILD_FAILS=1 --; then
  has "$log" "buildx rm --force trackside-build"
  lacks "$log" "compose up"
  lacks "$log" "image rm sha256:old"
fi

if [ "$failures" -gt 0 ]; then
  echo "$failures check(s) failed" >&2
  exit 1
fi
echo "update-from-main.sh: all checks passed"
