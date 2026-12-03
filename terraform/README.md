# Deploying geoconnex-salproject on Google Cloud

Started from `sal terraform`, then changed so the graph is built on Google Cloud. It creates:

- a Cloud Storage bucket holding the built data product (`sal upload` writes it);
- an Artifact Registry repository with two images, built from the `Dockerfile` in the project root;
- an **instance template** for an **ephemeral Compute Engine VM**. `make job-run` creates a VM from it;
  the VM runs `sal build` on `data/geoconnex.ttl`, which declares the `geoconnex-salmodule` harvester
  task, then `sal upload`s the result to the bucket, resets the service VM if it is running, and
  deletes itself. Compute Engine also deletes it after `build_timeout_seconds` whatever it is doing;
- a **service VM** (Container-Optimized OS, SSD boot disk, static address) that syncs the bucket onto
  its disk on every boot (`job/serve-vm-startup.sh`) and runs `sal serve` over that copy on port 80:
  `/sparql`, `/stac/catalog.json`, `/blobs`. A firewall rule opens port 80 to `serve_source_ranges`;
- a service account for each, with only the bucket access it needs.

## First deploy

The service VM has nothing to serve until the job has put something in the bucket, so it is applied last.

```sh
# set project in terraform.tfvars, then
make registry                                     # Artifact Registry repository
make images                                       # Cloud Build builds and pushes the two images
make infra                                        # bucket, job, service accounts (no service yet)
make job-run                                      # build the graph and upload it (hours)
make apply                                        # now create the service VM
```

For a quick end-to-end check first, set `include_sitemaps = "ref:dams"` in `terraform.tfvars`,
`terraform apply -var deploy_service=false`, and `make job-run`; clear it for the full build.

After that, every `make job-run` rebuilds, uploads, and resets the service VM onto the new data.

## Publishing the data product

`make publish` (or `make publish-wait`) creates an ephemeral VM from the `push` instance template. It
syncs the bucket onto its disk, runs `job/push.sh` in the job image to `sal push` the data product to
the `<name>-data` Artifact Registry repository, and deletes itself. The repository is public
(`data_product_public`), so anyone can pull it without credentials:

```sh
oras pull us-central1-docker.pkg.dev/<project>/geoconnex-salproject-data/geoconnex-salproject:latest
sal pull  us-central1-docker.pkg.dev/<project>/geoconnex-salproject-data/geoconnex-salproject:latest
```

`terraform output data_product_ref` prints the reference. Order: `make apply` (creates the repository
and template), `make images` (the job image must contain `push.sh`), then `make publish`. Run it after a
`make job-run` has finished. The image repository stays private. An organization policy restricting
public IAM members blocks the `allUsers` binding; set `data_product_public = false` then.

## Things to know

- **The build runs on a VM, not in Cloud Run.** Cloud Run's filesystem is in memory, so a build there
  needs the whole working copy of the table, Docker's images and DuckDB to fit in one memory limit
  (32Gi at most). The VM works on its boot disk (`build_disk_size_gb`, 500 by default, deleted with the
  VM), so only DuckDB needs memory (`build_machine_type`).
- **The VM runs the job image in a privileged container** with its own Docker daemon, because `sal build`
  runs a SAL module by building and running its container. The work directory and Docker's storage are
  on the VM's disk. The VM gets an ephemeral external IP so it can reach the Geoconnex catalog and the
  vocabulary publishers; `build_network` / `build_subnetwork` choose the network (the `default` network
  must exist, or name another).
- **Logs.** The container logs to Cloud Logging (`resource.type="gce_instance"`, label `instance_name`);
  `make job-run` prints a link. The VM is gone afterwards, so that is where to see whether a build
  succeeded.
- **Stale data.** `sal upload` never deletes objects, so the job empties the bucket after a successful
  build and before uploading, so that nothing from an earlier build is served.
- **Why a VM and not Cloud Run.** The data product (about 32 GB) is larger than Cloud Run's 32Gi memory
  limit, so it cannot be copied into an instance, and over a Cloud Storage FUSE mount every query pays
  round trips to the bucket. The VM keeps a copy on a Persistent Disk SSD, and memory DuckDB does not
  use becomes page cache over it.
- **Stopping and starting.** `make service-stop` keeps the disk, so `make service-start` only syncs what
  changed before serving; the first boot copies everything. A stopped VM costs its disk and the static
  address. A running VM costs the machine type around the clock.
- **New data.** A build resets the service VM if it is running; a stopped VM syncs when it is next
  started. During a build's upload the bucket is incomplete, so a VM started then syncs a partial
  table; `make service-restart` after the build fixes that.
- **Plain HTTP.** The service answers on port 80 at a static IP. For HTTPS, put an external HTTPS load
  balancer with a managed certificate in front, or run a reverse proxy such as Caddy on the VM with a
  domain name.
- **Startup script changes** (`job/serve-vm-startup.sh`, `with_ui`, the image) reach the VM at its next
  boot: `make service-restart`. A new serve image also needs `make images` first.
- `terraform.tfvars` sets `with_ui = true`, whose `/api/sql` runs arbitrary DuckDB statements on a
  public service. Remove it unless that is intended.

## Vocabularies

`sal build` validates against each vocabulary the project uses. `purl.org` (the `dcterms` vocabulary,
hosted by the Internet Archive) timed out from Cloud Run, so the job image is built with sal's seeded
vocabularies: at image build time (Cloud Build's network), `sal init` stores 16 common vocabularies
(schema.org, dcterms, geosparql, ...) in `/app/seed`, and the job copies them into `.sal/data/blobs`
before building. They are stored, not pinned; the build pins the ones the data actually uses, without
fetching them. A vocabulary outside that list is still fetched, with retries.

The build's `.sal/config.jsonld` (the pins) is uploaded beside the data, and the service reads it from
there to list the vocabularies in the UI. A bucket uploaded before that existed serves fine but lists
only the built-in vocabularies, and the service logs a warning, until the next `make job-run`.
Refreshing the vocabularies is just `make images`.
