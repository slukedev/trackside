#!/bin/sh
# Installs or updates Trackside from source (main by default) in a Docker Compose folder that
# layers compose.build.yaml.
#
#   update-from-main.sh [--ref <branch|tag|commit>] [--variant <standard|slim|acquire>]
#                       [--dir <folder>] [--force]
#   update-from-main.sh --clean
#
# Run it in the folder with compose.yaml, compose.build.yaml and .env (COMPOSE_FILE listing
# compose.build.yaml), or pass --dir. --ref and --variant override TRACKSIDE_BUILD_REF and
# TRACKSIDE_BUILD_TARGET from .env for this run only. docs/ops/upgrading.md explains it.
#
# It resolves the ref to one commit, downloads that commit's source from GitHub to a
# temporary folder, builds it with Docker's own builder, keeps the image the server ran as
# <name>:previous, recreates the server and waits for it to report healthy. If it doesn't,
# the server goes back to the previous image. Then the folder is deleted, and so is every
# Trackside image but the new and the previous one. Docker's build cache is kept: it holds
# the compiled dependencies that make the next update fast; only entries this update did not
# use are removed. --clean removes Trackside's part of it and the Rust build image. Data
# volumes, other images and other projects' build cache are not touched.

set -eu

service=trackside
build_label=io.github.slukedev.trackside.build=local
target_label=io.github.slukedev.trackside.target
lock_name=.trackside-update.lock
# What every step of Trackside's build has in its description in Docker's build cache, and
# what the Rust build image the build starts from has.
cache_filter='description~=trackside'
rust_image_filter='description~=ghcr.io/rust-cross/cargo-zigbuild'
# The builder an earlier version of this script made; it is removed if still there.
old_builder=trackside-build
stages=6

usage() {
  cat << 'USAGE'
usage: update-from-main.sh [--ref <branch|tag|commit>] [--variant <standard|slim|acquire>]
                           [--dir <folder>] [--force]
       update-from-main.sh --clean

Builds Trackside from source in Docker, restarts it on the new image, and goes back to the
previous image if the new one does not come up healthy. Keeps the new and the previous
image, and Docker's build cache so the next update is faster.

  --ref <ref>        branch, release tag or full commit hash (default: TRACKSIDE_BUILD_REF
                     in .env, else main)
  --variant <name>   standard, slim or acquire (default: TRACKSIDE_BUILD_TARGET in .env,
                     else standard)
  --dir <folder>     the Compose folder (default: the current one)
  --force            rebuild even if the server already runs that commit
  --clean            remove Trackside's build cache and the Rust build image, then exit;
                     the next update downloads and compiles everything again

TRACKSIDE_HEALTH_TIMEOUT sets how many seconds the new server has to report healthy
(default 180).
USAGE
}

bad_usage() {
  echo "update-from-main.sh: $1" >&2
  echo "Run update-from-main.sh --help for the options." >&2
  exit 2
}

die() {
  echo "update-from-main.sh: $1" >&2
  exit 1
}

say() {
  echo "==> $*"
}

stage_number=0
stage() {
  stage_number=$((stage_number + 1))
  echo "==> [$stage_number/$stages] $*"
}

# Free kilobytes under a folder, or nothing when that can't be told.
free_kb() {
  { df -Pk "$1" 2> /dev/null || true; } | awk 'NR == 2 { print $4 }'
}

image_id() {
  docker image inspect --format '{{.Id}}' "$1" 2> /dev/null || true
}

image_label() {
  docker image inspect --format "{{index .Config.Labels \"$2\"}}" "$1" 2> /dev/null || true
}

image_in_use() {
  [ -n "$(docker ps --all --quiet --filter "ancestor=$1" 2> /dev/null)" ]
}

# The bytes the build cache entries a filter matches take, from the SIZE column Docker prints
# (in kB, MB and GB of 1000), or 0.
cache_bytes() {
  { docker buildx du --filter "$1" 2> /dev/null || true; } | awk '
    NR > 1 && $3 ~ /^[0-9.]+[kMGT]?B$/ {
      unit = $3
      sub(/^[0-9.]+/, "", unit)
      scale = unit == "kB" ? 1e3 : unit == "MB" ? 1e6 : unit == "GB" ? 1e9 : unit == "TB" ? 1e12 : 1
      total += ($3 + 0) * scale
    }
    END { printf "%.0f\n", total }'
}

human() {
  awk -v b="$1" 'BEGIN { if (b >= 1e9) printf "%.1f GB", b / 1e9; else printf "%.0f MB", b / 1e6 }'
}

# Both sizes, for messages: "2.3 GB, and 6.7 GB for the Rust build image".
cache_sizes() {
  printf '%s' "$(human "$(cache_bytes "$cache_filter")")"
  rust=$(cache_bytes "$rust_image_filter")
  if [ "$rust" != 0 ]; then printf ', and %s for the Rust build image' "$(human "$rust")"; fi
}

remove_old_builder() {
  if docker buildx inspect "$old_builder" > /dev/null 2>&1; then
    say "Removing the $old_builder builder an earlier version of this script made"
    docker buildx rm --force "$old_builder" > /dev/null 2>&1 ||
      echo "    could not remove it; run: docker buildx rm $old_builder" >&2
  fi
}

clean_cache() {
  say "Removing Trackside's build cache ($(cache_sizes))"
  for filter in "$cache_filter" "$rust_image_filter"; do
    docker buildx prune --force --filter "$filter" > /dev/null ||
      die "docker could not remove it; nothing else was changed"
  done
  remove_old_builder
  say "Done. The next update compiles everything again. Images were not touched."
}

# Everything runs from main, called on the last line, so that with `curl ... | sh` the shell
# has read the whole script before it runs any of it; the exit on that line stops it there.
main() {
  ref=""
  variant=""
  dir=""
  force=false
  clean=false
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --ref | --variant | --dir)
        if [ "$#" -lt 2 ] || [ -z "$2" ]; then bad_usage "$1 needs a value"; fi
        case "$1" in
          --ref) ref=$2 ;;
          --variant) variant=$2 ;;
          --dir) dir=$2 ;;
        esac
        shift 2
        ;;
      --ref=* | --variant=* | --dir=*)
        value=${1#*=}
        [ -n "$value" ] || bad_usage "${1%%=*} needs a value"
        case "$1" in
          --ref=*) ref=$value ;;
          --variant=*) variant=$value ;;
          --dir=*) dir=$value ;;
        esac
        shift
        ;;
      --force) force=true; shift ;;
      --clean) clean=true; shift ;;
      --keep-cache) shift ;; # The cache is always kept now.
      -h | --help) usage; exit 0 ;;
      *) bad_usage "unknown argument: $1" ;;
    esac
  done

  if [ -n "$ref" ]; then
    case "$ref" in
      -* | *..* | */ | /* | *//* | *.lock | *@\{*) bad_usage "not a branch, tag or commit: $ref" ;;
    esac
    printf '%s\n' "$ref" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9._/-]*$' ||
      bad_usage "not a branch, tag or commit: $ref"
  fi
  case "$variant" in
    "" | standard | slim | acquire) ;;
    *) bad_usage "--variant is standard, slim or acquire, not $variant" ;;
  esac
  if [ "$clean" = true ] && { [ -n "$ref$variant$dir" ] || [ "$force" = true ]; }; then
    bad_usage "--clean runs on its own"
  fi
  started_at=$(date +%s)
  health_timeout=${TRACKSIDE_HEALTH_TIMEOUT:-180}
  case "$health_timeout" in
    "" | *[!0-9]*) bad_usage "TRACKSIDE_HEALTH_TIMEOUT is a number of seconds, not $health_timeout" ;;
  esac

  command -v docker > /dev/null 2>&1 || die "docker is not installed"
  docker info > /dev/null 2>&1 || die "cannot reach the Docker daemon (is it running, and may this user use it?)"
  docker buildx version > /dev/null 2>&1 || die "needs BuildKit through the docker buildx plugin"
  if [ "$clean" = true ]; then
    clean_cache
    return 0
  fi
  docker compose version > /dev/null 2>&1 || die "needs Docker Compose v2 (the 'docker compose' plugin)"
  command -v curl > /dev/null 2>&1 || die "needs curl to download the source"
  command -v tar > /dev/null 2>&1 || die "needs tar to unpack the source"

  if [ -n "$dir" ]; then
    cd "$dir" || die "no such folder: $dir"
  fi

  # One update at a time in this folder: two would build over each other and fight over the
  # container. The lock is a folder holding the owner's process id, removed on exit.
  work=""
  locked=false
  phase=""
  trap 'finish' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  if ! mkdir "$lock_name" 2> /dev/null; then
    [ -d "$lock_name" ] || die "cannot write in $(pwd)"
    holder=$(cat "$lock_name/pid" 2> /dev/null || true)
    # Alive, or run by another user (whom kill may not signal).
    if [ -n "$holder" ] && { kill -0 "$holder" 2> /dev/null || [ -d "/proc/$holder" ]; }; then
      die "another update is already running here (process $holder)"
    fi
    say "Taking over the lock a stopped update left behind"
    rm -rf "$lock_name"
    mkdir "$lock_name" || die "another update started at the same time"
  fi
  locked=true
  echo "$$" > "$lock_name/pid"

  # --ref and --variant reach compose.build.yaml through the variables it reads; the commit
  # and the source folder are set below, so ones from the environment or .env must not win
  # (empty counts as unset).
  export TRACKSIDE_BUILD_COMMIT="" TRACKSIDE_BUILD_CONTEXT=""
  if [ -n "$ref" ]; then export TRACKSIDE_BUILD_REF="$ref"; fi
  if [ -n "$variant" ]; then export TRACKSIDE_BUILD_TARGET="$variant"; fi

  config=$(docker compose config "$service" 2>&1) ||
    die "docker compose cannot read this folder's compose files ($(pwd)):
$config"
  build_settings=$(printf '%s\n' "$config" | awk '
    /^    build:/ { inside = 1; next }
    inside && /^    [^ ]/ { inside = 0 }
    inside && /^      context:/ { print "context " $2 }
    inside && /^      target:/ { print "target " $2 }
  ')
  context=$(printf '%s\n' "$build_settings" | sed -n 's/^context //p')
  target=$(printf '%s\n' "$build_settings" | sed -n 's/^target //p')
  image=$(printf '%s\n' "$config" | sed -n 's/^    image: //p' | head -n 1)
  case "$context" in
    https://*#* | http://*#*) ;;
    *) die "the $service service here is not built from git. Opt in first: put compose.build.yaml
in this folder and add it last to COMPOSE_FILE in .env, for example
  COMPOSE_FILE=compose.yaml:compose.build.yaml
(docs/ops/install.md, Building from source with Compose)" ;;
  esac
  [ -n "$image" ] || die "the $service service has no image name to build into"
  target=${target:-standard}
  repo_url=${context%%#*}
  ref=${context#*#}
  ref=${ref%%:*}
  case "$repo_url" in
    https://github.com/*/*) ;;
    *) die "$repo_url is not on GitHub, and the source is downloaded from GitHub" ;;
  esac
  slug=${repo_url#https://github.com/}
  slug=${slug%.git}
  slug=${slug%/}
  printf '%s\n' "$slug" | grep -Eq '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' ||
    die "$repo_url does not name a GitHub repository"
  # The tag the image the server ran before keeps, so it can go back to it.
  case "${image##*:}" in
    "$image" | */*) image_repo=$image ;;
    *) image_repo=${image%:*} ;;
  esac
  previous_tag=$image_repo:previous

  # Resolves a branch or tag to the commit it points to now, so what is downloaded, built
  # and labelled is one commit. A tag's own commit wins over a branch of the same name, as
  # in git.
  resolve_commit() {
    if printf '%s\n' "$ref" | grep -Eq '^[0-9a-f]{40}$'; then
      echo "$ref"
      return 0
    fi
    if command -v git > /dev/null 2>&1; then
      refs=$(git ls-remote "$repo_url" "refs/tags/$ref^{}" "refs/tags/$ref" "refs/heads/$ref" 2> /dev/null) ||
        die "cannot reach $repo_url to look up $ref"
      for name in "refs/tags/$ref^{}" "refs/tags/$ref" "refs/heads/$ref"; do
        commit=$(printf '%s\n' "$refs" | awk -v want="$name" '$2 == want { print $1; exit }')
        if [ -n "$commit" ]; then
          echo "$commit"
          return 0
        fi
      done
      die "$repo_url has no branch or tag named $ref; give a full 40-character commit hash to build one commit"
    fi
    commit=$(curl -fsSL -H 'Accept: application/vnd.github.sha' \
      "https://api.github.com/repos/$slug/commits/$ref" 2> /dev/null) ||
      die "cannot look up $ref on GitHub (no git here, and the GitHub API refused)"
    printf '%s\n' "$commit" | grep -Eq '^[0-9a-f]{40}$' ||
      die "cannot look up which commit $ref is: install git, or pass --ref <full commit hash>"
    echo "$commit"
  }

  stage "Looking up $ref in $slug"
  commit=$(resolve_commit)
  export TRACKSIDE_BUILD_COMMIT="$commit"
  short=$(printf '%s' "$commit" | cut -c1-12)
  say "Trackside $ref is $short; variant $target"

  container=$(docker compose ps --all --quiet "$service" 2> /dev/null | head -n 1 || true)
  running_image=""
  if [ -n "$container" ]; then
    running_image=$(docker inspect --format '{{.Image}}' "$container" 2> /dev/null || true)
  fi
  old_image=$(image_id "$image")

  if [ "$force" != true ] && [ -n "$old_image" ] && [ "$old_image" = "$running_image" ] &&
    [ "$(image_label "$image" org.opencontainers.image.revision)" = "$commit" ] &&
    [ "$(image_label "$image" "$target_label")" = "$target" ]; then
    say "Already running $short ($target); nothing to build (--force rebuilds it)"
    docker compose up --detach --no-build "$service"
    return 0
  fi

  # The source goes where there is room (/tmp is often small, or memory), and the build
  # into Docker's own folder, which needs room for the build and the new image. A first
  # build, with nothing cached, needs much more.
  tmpbase="" best=0
  for d in "${TMPDIR:-/tmp}" /var/tmp /tmp; do
    case "$d" in /*) ;; *) continue ;; esac
    if [ ! -d "$d" ] || [ ! -w "$d" ]; then continue; fi
    free=$(free_kb "$d")
    if [ -n "$free" ] && [ "$free" -gt "$best" ]; then
      best=$free
      tmpbase=$d
    fi
  done
  [ -n "$tmpbase" ] || die "found no writable temporary folder (set TMPDIR)"
  [ "$best" -ge 204800 ] || die "not enough free space to download the source: it needs about 200 MB in $tmpbase"
  if [ "$(cache_bytes "$cache_filter")" -gt 1000000000 ]; then need_gb=3; else need_gb=12; fi
  docker_root=$(docker info --format '{{.DockerRootDir}}' 2> /dev/null || true)
  docker_free=""
  if [ -n "$docker_root" ] && [ -d "$docker_root" ]; then docker_free=$(free_kb "$docker_root"); fi
  if [ -n "$docker_free" ] && [ "$docker_free" -lt $((need_gb * 1048576)) ]; then
    die "not enough free space for Docker to build Trackside: it needs about $need_gb GB in $docker_root, which has $((docker_free / 1048576)) GB. Nothing was changed."
  fi

  work=$(mktemp -d "$tmpbase/trackside-update.XXXXXX") || die "cannot make a folder in $tmpbase"
  mkdir "$work/src"

  stage "Downloading $slug at $short"
  # To a file first, so a retry after a dropped connection starts over instead of feeding
  # tar half of one download and then all of the next.
  curl -fsSL --retry 3 --connect-timeout 20 --max-time 600 -o "$work/source.tar.gz" \
    "https://codeload.github.com/$slug/tar.gz/$commit" ||
    die "could not download the source from GitHub; nothing was changed"
  # GitHub names the archive's folder after the commit: proof this is the commit looked up.
  top=$(tar -tzf "$work/source.tar.gz" | sed -n 1p)
  case "$top" in
    *-"$commit"/) ;;
    *) die "the download from GitHub was not commit $short; try again later" ;;
  esac
  tar -xzf "$work/source.tar.gz" -C "$work/src" --strip-components=1 --no-same-owner
  rm -f "$work/source.tar.gz"
  [ -f "$work/src/packaging/docker/Dockerfile" ] ||
    die "commit $short has no packaging/docker/Dockerfile to build"
  export TRACKSIDE_BUILD_CONTEXT="$work/src"

  # The image to go back to: the one the server runs, or else the last one built here. It is
  # tagged before the build moves its other name away (Docker may drop an image left without
  # a name).
  previous=${running_image:-$old_image}
  old_previous=$(image_id "$previous_tag")
  if [ "$previous" = "$old_previous" ]; then
    old_previous=""
  elif [ -n "$previous" ] && ! docker tag "$previous" "$previous_tag" 2> /dev/null; then
    say "The image the server runs has no name Docker can give it another; if the new one"
    say "doesn't come up, there is nothing to go back to"
    previous="" old_previous=""
  fi

  stage "Building $image${container:+ (the server keeps running meanwhile)}"
  docker compose build "$service" || die "the build failed; the server was not changed"
  new_image=$(image_id "$image")
  [ -n "$new_image" ] || die "$image is missing after the build"
  if [ "$new_image" = "$running_image" ]; then
    say "The build is the image the server already runs"
    docker compose up --detach --no-build "$service"
    return 0
  fi
  if [ "$new_image" = "$previous" ]; then previous=""; fi

  stage "Starting $service on the new image"
  phase=applying
  up=0
  docker compose up --detach --no-build "$service" || up=$?

  stage "Waiting for $service to report healthy (up to $health_timeout seconds)"
  if [ "$up" = 0 ] && wait_healthy "$new_image"; then
    phase=healthy
    say "$service is healthy on $short"
  else
    show_logs
    if [ -z "$previous" ]; then
      phase=failed
      die "the new server did not come up healthy, and there is no previous image to go back to.
Check 'docker compose logs $service'."
    fi
    roll_back
    phase=failed
    if wait_healthy "$previous"; then
      remove_images "$previous" ""
      die "the new server did not come up healthy, so it went back to the previous image.
If the logs above say the database is from a newer Trackside, the new version had already
upgraded it: restore the backup it made first (docs/ops/upgrading.md, Downgrading)."
    fi
    die "the new server did not come up healthy, and the previous one hasn't either.
Check 'docker compose logs $service'; docs/ops/upgrading.md, Downgrading, has the way back."
  fi

  stage "Cleaning up"
  remove_images "$new_image" "$previous" "$old_previous"
  # Build cache entries of Trackside's that this update did not use: the steps of older
  # commits, dependencies compiled for an older Cargo.lock, an older Rust build image.
  unused_for=$(($(date +%s) - started_at + 600))
  for filter in "$cache_filter" "$rust_image_filter"; do
    docker buildx prune --force --filter "$filter" --filter "until=${unused_for}s" > /dev/null 2>&1 || true
  done
  remove_old_builder
  size=$(docker image ls --format '{{.Size}}' "$image" 2> /dev/null | head -n 1 || true)
  say "Done: $service runs $image at $short ($target)${size:+; the image takes $size}"
  if [ -n "$previous" ]; then
    echo "    The image it ran before is kept as $previous_tag, to go back to."
  fi
  echo "    Docker keeps Trackside's build cache for the next update: $(cache_sizes)."
  echo "    update-from-main.sh --clean removes it."
}

# Waits for the service's container to run the given image and report healthy (or, without
# a healthcheck, to stay up for 30 seconds). Fails as soon as it is unhealthy or restarts.
wait_healthy() {
  want=$1
  waited_from=$(date +%s)
  stable_since=""
  while :; do
    now=$(date +%s)
    id=$(docker compose ps --all --quiet "$service" 2> /dev/null | head -n 1 || true)
    state=""
    if [ -n "$id" ]; then
      state=$(docker inspect --format '{{.Image}} {{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}} {{.RestartCount}}' "$id" 2> /dev/null || true)
    fi
    # shellcheck disable=SC2086 # split the four fields on purpose.
    set -- $state
    if [ "$#" = 4 ] && [ "$1" = "$want" ]; then
      case "$2 $3 $4" in
        "running healthy 0") return 0 ;;
        *" unhealthy "* | exited* | dead* | restarting* | *" "[1-9]*) return 1 ;;
        "running none 0")
          stable_since=${stable_since:-$now}
          [ $((now - stable_since)) -lt 30 ] || return 0
          ;;
      esac
    fi
    [ $((now - waited_from)) -lt "$health_timeout" ] || return 1
    sleep 2
  done
}

show_logs() {
  echo "    The last lines it logged:" >&2
  docker compose logs --no-color --tail 30 "$service" 2>&1 | sed 's/^/    | /' >&2 || true
}

roll_back() {
  say "Going back to the previous image"
  docker tag "$previous_tag" "$image" || true
  docker compose up --detach --no-build --force-recreate "$service" || true
}

# Removes Trackside images other than the given ones, once no container uses them: images
# with the local-build label (also untagged ones), and the image that was the previous one
# before this update (which can be a release image the server ran before it was built here).
remove_images() {
  keep="$1 $2"
  displaced=${3:-}
  docker image ls --filter "label=$build_label" --format '{{.Repository}}:{{.Tag}} {{.ID}}' 2> /dev/null |
    while read -r name id; do
      case "$name" in *"<none>"*) continue ;; esac
      kept=false
      for k in $keep; do
        case "$k" in "$id"* | "sha256:$id"*) kept=true ;; esac
      done
      if [ "$kept" = true ] || image_in_use "$id"; then continue; fi
      say "Removing the older build $name"
      docker image rm "$name" > /dev/null 2>&1 || echo "    could not remove it; run: docker image rm $name" >&2
    done
  if [ -n "$displaced" ] && docker image inspect "$displaced" > /dev/null 2>&1; then
    kept=false
    for k in $keep; do [ "$k" = "$displaced" ] && kept=true; done
    if [ "$kept" != true ] && [ "$(image_label "$displaced" org.opencontainers.image.title)" = Trackside ] &&
      ! image_in_use "$displaced"; then
      name=$(docker image inspect --format '{{join .RepoTags ", "}}' "$displaced" 2> /dev/null || true)
      say "Removing the image kept from before the last update (${name:-$displaced})"
      docker image rm "$displaced" > /dev/null 2>&1 ||
        echo "    could not remove it; run: docker image rm $displaced" >&2
    fi
  fi
  if [ -n "$(docker image ls --quiet --filter dangling=true --filter "label=$build_label" 2> /dev/null)" ]; then
    say "Removing untagged images of earlier Trackside builds"
    docker image prune --force --filter "label=$build_label" > /dev/null 2>&1 || true
  fi
}

# On exit: an update stopped while the new container was going in puts the previous one
# back; the downloaded source and the lock are always removed.
# shellcheck disable=SC2317,SC2329 # the EXIT trap runs it.
finish() {
  status=$?
  trap - EXIT INT TERM
  if [ "$phase" = applying ] && [ -n "${previous:-}" ]; then
    echo "update-from-main.sh: stopped before the new server was checked" >&2
    roll_back
  fi
  if [ -n "$work" ]; then rm -rf "$work"; fi
  if [ "$locked" = true ]; then rm -rf "$lock_name"; fi
  exit "$status"
}

main "$@"; exit
