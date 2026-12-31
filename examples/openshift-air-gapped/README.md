# Baz on air-gapped OpenShift

Installs the `baz-self-hosted` chart on OpenShift without internet access or cloud credentials.
Written for chart **0.30.0**, tested on OpenShift **4.16.27** with PostgreSQL 16.

| File | Use |
| --- | --- |
| `values.example.yaml` | your settings, copy it to `values.yaml` |
| `setup-database.sh` | sets up the database for Baz, just run it |

Baz sends you privately: the registry address, the image list for your version, login settings and the GitLab setup steps.
Generate encryption keys and webhook secrets yourself, and do not send them to us.

## Prerequisites

- arm64 worker nodes. Baz runs under the default `restricted-v2` SCC, no extra SCC is needed.
- A `ReadWriteOnce` StorageClass for the git disk and a `ReadWriteMany` one for shared files.
- PostgreSQL 16 with `max_connections` of at least 300. A stock image is enough, no extensions are needed.
- A GitLab server and model endpoints the cluster can reach, and internal package mirrors for the Fixer.
- An image registry the cluster can reach. Add its login to the cluster-wide pull secret.
- Cluster admin rights for the install.

## 1. Copy the images and the chart

Do this on a machine that reaches both registries. Baz allows your AWS account to pull. Your role also needs
`ecr:GetAuthorizationToken` on `*`, and `ecr:BatchGetImage`, `ecr:GetDownloadUrlForLayer`,
`ecr:BatchCheckLayerAvailability` and `ecr:ListImages` on the Baz repositories.

- Copy every image on the list, for example with `skopeo copy --all`. Keep the tags, they match the chart version.
- Copy `registry.k8s.io/agent-sandbox/agent-sandbox-controller:v0.5.4`. `docker.io/library/busybox` is needed only for
  `helm test`.
- Download the sandbox controller manifest and the chart:

```sh
curl -LO https://github.com/kubernetes-sigs/agent-sandbox/releases/download/v0.5.4/sandbox-with-extensions.yaml
helm pull oci://<baz registry>/baz-self-hosted --version 0.30.0
```

The OpenShift built-in registry allows only `<project>/<image>`. If you use it, push the Fixer images to a project of
their own, `<registry>/baz-fixer/node22`, and set `fixer-sandbox.image.repository` to `<registry>/baz-fixer`.

## 2. Prepare the cluster

Change the image in `sandbox-with-extensions.yaml` to your registry, then:

```sh
oc apply --server-side -f sandbox-with-extensions.yaml
oc new-project baz
oc create namespace agent-sandbox
oc label node <node> baz_node_group=ephemeral
```

## 3. Set up the database

Run this once, from a machine with `psql` and `oc` that reaches both the database and the cluster:

```sh
PGHOST=<database host> PGUSER=<admin user> ./setup-database.sh
```

It asks for the admin password and does the rest: checks the database, creates the users, databases and schemas for Baz with
random passwords, tests every login, and stores the connection strings in the Secret `baz-database`. There is nothing to edit,
and it is safe to run again. `./setup-database.sh --help` lists the settings.

Baz creates and updates its own tables on every install and upgrade, and never needs the admin password.

If the database uses a private CA, put it in a ConfigMap under `ca.pem` and set `baz-platform.postgres.caCertConfigMap` and
`bazai.bazai.postgres.caCertConfigMap` in `values.yaml`.

## 4. Install

Copy `values.example.yaml` to `values.yaml` outside git and fill in every `<...>`. Your file goes last so it wins. Helm
replaces lists instead of merging them, so if you set `frontend.extraEnv`, repeat the entry from `values-openshift.yaml`.

```sh
tar -xzOf baz-self-hosted-0.30.0.tgz baz-self-hosted/values-openshift.yaml > values-openshift.yaml
helm upgrade --install baz baz-self-hosted-0.30.0.tgz -n baz --timeout 20m -f values-openshift.yaml -f values.yaml
```

Check that every pod shows `restricted-v2`, and that the routes and volumes exist:

```sh
oc get pods -n baz -o custom-columns='POD:.metadata.name,PHASE:.status.phase,SCC:.metadata.annotations.openshift\.io/scc'
oc get routes,pvc -n baz
```

If the install stops early, look at `oc logs -n baz baz-platform-db-migrations` first. It runs before everything else.

## Connect your Prometheus

Needs chart **0.31.0** or newer. `bff` serves queue metrics at `/metrics` on its cluster Service, without a login. The path has
no Route, so it is not reachable from outside the cluster.

| Metric | Shows, per `queue` label |
| --- | --- |
| `baz_pgmq_queue_depth` | messages waiting |
| `baz_pgmq_inflight_messages` | messages being processed |
| `baz_pgmq_oldest_message_age_seconds` | age of the oldest waiting message |

Pick the setup you already have.

**OpenShift monitoring or your own Prometheus Operator:** apply the ServiceMonitor below.

- OpenShift monitoring reads it only if monitoring for user-defined projects is on (`enableUserWorkload: true` in the ConfigMap
  `cluster-monitoring-config`). Do not turn that on if you run your own Prometheus, OpenShift does not support both.
- Your own operator must watch the `baz` namespace. Add the labels its `serviceMonitorSelector` expects.

```sh
oc apply -f - <<'YAML'
apiVersion: monitoring.coreos.com/v1
kind: ServiceMonitor
metadata:
  name: baz
  namespace: baz
spec:
  selector:
    matchLabels:
      app.kubernetes.io/name: bff
  endpoints:
    - port: http
      path: /metrics
      interval: 30s
YAML
```

**Prometheus with a config file**, running in the same cluster: add this under `scrape_configs`:

```yaml
- job_name: baz
  static_configs:
    - targets: ["bff.baz.svc:8080"]
```

To check it, run `max by (queue) (baz_pgmq_queue_depth)`. Every `bff` pod reports the same queues, so use `max`, not `sum`.
A good first alert is a high `baz_pgmq_oldest_message_age_seconds`: work is arriving faster than Baz handles it, or it is stuck.

## Upgrade

1. Copy the new images and chart, and back up PostgreSQL. Migrations run before the new pods start.
2. Extract `values-openshift.yaml` from the new chart, then run the same `helm upgrade --install` command with your full
   `values.yaml`. Do not use `--reuse-values`, it hides new chart defaults.

`helm rollback` does not undo migrations. To go back past one, restore the database backup.

## Uninstall

```sh
helm uninstall baz -n baz
```

This deletes the git disk, which is only a cache. It leaves the Secrets `baz-platform`, `bff` and `bazai` with live
credentials, some service accounts, the shared volume `baz-object-store`, the database and your mirrored images.

To remove everything, run these in order. **This permanently deletes the stored files:**

```sh
oc delete sandboxclaims --all -n agent-sandbox
oc delete pvc baz-object-store -n baz
oc delete project baz
```

Remove the sandbox controller last, and only if nothing else uses it. Then drop the databases and revoke the GitLab
application and model keys.
