#!/bin/sh
# Installs or updates Trackside from source (main by default) in a Docker Compose folder that
# layers compose.build.yaml, then removes everything the build made except the new image.
#
#   update-from-main.sh [--ref <branch|tag|commit>] [--variant <standard|slim|acquire>]
#                       [--dir <folder>] [--keep-cache] [--force]
#
# Run it in the folder with compose.yaml, compose.build.yaml and .env (COMPOSE_FILE listing
# compose.build.yaml), or pass --dir. --ref and --variant override TRACKSIDE_BUILD_REF and
# TRACKSIDE_BUILD_TARGET from .env for this run only. docs/ops/upgrading.md explains it.
#
# The build runs in a BuildKit builder of its own (trackside-build). Afterwards the builder
# and its cache, the BuildKit image it ran on, and the Trackside image that was
# replaced are removed; data volumes, other images and other builders are not touched. With
# --keep-cache the builder stays, so the next update only recompiles what changed.

set -eu

builder=trackside-build
# BuildKit for the builder, pinned like the images in the Dockerfile (docs/ops/releasing.md).
buildkit_image=docker.io/moby/buildkit:v0.35.1@sha256:baf6138eb8c37644800c7c913fba051e840ebb9ba13eaf92d92ef9a1712d0b4c
build_label=io.github.slukedev.trackside.build=local
target_label=io.github.slukedev.trackside.target
service=trackside

usage() {
  cat << 'USAGE'
usage: update-from-main.sh [--ref <branch|tag|commit>] [--variant <standard|slim|acquire>]
                           [--dir <folder>] [--keep-cache] [--force]

Builds Trackside from source in Docker, restarts it on the new image, and removes the
builder, its cache and the replaced image.

  --ref <ref>        branch, release tag or full commit hash (default: TRACKSIDE_BUILD_REF
                     in .env, else main)
  --variant <name>   standard, slim or acquire (default: TRACKSIDE_BUILD_TARGET in .env,
                     else standard)
  --dir <folder>     the Compose folder (default: the current one)
  --keep-cache       keep the builder and its cache, so the next update is faster
  --force            rebuild even if the server already runs that commit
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

# Everything runs from main, called on the last line, so that with `curl ... | sh` the shell
# has read the whole script before it runs any of it.
main() {
  ref=""
  variant=""
  dir=""
  keep_cache=false
  force=false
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
      --keep-cache) keep_cache=true; shift ;;
      --force) force=true; shift ;;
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

  command -v docker > /dev/null 2>&1 || die "docker is not installed"
  docker info > /dev/null 2>&1 || die "cannot reach the Docker daemon (is it running, and may this user use it?)"
  docker compose version > /dev/null 2>&1 || die "needs Docker Compose v2 (the 'docker compose' plugin)"
  docker buildx version > /dev/null 2>&1 || die "needs BuildKit through the docker buildx plugin"
  docker compose build --help 2>/dev/null | grep -q -- '--builder' ||
    die "this Docker Compose is too old to choose a builder; update it to 2.20 or later"

  if [ -n "$dir" ]; then
    cd "$dir" || die "no such folder: $dir"
  fi

  # --ref and --variant reach compose.build.yaml through the variables it reads; the commit is
  # resolved below, so one from the environment or .env must not win (empty counts as unset).
  export TRACKSIDE_BUILD_COMMIT=""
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

  # Resolves a branch or tag to the commit it points to now, so what is fetched, built and
  # labelled is one commit. A tag's own commit wins over a branch of the same name, as in git.
  resolve_commit() {
    if printf '%s\n' "$ref" | grep -Eq '^[0-9a-f]{40}$'; then
      echo "$ref"
      return 0
    fi
    if command -v git > /dev/null 2>&1; then
      refs=$(git ls-remote "$repo_url" "refs/tags/$ref^{}" "refs/tags/$ref" "refs/heads/$ref" 2>/dev/null) ||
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
    case "$repo_url" in
      https://github.com/*/*)
        if command -v curl > /dev/null 2>&1; then
          slug=${repo_url#https://github.com/}
          slug=${slug%.git}
          commit=$(curl -fsSL -H 'Accept: application/vnd.github.sha' \
            "https://api.github.com/repos/$slug/commits/$ref" 2>/dev/null) ||
            die "cannot look up $ref on GitHub (no git here, and the GitHub API refused)"
          if printf '%s\n' "$commit" | grep -Eq '^[0-9a-f]{40}$'; then
            echo "$commit"
            return 0
          fi
        fi
        ;;
    esac
    die "cannot look up which commit $ref is: install git (or curl), or pass --ref <full commit hash>"
  }

  commit=$(resolve_commit)
  export TRACKSIDE_BUILD_COMMIT="$commit"
  short=$(printf '%s' "$commit" | cut -c1-12)
  say "Trackside $ref at $short, variant $target, from $repo_url"

  image_id() {
    docker image inspect --format '{{.Id}}' "$1" 2>/dev/null || true
  }

  image_label() {
    docker image inspect --format "{{index .Config.Labels \"$2\"}}" "$1" 2>/dev/null || true
  }

  container=$(docker compose ps --all --quiet "$service" 2>/dev/null | head -n 1 || true)
  running_image=""
  if [ -n "$container" ]; then
    running_image=$(docker inspect --format '{{.Image}}' "$container" 2>/dev/null || true)
  fi
  old_image=$(image_id "$image")

  builder_made=false

  # Removes the builder, and with it every cache entry and stage of this build, and the
  # BuildKit image it ran on. Runs on success and on failure.
  remove_builder() {
    if [ "$keep_cache" = true ] || [ "$builder_made" != true ]; then
      return 0
    fi
    builder_made=false
    cache=$(docker buildx du --builder "$builder" 2>/dev/null | sed -n 's/^Total:[[:space:]]*//p' || true)
    say "Removing builder $builder and its build cache${cache:+ ($cache)}"
    docker buildx rm --force "$builder" > /dev/null 2>&1 ||
      echo "    could not remove it; run: docker buildx rm $builder" >&2
    # The BuildKit image, unless another container (another builder) runs on it.
    if [ -n "$(image_id "$buildkit_image")" ] &&
      [ -z "$(docker ps --all --quiet --filter "ancestor=$buildkit_image" 2>/dev/null)" ]; then
      say "Removing the BuildKit image it ran on (${buildkit_image%@*})"
      docker image rm "$buildkit_image" > /dev/null 2>&1 ||
        echo "    could not remove it; run: docker image rm ${buildkit_image%@*}" >&2
    fi
  }
  trap 'remove_builder' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM

  up_to_date=false
  if [ "$force" != true ] && [ -n "$old_image" ] && [ "$old_image" = "$running_image" ] &&
    [ "$(image_label "$image" org.opencontainers.image.revision)" = "$commit" ] &&
    [ "$(image_label "$image" "$target_label")" = "$target" ]; then
    up_to_date=true
    say "Already running $short ($target); nothing to build (--force rebuilds it)"
  fi

  if [ "$up_to_date" != true ]; then
    if docker buildx inspect "$builder" > /dev/null 2>&1; then
      say "Using builder $builder"
    else
      say "Creating builder $builder"
      docker buildx create --name "$builder" --driver docker-container \
        --driver-opt "image=$buildkit_image" > /dev/null
    fi
    builder_made=true

    say "Building $image${container:+ (the server keeps running meanwhile)}"
    docker compose build --builder "$builder" "$service"
  fi
  remove_builder

  # Recreates the container only if its image changed, and starts it if it was stopped.
  say "Starting $service on $image"
  docker compose up --detach --no-build "$service"

  new_image=$(image_id "$image")
  [ -n "$new_image" ] || die "$image is missing after the build"

  # The image the server ran before, when nothing uses it any more: the previous local build
  # (now untagged) or the published release image it switched from.
  for old in $old_image $running_image; do
    if [ "$old" = "$new_image" ]; then continue; fi
    docker image inspect "$old" > /dev/null 2>&1 || continue
    [ "$(image_label "$old" org.opencontainers.image.title)" = Trackside ] || continue
    if [ -n "$(docker ps --all --quiet --filter "ancestor=$old")" ]; then continue; fi
    name=$(docker image inspect --format '{{join .RepoTags ", "}}' "$old" 2>/dev/null || true)
    if [ -z "$name" ]; then name="the previous build, $(printf '%s' "${old#sha256:}" | cut -c1-12)"; fi
    say "Removing the replaced image ($name)"
    docker image rm "$old" > /dev/null 2>&1 ||
      echo "    could not remove it; run: docker image rm $old" >&2
  done

  # Untagged images left by earlier local builds (also by `docker compose up --build`).
  leftovers=$(docker image ls --quiet --filter dangling=true --filter "label=$build_label")
  if [ -n "$leftovers" ]; then
    say "Removing untagged images of earlier Trackside builds: $(echo "$leftovers" | tr '\n' ' ')"
    docker image prune --force --filter "label=$build_label" > /dev/null
  fi

  size=$(docker image ls --format '{{.Size}}' "$image" 2>/dev/null | head -n 1 || true)
  say "Done: $service runs $image at $short ($target)${size:+; the image takes $size}"
  if [ "$keep_cache" = true ]; then
    echo "    Kept builder $builder and its cache (--keep-cache); 'docker buildx rm $builder' removes them."
  fi
}

main "$@"
