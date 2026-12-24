# Cutting a release

Versions are [semantic versions](https://semver.org/spec/v2.0.0.html). The number in `Cargo.toml` is the release version. `ui/package.json` (`version`) must match it. The console bundle must not contain that string; the badge reads `GET /lasso/api/version` after login. `just dist-version-check` greps `ui/dist`.

`just version-check` fails when they differ. `lasso --version` prints it. A signed-in console session can read `GET /lasso/api/version`, and the console badge uses that. Unauthenticated health checks are `GET /lasso/health/live` and `/lasso/health/ready`, plus `/minio/health/live`, `/minio/health/ready`, `/minio/health/cluster`, and `/minio/health/cluster/read`. They report status only.

## Release notes

The GitHub Release body is generated from merged pull requests and commits since the previous tag. The release title is `Lasso <version>`.

## What the workflow publishes

`.github/workflows/release.yml` runs on a tag `vX.Y.Z`, on `workflow_dispatch`, and on pull requests.

| Event | What it does |
|---|---|
| Pull request | Builds the Linux amd64 musl binary and the amd64 image. Does not push or create a release |
| `workflow_dispatch` with **dry run** on (the default) | Builds every binary and both images. Does not push or create a release |
| Tag `vX.Y.Z`, or a dispatch with dry run off | Builds, pushes images, writes the multi-arch manifests, and creates the GitHub Release |

The tag, or the dispatch version input, must equal `Cargo.toml` (`v1.0.0` for version `1.0.0`).

Binaries:

- `lasso-linux-amd64` and `lasso-linux-arm64` — static musl, built on the matching architecture
- `lasso-macos-amd64` and `lasso-macos-arm64`

Each archive is one file named `lasso`. The release also contains `SHA256SUMS`.

Images, pushed to GHCR and Docker Hub:

- `birajrai/lasso:<version>-amd64` and `birajrai/lasso:<version>-aarch64`
- `birajrai/lasso:<version>` and `birajrai/lasso:latest` (multi-arch)

## First release

1. Merge the release-engineering changes and anything else that belongs in 1.0.0.
2. Confirm `Cargo.toml` and `ui/package.json` are `1.0.0`.
3. In the repository settings, add the Docker Hub secrets the workflow already reads:
   - `DOCKERHUB_USERNAME`
   - `DOCKERHUB_TOKEN` (a write token for `birajrai/lasso`, not your password)
4. GHCR uses `GITHUB_TOKEN`. The workflow has `packages: write`. After the first push, the package `ghcr.io/birajrai/lasso` is private until someone sets its visibility to public.
5. Tag the commit and push the tag. Do not create the tag until you intend to publish.

```bash
git checkout main
git pull
git tag v1.0.0
git push origin v1.0.0
```

6. Watch the Release workflow. When it is green, install from `SHA256SUMS`, run `lasso --version`, and follow [UPGRADE.md](UPGRADE.md) if a data directory already exists.

To rehearse without publishing, open **Actions → release → Run workflow** on the commit you care about, enter `v1.0.0`, and leave **dry run** enabled. That builds the matrix and uploads artifacts. It does not push images or open a GitHub Release.

## Smoke test a locally built image

Build each architecture (the arm64 build uses QEMU when the host is amd64):

```bash
docker buildx build --platform linux/amd64 -t lasso:smoke-amd64 --load .
docker buildx build --platform linux/arm64 -t lasso:smoke-arm64 --load .
```

Start one image with the dev credential switch. The smoke test expects that pair; do not use it outside a local test.

```bash
data="$(mktemp -d)"
docker run -d --name lasso-smoke -p 9000:9000 \
  -v "$data:/data" \
  -e LASSO_ALLOW_INSECURE_DEV=true \
  lasso:smoke-amd64
LASSO_SMOKE=1 ./tests/aws_cli_test.sh 9000 "$data"
docker rm -f lasso-smoke
rm -rf "$data"
```

`LASSO_SMOKE=1` checks `/lasso/health/live`, `/minio/health/live`, `/minio/health/cluster`, `.lasso-format`, and one `aws` plus `mc` upload. The rest of `tests/aws_cli_test.sh` is the full suite and runs when the variable is unset.
