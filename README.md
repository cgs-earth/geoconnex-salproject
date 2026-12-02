# geoconnex-salproject

The [Geoconnex](https://geoconnex.us) graph as a [SAL](https://cgs-earth.github.io/sal/) data product. The
[`geoconnex-salmodule`](https://github.com/cgs-earth/geoconnex-salmodule) harvests every feature's JSON-LD from
the Geoconnex STAC catalog, `sal build` writes it to an Iceberg triples table in a Cloud Storage bucket, and a
Compute Engine VM serves it as a SPARQL endpoint.

- **Project:** [`data/geoconnex.ttl`](data/geoconnex.ttl) declares the harvester task. With no filters it
  harvests every sitemap.
- **Build:** an ephemeral Compute Engine VM runs `sal build` and `sal upload`, then resets the service VM so that it picks up the new data, and deletes itself.
  `sal build` runs the module in a container, so the job image starts its own Docker daemon.
- **Serve:** a persistent VM syncs the bucket onto its SSD when it boots and runs `sal serve` over that copy
  on port 80. Stop it when you don't need it; the copy stays on its disk.

## Deploy

Needs `gcloud` (logged in) and `terraform`. Set `project` in `terraform/terraform.tfvars`, then:

```sh
make registry    # Artifact Registry repository
make images      # build and push the job and service images
make infra       # bucket, build VM template, service accounts
make job-run     # build the graph and upload it
make apply       # create the service VM (it has nothing to serve until the bucket has data)
```

Every later `make job-run` rebuilds, uploads, and resets the service VM if it is running. Check it with:

```sh
curl -G "$(terraform -chdir=terraform output -raw sparql_endpoint)" \
  -H 'Accept: application/sparql-results+json' \
  --data-urlencode 'query=SELECT (COUNT(*) AS ?n) WHERE { ?s ?p ?o }'
```

## Configuration

In `terraform/terraform.tfvars`; every variable is in `terraform/variables.tf`.

- `include_sitemaps` / `exclude_sitemaps`: comma separated sitemap IDs, such as `ref:dams,ref:mainstems`.
  `terraform.tfvars` currently sets a small test subset; delete the line for the full build.
- `build_machine_type` / `build_disk_size_gb`: the build VM, which works on its disk.
- `serve_machine_type` / `serve_disk_size_gb`: the service VM and its SSD. `serve_source_ranges`: who may reach it.
- `with_ui`: the UI's SQL endpoint runs arbitrary DuckDB statements, so turn it off on a public service if
  that matters.

## Starting and stopping the service

```sh
make service-stop     # pay only for the disk and the static address
make service-start    # syncs the bucket, then serves at the service_url output
make service-status   # running or not, how far startup got, and whether it answers
make service-restart  # reboot, e.g. after changing its startup script
```

More detail is in [`terraform/README.md`](terraform/README.md).

## Local use

Needs [`sal`](https://github.com/cgs-earth/sal) and Docker.

```sh
make validate
git add -A && git commit
make build MESSAGE="Build"
make serve        # http://localhost:8080
```
