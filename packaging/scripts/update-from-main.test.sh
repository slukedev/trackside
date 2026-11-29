#!/bin/sh
# Checks update-from-main.sh's arguments, refusals and the commands it runs, against a fake
# docker, git, curl and df that only log what they are asked and keep a little state in
# files. Run by .github/workflows/ci.yml:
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

mkdir "$work/bin" "$work/project" "$work/tmp" "$work/docker-root"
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

# Serves a source archive shaped like GitHub's: one folder named <repo>-<commit>.
cat > "$work/bin/curl" << 'FAKE'
#!/bin/sh
out="" url=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) out=$2; shift ;;
    https://*) url=$1 ;;
  esac
  shift
done
echo "curl $url" >> "$FAKE_STATE/log"
[ -z "${FAKE_DOWNLOAD_FAILS:-}" ] || exit 22
sha=${url##*/}
[ -z "${FAKE_WRONG_COMMIT:-}" ] || sha=9999999999999999999999999999999999999999
d=$(mktemp -d)
mkdir -p "$d/trackside-$sha/packaging/docker"
echo "FROM scratch" > "$d/trackside-$sha/packaging/docker/Dockerfile"
tar -czf "$out" -C "$d" "trackside-$sha"
rm -rf "$d"
FAKE

cat > "$work/bin/df" << 'FAKE'
#!/bin/sh
for path; do :; done
free=${FAKE_TMP_FREE_KB:-50000000}
[ "$path" != "$FAKE_DOCKER_ROOT" ] || free=${FAKE_DOCKER_FREE_KB:-50000000}
echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
echo "/dev/fake 100000000 1 $free 1% /"
FAKE

# State under $FAKE_STATE: tag-<name> holds the image id a tag points to, container the
# image the trackside container runs, cache that Trackside's build cache exists, built
# that the new image was built, gone-<id> that an image was removed.
cat > "$work/bin/docker" << 'FAKE'
#!/bin/sh
s=$FAKE_STATE
echo "docker $*" >> "$s/log"
key() { echo "$1" | tr '/:@' '___'; }
resolve() {
  case "$1" in
    sha256:*) [ ! -e "$s/gone-$(key "$1")" ] && echo "$1" ;;
    *) cat "$s/tag-$(key "$1")" 2>/dev/null ;;
  esac
}
last=""
for a in "$@"; do last=$a; done
case "$*" in
  "info --format {{.DockerRootDir}}") echo "$FAKE_DOCKER_ROOT" ;;
  info* | version*) exit 0 ;;
  "compose version") [ -z "${FAKE_NO_COMPOSE:-}" ] ;;
  "buildx version") [ -z "${FAKE_NO_BUILDX:-}" ] ;;
  "buildx du --filter description~="*)
    echo "ID                           RECLAIMABLE   SIZE      LAST ACCESSED"
    [ -e "$s/cache" ] || exit 0
    case "$*" in
      *trackside)
        echo "higyyv5pm81s1cxgfjja1rene    true          3.1GB     2 minutes ago"
        echo "bb9unewhe69oagdg0658k7zl8*   true          100MB     2 minutes ago"
        ;;
      *) echo "jyq5ye3pojwvmyfh3jvh62ekv    true          6.7GB     10 minutes ago" ;;
    esac
    ;;
  "buildx prune --force --filter description~=trackside") rm -f "$s/cache" ;;
  "buildx prune --force --filter description~=ghcr.io/rust-cross/cargo-zigbuild"*) exit 0 ;;
  "buildx prune --force --filter description~=trackside --filter until="*) exit 0 ;;
  "buildx inspect trackside-build") [ -n "${FAKE_OLD_BUILDER:-}" ] ;;
  "buildx rm --force trackside-build") exit 0 ;;
  "compose config trackside")
    if [ -n "${FAKE_NOT_OPTED_IN:-}" ]; then
      printf 'services:\n  trackside:\n    image: ghcr.io/slukedev/trackside:latest\n'
      exit 0
    fi
    printf 'services:\n  trackside:\n    image: trackside:local\n    build:\n'
    printf '      context: %s\n' \
      "${TRACKSIDE_BUILD_CONTEXT:-https://github.com/slukedev/trackside.git#${TRACKSIDE_BUILD_COMMIT:-${TRACKSIDE_BUILD_REF:-main}}}"
    printf '      dockerfile: packaging/docker/Dockerfile\n      args:\n        VERSION: x\n'
    printf '      target: %s\n    volumes:\n      - type: volume\n        target: /data\n' \
      "${TRACKSIDE_BUILD_TARGET:-standard}"
    ;;
  "compose ps --all --quiet trackside") [ ! -e "$s/container" ] || echo container1 ;;
  "inspect --format {{.Image}} container1") cat "$s/container" ;;
  "inspect --format {{.Image}} {{.State.Status}}"*)
    image=$(cat "$s/container")
    if [ "$image" = sha256:new ] && [ -n "${FAKE_UNHEALTHY:-}" ]; then
      echo "$image running unhealthy 0"
    elif [ "$image" = sha256:new ] && [ -n "${FAKE_SLOW:-}" ]; then
      echo "$image running starting 0"
    else
      echo "$image running healthy 0"
    fi
    ;;
  "image inspect --format {{.Id}} "*) resolve "$last" ;;
  *"org.opencontainers.image.revision"*) [ "$(resolve "$last")" = sha256:new ] || echo "${FAKE_OLD_REVISION:-}" ;;
  *"io.github.slukedev.trackside.target"*) echo "${FAKE_OLD_TARGET:-standard}" ;;
  *"org.opencontainers.image.title"*) echo Trackside ;;
  *RepoTags*) echo "" ;;
  "image inspect "*) [ -n "$(resolve "$last")" ] ;;
  "tag "*) id=$(resolve "$2") && echo "$id" > "$s/tag-$(key "$3")" ;;
  "compose build trackside")
    echo "build-env commit=${TRACKSIDE_BUILD_COMMIT:-} ref=${TRACKSIDE_BUILD_REF:-} target=${TRACKSIDE_BUILD_TARGET:-}" >> "$s/log"
    echo "build-context $TRACKSIDE_BUILD_CONTEXT" >> "$s/log"
    [ -f "$TRACKSIDE_BUILD_CONTEXT/packaging/docker/Dockerfile" ] && echo "build-context-has-dockerfile" >> "$s/log"
    [ -z "${FAKE_BUILD_FAILS:-}" ] || exit 1
    touch "$s/built" "$s/cache"
    echo sha256:new > "$s/tag-trackside_local"
    ;;
  "compose up"*)
    [ -z "${FAKE_UP_FAILS:-}" ] || case "$*" in *force-recreate*) ;; *) exit 1 ;; esac
    resolve trackside:local > "$s/container"
    ;;
  "compose logs"*) echo "server log line" ;;
  "ps --all --quiet --filter ancestor="*)
    [ "$(cat "$s/container" 2>/dev/null)" != "${last#ancestor=}" ] || echo container1 ;;
  "image rm "*)
    case "$last" in
      sha256:*) touch "$s/gone-$(key "$last")" ;;
      *) rm -f "$s/tag-$(key "$last")" ;;
    esac
    ;;
  "image ls --filter label=io.github.slukedev.trackside.build=local --format"*)
    for f in "$s"/tag-trackside_*; do
      [ -e "$f" ] || continue
      name=$(basename "$f" | sed 's/^tag-trackside_/trackside:/')
      echo "$name $(sed 's/^sha256://' "$f")"
    done
    ;;
  "image ls --quiet --filter dangling=true"*)
    if [ -e "$s/built" ] && ! grep -qx sha256:new "$s"/tag-* 2>/dev/null; then echo new; fi ;;
  "image ls --format {{.Size}} trackside:local") echo 61.2MB ;;
  "image prune"*) exit 0 ;;
  *) echo "fake docker: unexpected: $*" >&2; exit 99 ;;
esac
FAKE
chmod +x "$work/bin/git" "$work/bin/curl" "$work/bin/df" "$work/bin/docker"

# run <expected status> [VAR=value...] -- <update-from-main.sh arguments>...
# Leaves the fakes' log in $work/state/log and the output in $work/out. FAKE_RUNNING=1 starts
# with a server running the image sha256:old, tagged trackside:local; FAKE_CACHE=1 with
# Trackside's build cache present; FAKE_OLD_PREVIOUS=1 with sha256:older kept as
# trackside:previous.
run() {
  want=$1
  shift
  rm -rf "$work/state"
  mkdir "$work/state"
  vars=""
  while [ "$1" != -- ]; do
    vars="$vars $1"
    case "$1" in
      FAKE_RUNNING=1)
        echo sha256:old > "$work/state/tag-trackside_local"
        echo sha256:old > "$work/state/container"
        ;;
      FAKE_CACHE=1) touch "$work/state/cache" ;;
      FAKE_OLD_PREVIOUS=1) echo sha256:older > "$work/state/tag-trackside_previous" ;;
    esac
    shift
  done
  shift
  got=0
  # shellcheck disable=SC2086 # $vars is a list of VAR=value words.
  (cd "$work/project" && env -u TRACKSIDE_BUILD_REF -u TRACKSIDE_BUILD_TARGET \
    PATH="$work/bin:$PATH" FAKE_STATE="$work/state" FAKE_DOCKER_ROOT="$work/docker-root" \
    TMPDIR="$work/tmp" TRACKSIDE_HEALTH_TIMEOUT=4 $vars "$script" "$@") \
    > "$work/out" 2>&1 || got=$?
  touch "$work/state/log"
  if [ "$got" != "$want" ]; then
    echo "FAIL update-from-main.sh $* ($vars): exit $got, want $want" >&2
    sed 's/^/  | /' "$work/out" >&2
    failures=$((failures + 1))
    return 1
  fi
}

fail() {
  echo "FAIL: $*" >&2
  failures=$((failures + 1))
}

# has <file> <fixed string>: the file contains the string.
has() {
  grep -qF -- "$2" "$1" || fail "$(basename "$1") lacks: $2"
}

lacks() {
  if grep -qF -- "$2" "$1"; then fail "$(basename "$1") should not have: $2"; fi
}

# before <first> <second>: in the log, a line with <first> comes before one with <second>.
before() {
  a=$(grep -nF -- "$1" "$work/state/log" | head -n 1 | cut -d: -f1)
  b=$(grep -nF -- "$2" "$work/state/log" | head -n 1 | cut -d: -f1)
  if [ -z "$a" ] || [ -z "$b" ] || [ "$a" -ge "$b" ]; then fail "'$1' should come before '$2'"; fi
}

# Nothing of the run is left outside Docker: no source folder, no lock.
no_leftovers() {
  if [ -n "$(ls -A "$work/tmp")" ]; then fail "left in TMPDIR: $(ls -A "$work/tmp")"; fi
  if [ -e "$work/project/.trackside-update.lock" ]; then fail "left the lock behind"; fi
}

log=$work/state/log
out=$work/out

# Arguments.
run 0 -- --help && has "$out" "usage: update-from-main.sh"
for args in "--bogus" "--variant" "--variant huge" "--variant=" "--ref" "--ref=" "--ref -x" \
  "--ref a..b" "--ref main/" "--ref /main" "--ref a@{1}" "--ref x.lock" "--ref a;b" "--dir" \
  "--clean --ref main" "--clean --force"; do
  # shellcheck disable=SC2086 # split the arguments on purpose.
  run 2 -- $args || continue
  lacks "$log" "docker"
done
run 2 -- --ref "a b" || true
run 2 TRACKSIDE_HEALTH_TIMEOUT=soon -- || true

# Refusals.
run 1 FAKE_NO_COMPOSE=1 -- && has "$out" "Docker Compose v2"
run 1 FAKE_NO_BUILDX=1 -- && has "$out" "BuildKit"
run 1 FAKE_NOT_OPTED_IN=1 -- && has "$out" "COMPOSE_FILE=compose.yaml:compose.build.yaml"
run 1 -- --ref nonexistent && has "$out" "no branch or tag named nonexistent"
lacks "$log" "curl"
no_leftovers

# An update: download the commit, build, keep the old image as trackside:previous, restart,
# wait for healthy, and remove only what is older. The build cache stays.
if run 0 FAKE_RUNNING=1 FAKE_CACHE=1 FAKE_OLD_REVISION=0000000000000000000000000000000000000000 --; then
  has "$log" "curl https://codeload.github.com/slukedev/trackside/tar.gz/$main_sha"
  has "$log" "build-env commit=$main_sha ref= target="
  has "$log" "build-context $work/tmp/trackside-update."
  has "$log" "build-context-has-dockerfile"
  before "curl https://codeload.github.com" "tag sha256:old trackside:previous"
  before "tag sha256:old trackside:previous" "compose build trackside"
  before "compose build trackside" "compose up --detach --no-build trackside"
  before "compose up --detach --no-build trackside" "{{.State.Status}}"
  lacks "$log" "image rm trackside:previous"
  lacks "$log" "force-recreate"
  # Only the cache entries this update did not use go.
  has "$log" "buildx prune --force --filter description~=trackside --filter until="
  has "$log" "buildx prune --force --filter description~=ghcr.io/rust-cross/cargo-zigbuild --filter until="
  [ "$(grep -c 'buildx prune' "$log")" = 2 ] || fail "an update should prune only by age"
  lacks "$log" "buildx create"
  lacks "$log" "--builder"
  has "$out" "[6/6] Cleaning up"
  has "$out" "kept as trackside:previous"
  has "$out" "build cache for the next update: 3.2 GB, and 6.7 GB for the Rust build image."
  has "$out" "--clean removes it"
  no_leftovers
fi

# The image kept from the update before is removed once a newer one takes its place.
if run 0 FAKE_RUNNING=1 FAKE_CACHE=1 FAKE_OLD_PREVIOUS=1 --; then
  has "$log" "tag sha256:old trackside:previous"
  has "$log" "image rm sha256:older"
  lacks "$log" "image rm sha256:old "
fi

# A first install: nothing to keep or go back to.
if run 0 -- --variant slim; then
  has "$log" "build-env commit=$main_sha ref= target=slim"
  lacks "$log" "docker tag"
  has "$log" "compose up --detach --no-build trackside"
fi

# A release tag builds the commit it points to, not the tag object.
run 0 -- --ref trackside-v1.2.0 --variant=acquire &&
  has "$log" "build-env commit=$tag_commit ref=trackside-v1.2.0 target=acquire"
lacks "$log" "commit=$tag_object"

# A full commit hash needs no lookup.
run 0 -- --ref "$tag_object" && has "$log" "tar.gz/$tag_object"
lacks "$log" "git ls-remote"

# Already on that commit and variant: no download or build, but the server is still started.
if run 0 FAKE_RUNNING=1 FAKE_OLD_REVISION=$main_sha --; then
  has "$out" "Already running"
  lacks "$log" "curl"
  lacks "$log" "compose build"
  has "$log" "compose up --detach --no-build trackside"
fi
run 0 FAKE_RUNNING=1 FAKE_OLD_REVISION=$main_sha -- --variant slim && has "$log" "compose build trackside"
run 0 FAKE_RUNNING=1 FAKE_OLD_REVISION=$main_sha -- --force && has "$log" "compose build trackside"

# The new server reports unhealthy: it goes back to the previous image and removes the new one.
if run 1 FAKE_RUNNING=1 FAKE_CACHE=1 FAKE_UNHEALTHY=1 --; then
  before "compose up --detach --no-build trackside" "tag trackside:previous trackside:local"
  before "tag trackside:previous trackside:local" "compose up --detach --no-build --force-recreate trackside"
  has "$log" "compose logs --no-color --tail 30 trackside"
  has "$log" "image prune --force --filter label=io.github.slukedev.trackside.build=local"
  has "$out" "server log line"
  has "$out" "went back to the previous image"
  [ "$(cat "$work/state/container")" = sha256:old ] || fail "the server should run sha256:old again"
  no_leftovers
fi

# It never reports healthy within the time it has: the same.
if run 1 FAKE_RUNNING=1 FAKE_CACHE=1 FAKE_SLOW=1 TRACKSIDE_HEALTH_TIMEOUT=1 --; then
  has "$log" "compose up --detach --no-build --force-recreate trackside"
  has "$out" "went back to the previous image"
fi

# Starting the new container fails: the same.
run 1 FAKE_RUNNING=1 FAKE_CACHE=1 FAKE_UP_FAILS=1 -- &&
  has "$log" "tag trackside:previous trackside:local"

# A first install that doesn't come up has nothing to go back to.
if run 1 FAKE_UNHEALTHY=1 --; then
  has "$out" "no previous image to go back to"
  lacks "$log" "force-recreate"
fi

# A failed build leaves the server as it was (its image is already kept as previous).
if run 1 FAKE_RUNNING=1 FAKE_CACHE=1 FAKE_BUILD_FAILS=1 --; then
  lacks "$log" "compose up"
  has "$log" "tag sha256:old trackside:previous"
  lacks "$log" "tag trackside:previous trackside:local"
  lacks "$log" "image rm"
  lacks "$log" "buildx prune"
  no_leftovers
fi

# Downloads that fail or aren't the commit looked up: nothing is built.
run 1 FAKE_RUNNING=1 FAKE_DOWNLOAD_FAILS=1 -- && lacks "$log" "compose build"
if run 1 FAKE_RUNNING=1 FAKE_WRONG_COMMIT=1 --; then
  has "$out" "was not commit"
  lacks "$log" "compose build"
  no_leftovers
fi

# Low disk: refused before anything is downloaded. A first build needs more room than an
# update with the cache in place.
if run 1 FAKE_RUNNING=1 FAKE_CACHE=1 FAKE_DOCKER_FREE_KB=1048576 --; then
  has "$out" "not enough free space for Docker"
  lacks "$log" "curl"
fi
run 1 FAKE_DOCKER_FREE_KB=5242880 -- && has "$out" "about 12 GB"
run 0 FAKE_CACHE=1 FAKE_DOCKER_FREE_KB=5242880 -- && has "$log" "compose build trackside"
run 1 FAKE_TMP_FREE_KB=1000 -- && has "$out" "to download the source"

# One update at a time: a lock held by a live process refuses and is left alone; one left
# by a process that is gone is taken over.
mkdir "$work/project/.trackside-update.lock"
echo "$$" > "$work/project/.trackside-update.lock/pid"
if run 1 FAKE_RUNNING=1 --; then
  has "$out" "another update is already running here (process $$)"
  lacks "$log" "compose config"
  [ -e "$work/project/.trackside-update.lock/pid" ] || fail "removed another update's lock"
fi
sh -c 'exit 0' &
gone=$!
wait "$gone"
echo "$gone" > "$work/project/.trackside-update.lock/pid"
run 0 FAKE_RUNNING=1 FAKE_CACHE=1 -- && has "$out" "Taking over the lock"
no_leftovers

# --clean removes Trackside's build cache (and the builder an older script made), nothing else.
if run 0 FAKE_RUNNING=1 FAKE_CACHE=1 FAKE_OLD_BUILDER=1 -- --clean; then
  has "$log" "buildx prune --force --filter description~=trackside"
  has "$log" "buildx prune --force --filter description~=ghcr.io/rust-cross/cargo-zigbuild"
  lacks "$log" "until="
  has "$log" "buildx rm --force trackside-build"
  has "$out" "Removing Trackside's build cache (3.2 GB, and 6.7 GB for the Rust build image)"
  lacks "$log" "image rm"
  lacks "$log" "compose"
  [ ! -e "$work/state/cache" ] || fail "--clean left the cache"
fi
# An update removes that builder too.
run 0 FAKE_RUNNING=1 FAKE_CACHE=1 FAKE_OLD_BUILDER=1 -- && has "$log" "buildx rm --force trackside-build"

if [ "$failures" -gt 0 ]; then
  echo "$failures check(s) failed" >&2
  exit 1
fi
echo "update-from-main.sh: all checks passed"
