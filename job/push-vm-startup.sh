#!/bin/bash
#
# Startup script of the ephemeral publish VM (Container-Optimized OS). Syncs the
# data product from the bucket onto this VM's disk, runs job/push.sh in the job
# image to `sal push` it to Artifact Registry, then deletes this VM whatever
# happened. If this script never gets that far, the VM's max run duration
# deletes it anyway (see google_compute_instance_template.push).
#
# Settings arrive as instance metadata attributes: image, bucket, target.
set -uo pipefail

MD=http://metadata.google.internal/computeMetadata/v1
md() { curl -fsS -H 'Metadata-Flavor: Google' "$MD/$1"; }
attr() { md "instance/attributes/$1" 2>/dev/null || true; }
log() { printf '==> %s\n' "$*"; }

NAME="$(md instance/name)"
ZONE="$(md instance/zone | awk -F/ '{print $NF}')"
PROJECT="$(md project/project-id)"

self_destruct() {
	log "deleting this VM ($NAME)"
	local token
	token="$(md instance/service-accounts/default/token | sed -E 's/.*"access_token":"([^"]+)".*/\1/')"
	curl -fsS -X DELETE -H "Authorization: Bearer $token" \
		"https://compute.googleapis.com/compute/v1/projects/$PROJECT/zones/$ZONE/instances/$NAME" >/dev/null \
		|| log "could not delete the VM; the max run duration will"
}
trap self_destruct EXIT

IMAGE="$(attr image)"
BUCKET="$(attr bucket)"
TARGET="$(attr target)"
registry="${IMAGE%%/*}"

export HOME=/var/tmp/home
mkdir -p "$HOME"
docker-credential-gcr configure-docker --registries="$registry" >/dev/null

W=/mnt/stateful_partition/publish
rm -rf "$W"
mkdir -p "$W/sync"

log "syncing $BUCKET into $W/sync ($(df -h "$W" | awk 'NR==2{print $4}') free on disk)"
until docker run --rm --network host -v "$W:/work" \
	gcr.io/google.com/cloudsdktool/google-cloud-cli:slim \
	gcloud storage rsync --recursive "$BUCKET" /work/sync; do
	log "sync failed; retrying in 30 seconds"
	sleep 30
done

log "pulling $IMAGE"
docker pull "$IMAGE" || exit 1

log "pushing to $TARGET"
docker run --rm --network host --log-driver=gcplogs \
	-v "$W:/work" \
	-e TARGET="$TARGET" \
	--entrypoint /app/push.sh \
	"$IMAGE"
status=$?
log "push exited with status $status"
exit "$status"
