# Releases: grace build, launch and update

How a domain gets from a pull request to a running app without anyone copying files by hand: three grace
commands, one release layout, one reusable workflow.

## The release layout

A release is one flat folder. It is the asset list of a GitHub Release, a local directory, or `/release` inside the
container image `ghcr.io/buckysoapxyz/<domain>:<tag>`:

| File | What it is | Trusted because |
|---|---|---|
| `<domain>.tar.gz` | the bundle: `BUNDLE.json`, the compose file, the images, ... | the signature |
| `<domain>.tar.gz.sig` | the signature over the bundle | [keys/release.allowed_signers](../keys/release.allowed_signers) |
| `<domain>-src.tar.gz` | the domain's `contract/`, `ui/` and `data/` at the tagged commit | its contract files must hash to the values in the signed `BUNDLE.json`; GitHub build provenance covers the rest |
| `compose.yml` | the compose override the release runs with, for people who start it without grace | informational: grace writes its own |
| `sbom.spdx.json` | SBOM of the application image | its GitHub attestation |

## grace build

```sh
grace build --out release dvdrental              # needs a token (README, "The hosted build")
grace build --arch arm64 --out release dvdrental # TARGET_ARCH works too
```

`grace build` sends the domain's files (`grace files <domain>` lists them) to the build service and writes the
release folder above, without the SBOM, which the workflow adds. It verifies the folder before it returns. While the
build service is busy it waits up to `GRACE_BUSY_WAIT` seconds.

## grace launch

```sh
grace launch ghcr.io/buckysoapxyz/dvdrental:pr-12        # an image a pull request pushed
grace launch https://github.com/BuckysoapXYZ/dvdrental/releases/tag/v1.2.0
grace launch ./release --port 8090                       # a folder from grace build
grace launch --down dvdrental                            # stop it (the data is kept)
```

In this order, and nothing is started before every check passes:

1. fetch the release (an image is pulled and `/release` copied out; a release page goes through the GitHub
   Releases API; a URL to `<domain>.tar.gz` also fetches its siblings);
2. verify the signature against `keys/release.allowed_signers` (`GRACE_ALLOWED_SIGNERS` points elsewhere).
   Unsigned releases are always refused;
3. extract it into a private folder and check every file hash and the exact file set in `BUNDLE.json`;
4. check the domain files against the contract hash in the signed `BUNDLE.json`;
5. start the app with its own database on `127.0.0.1:<port>` (default 8080, remembered);
6. wait until it serves (up to `GRACE_START_TIMEOUT` seconds), then print the URL.

New release bundles include both the app and database images, so once a release folder is on the host, `grace launch`
does not need an image registry. Older bundles without the database image still build it from their included files.

Releases are kept under `~/.local/share/grace/launch/<domain>/releases/<build>` (`GRACE_LAUNCH_HOME`); `current`
and `previous` point at the running one and the one before.

## grace update and the timer

`grace update` is `grace launch` for a host that serves a domain, run by a timer. It needs only HTTPS to GitHub
and the local Docker daemon:

```sh
grace update dvdrental                                    # latest release of BuckysoapXYZ/dvdrental
grace update dvdrental --from ./release                   # or a directory / URL
grace update dvdrental --port 8090                        # or --edge <network> to join a Docker network
grace update dvdrental --rollback                         # back to the previous release
```

- The default source is the latest GitHub Release of `$GRACE_ORG/<domain>` (`GRACE_ORG` defaults to
  `BuckysoapXYZ`). When the latest tag is the running one nothing is downloaded.
- Releases live in `<host-dir>/<domain>/releases/<build>` (`--host-dir`); `--port` and `--edge` are remembered.
- **Switch:** the new release is fetched into a staging folder, verified, then started under the same name, so the
  data carries over. If it does not come up, the previous release is started again and the command fails. On
  success `current` moves, `previous` keeps the old release for `--rollback`, and older releases are removed.
- **Provenance:** see below; `--require-attestation` makes it mandatory, `--attest-repo owner/repo` names the
  repository when the source is not a GitHub release.

Timer units are in `systemd/`:

```sh
sudo cp systemd/grace-update@.service systemd/grace-update@.timer /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable --now grace-update@dvdrental.timer
journalctl -u grace-update@dvdrental
```

The service runs as `deploy` (in the `docker` group) with grace at `/opt/grace/grace`; adjust `User=` and
`GRACE=` in a drop-in (`systemctl edit grace-update@.service`). Shared settings (`GRACE_ORG`, `GH_TOKEN`) go to
`/etc/grace/update.env`, per-domain arguments (`GRACE_UPDATE_ARGS=...`) to `/etc/grace/update-<domain>.env`.

## Verifying a release

grace does all of this before it starts anything; you can repeat it by hand.

- **Signature.** Releases are signed. grace verifies `<domain>.tar.gz.sig` offline against
  `keys/release.allowed_signers`, with the `ssh-keygen` that macOS and most Linux distributions ship. The key's
  fingerprint is in [SECURITY.md](../SECURITY.md).
- **File hashes.** `BUNDLE.json` inside the signed bundle lists the sha256 of every file. grace refuses a missing,
  extra or changed file, and domain sources whose contract does not hash to the signed value.
- **Provenance and SBOM.** A release built by the domain CI carries GitHub attestations: build provenance for
  `<domain>.tar.gz`, `<domain>-src.tar.gz` and the image, and an SBOM attestation. Check them with the GitHub CLI:

```sh
w=BuckysoapXYZ/grace/.github/workflows/build.yml   # the workflow that signs domain releases
gh attestation verify dvdrental.tar.gz -R BuckysoapXYZ/dvdrental --signer-workflow $w
gh attestation verify dvdrental-src.tar.gz -R BuckysoapXYZ/dvdrental --signer-workflow $w
gh attestation verify oci://ghcr.io/buckysoapxyz/dvdrental:v1.2.0 -R BuckysoapXYZ/dvdrental --signer-workflow $w
```

`grace update` runs these checks when `gh` is installed (it needs a token with no scopes in `GH_TOKEN`); without
`gh` it warns and relies on the signature. The signature answers *what* was built; the attestations answer
*which workflow* published it.

## The domain CI

A domain's `.github/workflows/ci.yml` is [templates/domain-ci.yml](../templates/domain-ci.yml) with its name
filled in. It calls `BuckysoapXYZ/grace/.github/workflows/build.yml@v1`, its only external reference, and
passes the Actions secret `BUCKYSOAP_TOKEN`. Dependabot ([templates/dependabot.yml](../templates/dependabot.yml))
proposes a bump when grace moves to `@v2`.

| Trigger | What happens |
|---|---|
| pull request from a fork | `grace check --offline` and an anonymous `grace lint`; no secret |
| pull request from the repository | check, lint, build; image `:pr-<n>`; a comment with the `grace launch` line |
| push to `main` | build; images `:main` and `:sha-<short>`; hosts update by pulling |
| run on `main` by hand (`gh workflow run build --ref main`) | the same build without a commit, e.g. after the build service changed |
| tag `v*` | a GitHub Release with the files above, image `:vX.Y.Z`, provenance and SBOM attestations |

A fork's code never runs with a secret, and documentation-only changes do not build. To use grace in another
workflow, the [setup-grace action](../action.yml) at the root of this repository puts `grace` on the PATH; its
inputs are `token` (pass `secrets.BUCKYSOAP_TOKEN`; empty for anonymous use) and `build-url` (default
`https://buckysoap.xyz/build`).
