#!/bin/bash
#
# Startup script of the service VM (Container-Optimized OS). Runs on every
# boot: sync the bucket onto the SSD boot disk, then run sal serve over that
# copy on port 80. The copy survives a stop, so after the first boot the sync
# only fetches what a build changed.
#
# Settings arrive as instance metadata attributes: image, bucket, with-ui.
set -uo pipefail

MD=http://metadata.google.internal/computeMetadata/v1
attr() { curl -fsS -H 'Metadata-Flavor: Google' "$MD/instance/attributes/$1" 2>/dev/null || true; }
log() { printf '==> %s\n' "$*"; }

IMAGE="$(attr image)"
BUCKET="$(attr bucket)"
WITH_UI="$(attr with-ui)"
registry="${IMAGE%%/*}"

export HOME=/var/tmp/home
mkdir -p "$HOME"
docker-credential-gcr configure-docker --registries="$registry" >/dev/null

D=/mnt/stateful_partition/sal
mkdir -p "$D"

# Stop the server from the last boot, so it never reads files the sync is
# replacing.
docker rm -f sal-serve >/dev/null 2>&1 || true

log "syncing $BUCKET into $D"
started=$SECONDS
until docker run --rm --network host -v "$D:/data" \
	gcr.io/google.com/cloudsdktool/google-cloud-cli:slim \
	gcloud storage rsync --recursive --delete-unmatched-destination-objects "$BUCKET" /data; do
	log "sync failed; retrying in 30 seconds"
	sleep 30
done
log "synced in $((SECONDS - started))s ($(du -sh "$D" | cut -f1))"

log "pulling $IMAGE"
until docker pull "$IMAGE"; do sleep 30; done

# Container-Optimized OS drops incoming connections other than SSH by default.
iptables -w -C INPUT -p tcp --dport 80 -j ACCEPT 2>/dev/null \
	|| iptables -w -A INPUT -p tcp --dport 80 -j ACCEPT

log "starting sal serve on port 80"
docker run -d --name sal-serve --restart unless-stopped --log-driver=gcplogs \
	-p 80:8080 -v "$D:/mnt/sal:ro" \
	--entrypoint /app/sal "$IMAGE" serve --data /mnt/sal ${WITH_UI:+--with-ui}
