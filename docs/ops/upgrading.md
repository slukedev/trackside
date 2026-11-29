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

What [`update-from-main.sh`](../../packaging/scripts/update-from-main.sh) does, in six numbered
stages:

1. **Look up** the commit `main` points to now, so the download, the build and the image's
   revision label are that one commit. If the server already runs that commit and variant, it
   only makes sure the container is started, and stops there.
2. **Download** that commit's source from GitHub (`codeload.github.com`) into a temporary
   folder, on whichever of `$TMPDIR`, `/var/tmp` and `/tmp` has the most room, and check the
   archive is that commit. Before anything else it checks there is room: about 200 MB for the
   source, and in Docker's own folder about 3 GB for an update, 12 GB for a first build.
3. **Build** the image with Docker's own builder. The server keeps running meanwhile.
4. **Start** the server on the new image, with the same volumes and settings. The image it
   ran before stays, tagged `trackside:previous`.
5. **Wait** for the new server to report healthy (the image's healthcheck calls `/healthz`),
   for up to 3 minutes (`TRACKSIDE_HEALTH_TIMEOUT`, in seconds). If it reports unhealthy,
   keeps restarting or runs out of time, the script prints its last log lines and **goes back
   to `trackside:previous`** on its own, then removes the image that failed.
6. **Clean up**: removes the temporary folder, and every Trackside image but the new one and
   `trackside:previous`: older local builds and untagged ones (found by the
   `io.github.slukedev.trackside.build=local` label), and a release image the server ran
   before you switched to building, once it is two updates back. It touches no other image,
   container or project.

Only one update runs at a time in a folder: a second one stops with "another update is
already running", and a lock left by one that was killed is taken over. Stopping an update
with Ctrl-C before the new server has been checked puts the previous image back. The
temporary folder and the lock (`.trackside-update.lock`) are always removed.

Options, after `sh -s --` when piping (`... | sh -s -- --ref trackside-v1.2.0`):

| Option | Does |
|---|---|
| `--ref <ref>` | build a branch, a release tag (`trackside-v1.2.0`) or a full commit hash instead of `TRACKSIDE_BUILD_REF` (default `main`) |
| `--variant <name>` | `standard`, `slim` or `acquire` instead of `TRACKSIDE_BUILD_TARGET`; use `acquire` with `compose.acquire.yaml` |
| `--dir <folder>` | the Compose folder, if not the current one |
| `--force` | rebuild even if the server already runs that commit |
| `--clean` | remove Trackside's build cache, and nothing else, then stop; see below |

The options apply to that run only. To keep a ref or a variant, set `TRACKSIDE_BUILD_REF` or
`TRACKSIDE_BUILD_TARGET` in `.env`.

**Build time.** The first build compiles everything and downloads the Rust build image
(about 1.5 GB): about 7 to 15 minutes on a 4-core x86 machine, an hour or more on a Raspberry
Pi or a small NAS. Docker keeps what it compiled in its build cache, so a later update only
compiles Trackside's own crates; the dependencies are compiled again only when `Cargo.lock`,
a crate's manifest or the Rust version changes. Measured on a 4-core x86 machine: a first
build in 7 minutes on a fast connection, an update after a change to `trackside-core` in a
little over 4 minutes, almost all of it compiling. On a Raspberry Pi 4, expect an update to
take roughly a quarter of the first build's time, 15 to 25 minutes. Allow 2 GB of memory
either way.

**What stays on disk.** Between updates, measured for the standard variant on x86:

- the `trackside:local` and `trackside:previous` images, about 130 MB each to download, up
  to 470 MB each on disk with Docker's containerd image store; they share most layers;
- Trackside's build cache, about 2.6 GB: the Rust toolchain and the compiled dependencies
  (2.0 GB, for each CPU architecture you build for), and the downloaded crates (0.3 GB);
- the Rust build image the build starts from, `cargo-zigbuild`, 6.8 GB unpacked;
- the other images the build copies from (ffmpeg, and for `acquire` Deno and yt-dlp), which
  are also layers of the Trackside images.

After each update the script removes Trackside's build cache entries that update did not use
(the steps of older commits, dependencies compiled for an older `Cargo.lock`, a Rust build
image from an older pin), so the cache doesn't grow from one update to the next. Nothing is
left outside Docker. To give all of it back, run the script with `--clean`: it removes every
build cache entry whose description in `docker buildx du --verbose` names `trackside`, and
the Rust build image, and nothing else (another project that builds on `cargo-zigbuild`
would download it again). The next update then downloads and compiles everything again.
`docker builder prune` clears the rest of Docker's build cache, for every project.

If the build fails, the server keeps running the old image. The script needs Docker Compose
2.20 or later with the buildx plugin, curl and tar, and git or the GitHub API to look up the
commit.

`docker compose up -d --build` still works with `compose.build.yaml`: Docker then fetches the
git URL itself and builds with the same cache, but there is no health check, no
`trackside:previous` and no clean-up; `docker image prune` removes the replaced image.

- **Stay on one build:** set `TRACKSIDE_BUILD_REF` in `.env` to a full commit hash, and move it
  on purpose.
- **Go back to a release:** set `TRACKSIDE_BUILD_REF` to the release tag
  (`trackside-vX.Y.Z`) and run the script, or remove `compose.build.yaml` from `COMPOSE_FILE`
  and pull the release image. If `main` had a newer database schema, restore a backup as in
  [Downgrading](#downgrading).
