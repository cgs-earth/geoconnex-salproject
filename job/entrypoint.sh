#!/usr/bin/env bash
#
# Build entrypoint, run in a privileged container on the ephemeral build VM
# (job/build-vm-startup.sh): build the Geoconnex graph with sal and upload it.
#
#   1. start a Docker daemon (sal runs the geoconnex salmodule in a container)
#   2. create the sal project from the RDF baked into the image
#   3. sal build
#   4. sal upload to the bucket
#   5. reset the service VM if it is running, so that it syncs the new data
#      from the bucket when it boots again
#
# Environment:
#   BUCKET              where to upload, e.g. gs://my-bucket/ (required)
#   REPO_URL            git remote sal derives the base IRI from
#   BUILD_MESSAGE       the snapshot message
#   INCLUDE_SITEMAPS    comma separated sitemap_ids; harvest only these (for test runs)
#   EXCLUDE_SITEMAPS    comma separated sitemap_ids to skip
#   DOCKER_HOST         use this daemon instead of starting one (e.g. a remote host)
#   DOCKERD_ARGS        extra dockerd flags
#   SERVE_INSTANCE      projects/P/zones/Z/instances/N of the service VM to reset (optional)
#   WORK_DIR            where the project is built (default /work)
set -euo pipefail

log() { printf '==> %s\n' "$*" >&2; }

: "${BUCKET:?BUCKET must be set, e.g. gs://my-bucket/}"
REPO_URL="${REPO_URL:-https://github.com/cgs-earth/geoconnex-salproject.git}"
BUILD_MESSAGE="${BUILD_MESSAGE:-Build the Geoconnex graph}"
WORK_DIR="${WORK_DIR:-/work}"
export HOME="${HOME:-/root}"

log "capabilities this job holds: $(awk '/^CapBnd:/{print $2}' /proc/self/status)"

start_dockerd() {
	local args=("$@")
	log "starting dockerd ${args[*]}"
	dockerd "${args[@]}" ${DOCKERD_ARGS:-} >/var/log/dockerd.log 2>&1 &
	DOCKERD_PID=$!
	for _ in $(seq 1 60); do
		if docker info >/dev/null 2>&1; then
			log "dockerd is up"
			return 0
		fi
		kill -0 "$DOCKERD_PID" 2>/dev/null || break
		sleep 1
	done
	log "dockerd did not come up; its log:"
	tail -n 40 /var/log/dockerd.log >&2 || true
	kill "$DOCKERD_PID" 2>/dev/null || true
	wait "$DOCKERD_PID" 2>/dev/null || true
	return 1
}

if [ -n "${DOCKER_HOST:-}" ]; then
	log "using the Docker daemon at $DOCKER_HOST"
else
	# vfs because overlayfs on the job's in-memory filesystem is not reliable.
	if ! start_dockerd --storage-driver=vfs; then
		log "retrying without iptables or the default bridge"
		if ! start_dockerd --storage-driver=vfs --iptables=false --ip6tables=false --bridge=none; then
			log "no Docker daemon could be started in this environment."
			log "set DOCKER_HOST to a reachable daemon, or run this build in Cloud Build."
			exit 1
		fi
		log "warning: containers have no network in this mode, so the module cannot reach the Geoconnex catalog"
	fi
fi

# Which vocabulary publishers can this job reach? Only logged, never fatal.
for url in http://purl.org/dc/terms/ https://schema.org/ http://www.opengis.net/ont/geosparql https://w3id.org/sal/salmodule; do
	log "egress check $url: $(curl -sS -m 15 -o /dev/null -L -w '%{http_code} in %{time_total}s' "$url" 2>&1 | tail -1)"
done

log "creating the sal project in $WORK_DIR"
rm -rf "$WORK_DIR"
mkdir -p "$WORK_DIR"
cp -R /app/project/. "$WORK_DIR/"
cd "$WORK_DIR"

# Test and partial runs: add the filters to the task without editing the repo.
if [ -n "${INCLUDE_SITEMAPS:-}" ] || [ -n "${EXCLUDE_SITEMAPS:-}" ]; then
	{
		for kind in INCLUDE EXCLUDE; do
			var="${kind}_SITEMAPS"
			[ -n "${!var:-}" ] || continue
			prop="$(echo "$kind" | tr 'A-Z' 'a-z')Sitemaps"
			vals=""
			IFS=',' read -ra ids <<<"${!var}"
			for id in "${ids[@]}"; do vals+="${vals:+, }\"$id\""; done
			printf '<HarvestGeoconnex> geoconnex:%s %s .\n' "$prop" "$vals"
		done
	} >>data/geoconnex.ttl
fi

git init -q -b main
git remote add origin "$REPO_URL"
git config user.email "geoconnex-sal-job@cgs-earth.org"
git config user.name "geoconnex sal job"
/app/sal init --no-skills --no-vocabularies --description "A representation of the Geoconnex graph as a SAL project"
# The common vocabularies, stored in the image (see the Dockerfile), so the
# build pins what it uses without fetching it. Nothing is pinned yet.
mkdir -p .sal/data/blobs
cp -R /app/seed/. .sal/data/blobs/
git add -A
git commit -qm "Geoconnex SAL project"

log "sal build"
/app/sal build --message "$BUILD_MESSAGE" data/

# sal upload only adds and overwrites objects; it never removes any. Without
# this, files from earlier builds (old snapshots, data files of sitemaps that
# are no longer harvested) stay in the bucket and the service serves them. This
# runs after the build succeeds, so a failed harvest leaves the old data intact.
# The window where the bucket is empty is only the upload; the service VM keeps
# serving the copy it synced when it booted.
clear_bucket() {
	local path="${BUCKET#gs://}" bucket prefix token page url resp
	bucket="${path%%/*}"
	prefix=""
	[ "$path" = "$bucket" ] || prefix="${path#*/}"
	token="$(curl -fsS -H 'Metadata-Flavor: Google' \
		http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token | jq -r .access_token)"
	export TOKEN="$token" STORAGE_BUCKET="$bucket"
	page=""
	while :; do
		url="https://storage.googleapis.com/storage/v1/b/$bucket/o?maxResults=1000&fields=items(name),nextPageToken"
		[ -z "$prefix" ] || url+="&prefix=$(jq -rn --arg n "$prefix" '$n|@uri')"
		[ -z "$page" ] || url+="&pageToken=$page"
		resp="$(curl -fsS -H "Authorization: Bearer $TOKEN" "$url")"
		jq -r '.items[]?.name' <<<"$resp" | tr '\n' '\0' | xargs -0 -r -n1 -P 16 bash -c '
			curl -fsS --retry 5 -X DELETE -H "Authorization: Bearer $TOKEN" \
				"https://storage.googleapis.com/storage/v1/b/$STORAGE_BUCKET/o/$(jq -rn --arg n "$1" "\$n|@uri")"' _
		page="$(jq -r '.nextPageToken // empty' <<<"$resp")"
		[ -n "$page" ] || break
	done
}

log "clearing the previous data product from $BUCKET"
clear_bucket

log "sal upload to $BUCKET"
/app/sal upload --bucket "$BUCKET"

# The service VM serves the copy it synced when it booted, so resetting it is
# what makes it serve this build. A stopped VM is left alone: it syncs when it
# is next started. A failure here leaves the data uploaded, so it is a warning
# rather than a failed job.
if [ -n "${SERVE_INSTANCE:-}" ]; then
	api="https://compute.googleapis.com/compute/v1/$SERVE_INSTANCE"
	token="$(curl -fsS -H 'Metadata-Flavor: Google' \
		http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token | jq -r .access_token)"
	status="$(curl -fsS -H "Authorization: Bearer $token" "$api" | jq -r .status)" || status=""
	if [ "$status" = RUNNING ]; then
		log "resetting the service VM so that it syncs the new data"
		curl -fsS -X POST -H "Authorization: Bearer $token" "$api/reset" >/dev/null \
			|| log "warning: could not reset the service VM; run make service-restart to pick up the new data"
	else
		log "the service VM is ${status:-unreachable}, not running; it syncs the new data when it is next started"
	fi
fi
log "done"
