<div align="center">

<img src="ui/public/logo.svg" width="80" alt="Lasso logo" />

# Lasso

S3-compatible object storage in a single Rust binary.

</div>

Lasso stores buckets and objects on a local filesystem and serves them through an S3 API and a built-in web console. It runs as one process, needs no database, and can be backed up with the data directory.

## Features

- AWS Signature Version 4 authentication, presigned URLs, path-style requests, and optional virtual-hosted-style requests
- Web console for browsing objects and managing buckets, users, access keys, and policies
- Multipart uploads, object versioning, tags, CORS, lifecycle expiration, range requests, and checksums
- Server-side encryption with SSE-S3 or SSE-C
- Optional erasure coding for object data
- Health endpoints and an offline `lasso check` command for storage inspection
- Linux and macOS release binaries, plus Docker images for `amd64` and `arm64`

S3 compatibility is documented in [COMPATIBILITY.md](COMPATIBILITY.md). Lasso implements a useful subset of S3 and MinIO behavior; check that list for unsupported or partial operations before migrating a workload.

## Quick start

The container image is published to [GHCR](https://github.com/birajrai/lasso/pkgs/container/lasso) and [Docker Hub](https://hub.docker.com/r/birajrai/lasso).

```bash
export LASSO_ACCESS_KEY="local-admin"
export LASSO_SECRET_KEY="$(openssl rand -hex 24)"

docker run -d --name lasso \
  -p 9000:9000 \
  -v lasso-data:/data \
  -e LASSO_ACCESS_KEY \
  -e LASSO_SECRET_KEY \
  ghcr.io/birajrai/lasso:latest
```

Open [http://localhost:9000/ui/](http://localhost:9000/ui/) and sign in with the values in `LASSO_ACCESS_KEY` and `LASSO_SECRET_KEY`.

Use the same credentials with AWS CLI:

```bash
export AWS_ACCESS_KEY_ID="$LASSO_ACCESS_KEY"
export AWS_SECRET_ACCESS_KEY="$LASSO_SECRET_KEY"
export AWS_DEFAULT_REGION="us-east-1"

aws --endpoint-url http://localhost:9000 s3 mb s3://photos
aws --endpoint-url http://localhost:9000 s3 cp ./photo.jpg s3://photos/
aws --endpoint-url http://localhost:9000 s3 ls s3://photos/
```

Lasso refuses to start with its built-in `lassoadmin` credentials unless `--allow-insecure-dev` is set. Use that flag only for local development. For a bind-mounted data directory, make sure the container user can write to it; a named volume is the easiest Docker setup.

## Run from source

Install Rust 1.89 or newer and Bun 1.4.4. The repository pins Rust 1.97.1 in `rust-toolchain.toml`.

```bash
cd ui && bun install --frozen-lockfile
cd ..

export LASSO_ACCESS_KEY="local-admin"
export LASSO_SECRET_KEY="$(openssl rand -hex 24)"

cargo run --release -- --data-dir ./data --port 9000
```

The build compiles the web console and embeds it in the `lasso` binary. The console is served at `/ui/`.

## Configuration

Settings can be passed as command-line flags or environment variables. Run `lasso --help` for the full list.

| Environment variable | Default | Purpose |
| --- | --- | --- |
| `LASSO_ADDRESS` | `0.0.0.0` | Address to listen on |
| `LASSO_PORT` | `9000` | HTTP port |
| `LASSO_DATA_DIR` | `./data` | Filesystem storage directory |
| `LASSO_ACCESS_KEY` | `lassoadmin` | Administrator access key |
| `LASSO_SECRET_KEY` | `lassoadmin` | Administrator secret key |
| `LASSO_REGION` | `us-east-1` | S3 region |
| `LASSO_DOMAIN` | unset | Base domain for virtual-hosted-style requests |
| `LASSO_MASTER_KEY` | generated keyring | External base64 encoded 32-byte SSE-S3 master key |
| `LASSO_MASTER_KEY_FILE` | unset | File containing an SSE-S3 master key |
| `LASSO_ERASURE_CODING` | `false` | Enable erasure coding |

Some settings have MinIO-compatible environment aliases. See [Configuration](docs/PRODUCTION.md) for deployment guidance and [SSE-S3 master keys](#encryption-and-backups) for key handling.

### Virtual-hosted-style requests

Path-style requests work without extra configuration. To use `bucket.s3.example.com`, set the base domain and configure DNS so bucket subdomains resolve to the Lasso server:

```bash
LASSO_DOMAIN=s3.example.com lasso --data-dir ./data
```

The console and service routes remain on the base host. See [the compatibility guide](COMPATIBILITY.md) for addressing details.

## Data, encryption, and backups

Lasso is a single-node server. It does not replicate data between machines. Back up the full data directory together and test restoring it before relying on it.

When using SSE-S3, back up the keyring stored in the data directory. If you set `LASSO_MASTER_KEY` or `LASSO_MASTER_KEY_FILE`, keep that key in your secret backup plan as well. Losing the required master key makes encrypted objects unreadable. SSE-C objects require the customer-provided key on each request.

Take backups while Lasso is stopped or from a consistent filesystem snapshot. The [production checklist](docs/PRODUCTION.md) covers TLS, credentials, restore checks, storage limits, and repair guidance. Use `lasso check --help` for storage inspection options.

## Health checks

The container image runs `lasso healthcheck`. For external probes, use the unauthenticated live endpoint:

```bash
curl -fsS http://127.0.0.1:9000/lasso/health/live
```

The readiness endpoint checks that the data directory can be read:

```bash
curl -fsS http://127.0.0.1:9000/lasso/health/ready
```

## Development

The UI is under `ui/`; Rust server code is under `src/`. Common tasks use [`just`](https://github.com/casey/just):

```bash
just dev    # Rust server and Vite with hot reload
just check  # formatting, linting, Rust and UI tests, generated API check
just e2e    # Playwright end-to-end tests
```

See [supported platforms](docs/PLATFORMS.md), [S3 compatibility](docs/s3-compatibility.md), [production deployment](docs/PRODUCTION.md), and [upgrade notes](docs/UPGRADE.md) for more detail.

## License

Lasso is licensed under the [MIT License](LICENSE). Copyright © 2026 Biraj Rai.
