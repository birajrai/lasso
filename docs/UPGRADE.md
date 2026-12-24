# Upgrade and rollback

Stop Lasso before you replace the binary or the image. Two files matter as much as the object data:

- the data directory (`LASSO_DATA_DIR`, `/data` in the container)
- `<data-dir>/.lasso-keys.json`, the SSE-S3 keyring, unless you inject the master key with `LASSO_MASTER_KEY`

Losing the keyring makes SSE-S3 objects unreadable. There is no escrow key.

## Before you upgrade

1. Note the running version: `lasso --version`, or `GET /lasso/api/version`.
2. Stop the process and confirm nothing else is writing the data directory.
3. Copy the whole data directory, including hidden files, to a place that is not the live path.

```bash
sudo systemctl stop lasso
tar -C /var/lib -czf "/backup/lasso-$(date +%Y%m%d).tar.gz" lasso
```

The container equivalent is a copy of the volume while the container is stopped. Keep that copy until the new version has read and written the data you care about.

Bucket names `lasso` and `ui` are reserved. `CreateBucket` returns `400 InvalidBucketName`. If the data directory already has `buckets/lasso` or `buckets/ui`, this version refuses to start. `lasso check` reports `reserved-bucket` and does not delete the directory. Start the previous version, move the objects out, remove the bucket, then start this version. `ui` cannot be a working bucket: S3 names are at least 3 characters, and `/ui` is the console.

## Upgrade a binary

1. Download the archive for your platform and check `SHA256SUMS` ([platforms](PLATFORMS.md)).
2. Replace the binary.
3. Start Lasso with the same data directory, credentials, and master key as before.
4. Confirm the version and that the process stayed up:

```bash
lasso --version
curl -fsS http://127.0.0.1:9000/lasso/health/live
```

`/lasso/health/live` returns `{"status":"ok"}` and does not include the version. `/minio/health/live` is the same probe. The log line `on-disk format version 2` means the data directory was accepted. `/lasso/health/ready` and `/minio/health/ready` are `503` when the data directory cannot be read.

## Upgrade a container

Pin the version tag. `latest` moves.

```bash
docker pull ghcr.io/birajrai/lasso:1.0.0
docker stop lasso
docker rm lasso
docker run -d --name lasso \
  -p 9000:9000 \
  -v /var/lib/lasso:/data \
  -e LASSO_ACCESS_KEY \
  -e LASSO_SECRET_KEY \
  ghcr.io/birajrai/lasso:1.0.0
```

Keep the previous image on the host until you are sure you do not need to roll back (`docker image ls`).

## On-disk format

`<data-dir>/.lasso-format` records the layout version. New data directories start at format 2. Lasso refuses markers from a newer format.

Format 2 stores an object key that is also a prefix in a path such as `photos/cat.jpg/.lasso.object`.

## Rollback

Do not roll back to a pre-1.0 build after this upgrade. No format-1 binary was released. Builds from before 1.0.0 ignore `.lasso-format`. They start on a version 2 directory and then return `InternalError` for a key stored at `<key>/.lasso.object`. Deleting the marker does not make those objects readable.

Future releases refuse a marker newer than they understand. That refusal is the safe path. Do not delete the marker to force an older binary to start.

To undo an upgrade that has not yet stored data you need:

1. Stop the new process.
2. Restore the whole data directory from the backup taken before the upgrade, including `.lasso-keys.json` and `iam.json`. A keyring from a different copy will not decrypt objects or IAM access-key secrets.
3. Start the previous 1.0.x binary or image tag (not a pre-1.0 build) and check `/lasso/health/live`.
