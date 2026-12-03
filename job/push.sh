#!/usr/bin/env bash
#
# Run in a container of the job image on the ephemeral publish VM
# (job/push-vm-startup.sh), after the VM has synced the bucket into SYNC_DIR:
# rebuild a sal project around that copy of the data product and `sal push` it
# to Artifact Registry as an OCI artifact, so that `oras pull` or `sal pull`
# can fetch it.
#
# Environment:
#   TARGET       where to push, without a tag: REGION-docker.pkg.dev/PROJECT/REPO/NAME (required)
#   REPO_URL     git remote sal derives the base IRI from
#   SYNC_DIR     the synced bucket, i.e. the .sal/data layout (default /work/sync)
#   WORK_DIR     where the project is assembled (default /work/project); on the same
#                filesystem as SYNC_DIR, so that moving the data in is instant
set -euo pipefail

log() { printf '==> %s\n' "$*" >&2; }

: "${TARGET:?TARGET must be set, e.g. us-central1-docker.pkg.dev/PROJECT/REPO/NAME}"
REPO_URL="${REPO_URL:-https://github.com/cgs-earth/geoconnex-salproject.git}"
SYNC_DIR="${SYNC_DIR:-/work/sync}"
WORK_DIR="${WORK_DIR:-/work/project}"
export HOME="${HOME:-/root}"

[ -d "$SYNC_DIR" ] && [ -n "$(ls -A "$SYNC_DIR")" ] || { log "$SYNC_DIR is empty: nothing to push"; exit 1; }

log "creating the sal project in $WORK_DIR"
rm -rf "$WORK_DIR"
mkdir -p "$WORK_DIR"
cp -R /app/project/. "$WORK_DIR/"
cd "$WORK_DIR"

git init -q -b main
git remote add origin "$REPO_URL"
git config user.email "geoconnex-sal-job@cgs-earth.org"
git config user.name "geoconnex sal job"
/app/sal init --no-skills --no-vocabularies --description "A representation of the Geoconnex graph as a SAL project"

# Replace what init created with the built data product.
rm -rf .sal/data
mv "$SYNC_DIR" .sal/data

# The build's pins were uploaded beside the data; put them where sal looks.
if [ -f .sal/data/config.jsonld ]; then
	cp .sal/data/config.jsonld .sal/config.jsonld
else
	log "warning: no config.jsonld in the bucket; the artifact carries no vocabulary pins"
fi
git add -A
git commit -qm "Geoconnex SAL project"

# Artifact Registry accepts an OAuth access token as the password of the user
# oauth2accesstoken. Fetched now, right before the push; it lasts about an hour.
token="$(curl -fsS -H 'Metadata-Flavor: Google' \
	http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token | jq -r .access_token)"

log "sal push $TARGET ($(du -sh .sal/data | cut -f1))"
/app/sal push "$TARGET" --username oauth2accesstoken --password "$token"
log "done"
