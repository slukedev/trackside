# Upgrading and downgrading

## How upgrades work

- Releases follow semantic versioning. Within a major version, nothing you depend on is
  removed: the native API only gains things, config keys that get renamed keep their old name
  as an alias until the next major version, and Subsonic behaviour stays the same.
- When a new version needs a database change, it first writes
  `backups/pre-migrate-v<from>-v<to>-<time>.db`, then applies the change in a transaction. A
  crash or power cut in the middle leaves the old schema in place, and the next start tries
  again.
- Song, album and artist ids never change in an upgrade, so Tracks and other apps keep their
  playlists, favourites and downloads.
- The [changelog](../../CHANGELOG.md) says which releases change the database and anything you
  need to do.

## Checklist

Before:

- [ ] Read the changelog entries between your version and the new one.
- [ ] Check the last nightly backup exists (**Backups** in the dashboard), or make one:
      `trackside backup create`.
- [ ] Copy `backups/` and `secret.key` somewhere off the server if you haven't lately.
- [ ] Check there's free space on the data disk for at least one more copy of the database.

Upgrade:

- [ ] Docker Compose: change `TRACKSIDE_TAG` in `.env` (or keep `latest`), then
      `docker compose pull && docker compose up -d`.
- [ ] Docker Compose with `compose.build.yaml`: change `TRACKSIDE_BUILD_REF` in `.env` if
      you pin one, then run `update-from-main.sh` ([Running main](#running-main)).
- [ ] Docker: `docker pull ghcr.io/slukedev/trackside:<version>`, then remove and
      recreate the container with the same volumes.
- [ ] `.deb` or `.rpm`: install the new package; the service restarts by itself.
- [ ] Binary: replace the file and restart the service.

After:

- [ ] The log shows `database ready` with the new `schema` number and, if the database
      changed, `pre-migration backup written` just before it. `trackside version` prints the
      new version.
- [ ] `curl -s http://localhost:4747/readyz` says `"status": "ready"`.
- [ ] The dashboard's overview has no new warnings.
- [ ] Tracks connects, plays a song and shows recent changes.

Roll back when:

- the server doesn't reach ready within a few minutes and the log names an error you can't fix;
- playback or sign-in fails for everyone after the upgrade.

## Downgrading

A database that a newer version has migrated can't be opened by an older one. The older server
refuses to start, says the database is from a newer Trackside, and names the backups folder.
To go back, restore the `pre-migrate-v<from>-v<to>-<time>.db` written by that upgrade:

```sh
docker compose stop trackside
# set TRACKSIDE_TAG back to the old version in .env
docker compose run --rm trackside backup restore /data/backups/pre-migrate-v3-v4-20261114T101500Z.db
docker compose up -d
```

Anything that changed after the upgrade (new listens, playlists, accounts) is lost with the
restore. Tracks keeps unsent listens in its own outbox, so recent plays from phones are sent
again.

If the release didn't change the database, just run the old version; no restore is needed.

## Running main

No images are published between releases. To run `main`, build it on your machine: put
[`compose.build.yaml`](../../packaging/compose.build.yaml) beside `compose.yaml` and list it
last in `COMPOSE_FILE` in `.env` ([install.md](install.md#building-from-source-with-compose)).
That is the only change to your setup. Every commit on `main` has passed the full checks, but
nobody has used it yet, and it may break. Run it on a second server, or with a backup you're
ready to restore.

Then install or update with one command, in the folder with `compose.yaml`:

```sh
curl -fsSL https://raw.githubusercontent.com/slukedev/trackside/main/packaging/scripts/update-from-main.sh | sh
```

What [`update-from-main.sh`](../../packaging/scripts/update-from-main.sh) does, in order:

1. looks up the commit `main` points to now, so the build and the image's revision label are
   that one commit;
2. stops if the server already runs that commit and variant (then it only makes sure the
   container is started);
3. creates a BuildKit builder of its own, `trackside-build`, and builds the image in it from
   the git URL. Docker fetches the source itself, so no checkout is left on your disk, and the
   server keeps running during the build;
4. removes the builder, which takes its whole build cache, every intermediate stage and the
   fetched source with it, and the BuildKit image it ran on;
5. recreates the container on the new image, with the same volumes and settings;
6. removes the image it replaced (the previous local build, or the release image you
   switched from) once no container uses it, and any untagged image left by earlier local
   builds, which it finds by the `io.github.slukedev.trackside.build=local` label. It touches
   no other image, builder or cache.

Afterwards the only thing the build leaves on disk is the new `trackside:local` image, next to
your data volume, which is never touched. Run `docker images` and `docker buildx ls` to check.

Options, after `sh -s --` when piping (`... | sh -s -- --ref trackside-v1.2.0`):

| Option | Does |
|---|---|
| `--ref <ref>` | build a branch, a release tag (`trackside-v1.2.0`) or a full commit hash instead of `TRACKSIDE_BUILD_REF` (default `main`) |
| `--variant <name>` | `standard`, `slim` or `acquire` instead of `TRACKSIDE_BUILD_TARGET`; use `acquire` with `compose.acquire.yaml` |
| `--dir <folder>` | the Compose folder, if not the current one |
| `--keep-cache` | keep the builder and its cache, so the next update recompiles only what changed |
| `--force` | rebuild even if the server already runs that commit |

The options apply to that run only. To keep a ref or a variant, set `TRACKSIDE_BUILD_REF` or
`TRACKSIDE_BUILD_TARGET` in `.env`.

**Build time.** With no cache kept, every update compiles the server from scratch, the same
as a first build: about 10 to 15 minutes on a 4-core x86 machine, an hour or more on a
Raspberry Pi or a small NAS, plus downloading the Rust toolchain image and the base images
each time (they are removed again afterwards). It needs about 10 GB free and 2 GB of memory while it
runs. With `--keep-cache` a later update takes a few minutes, but the builder keeps several
GB of cache between updates; `docker buildx rm trackside-build` frees it, and the next run
without `--keep-cache` removes it too.

If the build fails, the server keeps running the old image, and the builder is removed all
the same. The script needs Docker Compose 2.20 or later with the buildx plugin, and git or
curl to look up the commit.

`docker compose up -d --build` still works with `compose.build.yaml`. It builds with
Docker's default builder, whose cache stays (`docker builder prune` frees it) and makes later
builds faster, and leaves the replaced image untagged (`docker image prune` removes it).

- **Stay on one build:** set `TRACKSIDE_BUILD_REF` in `.env` to a full commit hash, and move it
  on purpose.
- **Go back to a release:** set `TRACKSIDE_BUILD_REF` to the release tag
  (`trackside-vX.Y.Z`) and run the script, or remove `compose.build.yaml` from `COMPOSE_FILE`
  and pull the release image. If `main` had a newer database schema, restore a backup as in
  [Downgrading](#downgrading).
