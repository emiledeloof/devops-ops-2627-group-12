# Kubernetes

Cluster configuration kept in this repository.

| File | Contents |
| --- | --- |
| `argocd-ingress.yaml` | makes the Argo CD web UI reachable over **plain HTTP** through Traefik: Argo CD's `server.insecure` setting, an **Ingress** and a **Middleware** |
| `traefik-config.yaml` | a k3s `HelmChartConfig` for the bundled Traefik: `allowEmptyServices`, needed by the Rise maintenance page, JSON access logs and Prometheus metrics |
| `monitoring.yaml` | Argo CD Application `monitoring`: kube-prometheus-stack (Prometheus, Alertmanager, Grafana, kube-state-metrics), alert rules and the Discord receiver. See [Monitoring](#monitoring) |
| `loki.yaml` | Argo CD Application `loki`: Loki in single-binary mode, stores the logs. See [Logs](#logs-loki) |
| `blackbox.yaml` | Argo CD Application `blackbox`: blackbox-exporter, checks the public Rise URLs over HTTP. See [User-facing alerts](#user-facing-alerts) |
| `tempo.yaml` | Argo CD Application `tempo`: Tempo in single-binary mode, stores the traces. See [Traces](#traces-tempo) |
| `alloy.yaml` | Argo CD Application `alloy`: Grafana Alloy on every node, sends the logs of the cluster's pods to Loki and receives OTLP. See [Cluster logs](#cluster-logs-alloy) and [OpenTelemetry](#opentelemetry-otlp-alloy) |
| `argocd-notifications.yaml` | Argo CD notifications to Discord (`argocd-notifications-cm`): sync succeeded, sync failed and health degraded. See [Argo CD notifications](#argo-cd-notifications) |
| `rise-applications.yaml` | Argo CD ApplicationSet `rise`: generates the Applications `rise-staging` and `rise-production` for the Rise app repo. See [Rise Applications](#rise-applications) |
| `uptime-kuma-ingress.yaml` | public Uptime Kuma status page on `status.bnb1-gent01.vichogent.be`; Uptime Kuma itself runs on the build server. See [Status page](#status-page-uptime-kuma) |
| `dashboards/*.json` | Grafana dashboards, loaded by Ansible as ConfigMaps (not manifests) |

They expect:

- **Traefik** as ingress controller, as bundled with k3s. The `traefik.io/v1alpha1` Middleware
  CRD comes with it.
- **Argo CD** installed in `argocd` from the standard `install.yaml` (Ansible role `argocd`,
  version `argocd_version`), with its Service `argocd-server` that has a port named `http`.

## HTTP only

HTTPS is handled by the external reverse proxy, which we don't manage. It terminates TLS and
forwards every request to the cluster over HTTP on port 80:

```
browser ──https──▶ reverse proxy ──http──▶ node :80 ──▶ Traefik (entrypoint web)
                                                         └─ router from argocd-server-ingress
                                                              └─ middleware argocd-forwarded-https
                                                                   (adds X-Forwarded-Proto: https)
                                                                   └─ http ──▶ argocd-server :http
```

So nothing in the cluster serves TLS or redirects to HTTPS. A redirect would loop: the proxy
always arrives over HTTP, gets sent to `https://`, and comes back over HTTP again.

## Applying

The Ansible role `k8s_manifests` (play "Apply cluster manifests from kubernetes/", tag `k8s`,
host `k3s-control`) applies every `kubernetes/*.yaml` with `kubectl apply`. The ops pipeline runs
the playbook on every push to `main`, so a merged change reaches the cluster automatically. By
hand:

```bash
ansible-playbook -i ansible/inventory.yaml ansible/playbook.yaml --tags k8s
```

Before applying the manifests, the role also creates what can't be in git:

| Object | Namespace | From |
| --- | --- | --- |
| Secret `grafana-admin` | `monitoring` | `grafana_admin_password` from `host_vars/ansible.yaml` (user `admin`) |
| Secret `grafana-github` (keys `GF_AUTH_GITHUB_CLIENT_ID`, `GF_AUTH_GITHUB_CLIENT_SECRET`) | `monitoring` | vault variables `vault_grafana_github_client_id` and `vault_grafana_github_client_secret` (GitHub OAuth App) |
| Secret `alertmanager-discord` (key `webhook-url`) | `monitoring` | vault variable `alertmanager_discord_webhook_url` |
| Secret `argocd-notifications-secret` (key `discord-webhook-url`) | `argocd` | `argocd_discord_webhook_url` (role defaults; same webhook as Alertmanager) |
| ConfigMaps `rise-application-logs`, `cluster-logs`, `db-server`, `node-memory`, `rise-http`, `rise-app` (label `grafana_dashboard: "1"`) | `monitoring` | `kubernetes/dashboards/*.json`, ConfigMap name = file name |

It's safe to re-apply; unchanged objects are left as they are. Objects **removed** from a file
are not deleted from the cluster: delete them with `kubectl delete`.

`monitoring.yaml`, `loki.yaml` and `tempo.yaml` only create Argo CD Applications; Argo CD then installs the Helm
charts and keeps them in sync (`selfHeal`, `prune`). Change the values in the file, not in the
cluster.

argocd-server reads `server.insecure` only at startup. The role restarts it when
`argocd-cmd-params-cm` changes; by hand:

```bash
kubectl -n argocd rollout restart deploy argocd-server
```

Check the result:

```bash
kubectl get ingress,middleware -n argocd
kubectl -n argocd get cm argocd-cmd-params-cm -o jsonpath='{.data.server\.insecure}'   # true
curl -sI -H 'Host: argo.bnb1-gent01.vichogent.be' http://<node ip>/                   # 200 from Argo CD, no redirect
```

## `argocd-ingress.yaml`

### ConfigMap `argocd-cmd-params-cm`

| Key | Value | Meaning |
| --- | --- | --- |
| `server.insecure` | `"true"` | argocd-server serves plain HTTP instead of redirecting to HTTPS |

The ConfigMap is created (empty) by Argo CD's `install.yaml`. `kubectl apply` only manages the
keys in this file and leaves other keys alone.

### Ingress `argocd-server-ingress`

| Field | Value | Meaning |
| --- | --- | --- |
| `router.entrypoints` | `web` | the router only listens on Traefik's HTTP entrypoint (port 80) |
| `router.tls` | not set | the router serves plain HTTP |
| `router.middlewares` | `argocd-forwarded-https@kubernetescrd` | requests pass through the Middleware below (format `<namespace>-<name>@kubernetescrd`) |
| `host` | `argo.bnb1-gent01.vichogent.be` | only requests for this hostname reach Argo CD |
| `path` / `pathType` | `/` / `Prefix` | every path goes to Argo CD (UI, API, `/auth/callback`) |
| backend | `argocd-server`, port `http` | Traefik connects to Argo CD over HTTP inside the cluster |

Requests for any other host, or for a bare node IP, match no router and get Traefik's
`404 page not found`. The reverse proxy has to forward the `argo` hostname to the nodes.

A wrong middleware reference makes Traefik skip the whole router, so the UI is unreachable.
Traefik logs it: `kubectl logs -n kube-system deploy/traefik | grep -i middleware`.

### Middleware `forwarded-https`

| Setting | Meaning |
| --- | --- |
| `customRequestHeaders.X-Forwarded-Proto: "https"` | tells Argo CD the visitor used HTTPS at the reverse proxy, so the links, redirects and secure cookies it builds use `https://` |

The reverse proxy probably sends this header itself, but Traefik doesn't trust forwarded
headers from outside by default and replaces it with `http`. The alternative is trusting the
proxy's IP in Traefik (`ports.web.forwardedHeaders.trustedIPs` in `traefik-config.yaml`); then
this Middleware isn't needed.

## `traefik-config.yaml`

k3s installs Traefik with its own Helm chart; a `HelmChartConfig` named `traefik` in
`kube-system` overrides its values, and k3s re-deploys Traefik when it changes.

| Value | Meaning |
| --- | --- |
| `providers.kubernetesIngress.allowEmptyServices: true` | an Ingress whose Service has no ready pods keeps its router and gets a 503, instead of being dropped (404) |
| `providers.kubernetesCRD.allowEmptyServices: true` | the same for Traefik's own CRDs |
| `logs.access.enabled: true`, `logs.access.format: json` | one JSON line per request on stdout; Alloy sends it to Loki (dashboard "Cluster logs") |
| `metrics.prometheus.entryPoint: metrics` | the chart default, made explicit: scraped by the PodMonitor `traefik` (see [User-facing alerts](#user-facing-alerts)) |

The Rise app repo (`.config/base/maintenance`) needs this: its errors middleware turns that 503
into the maintenance page. Without it, an Ingress with no ready pods loses its router and
visitors get Traefik's bare 404.

## Rise Applications

`rise-applications.yaml` is an **ApplicationSet**: a template plus a list generator. Argo CD's
ApplicationSet controller (part of the standard install) creates one Application per list entry
and keeps it equal to the template.

| Application | Branch | Path in the Rise repo | Namespace |
| --- | --- | --- | --- |
| `rise-staging` | `main` | `.config/overlays/staging` | `staging` |
| `rise-production` | `release` | `.config/overlays/production` | `production` |

The repo is private and registered in Argo CD by its SSH URL (repository secret
`repo-1608328438`); Argo CD matches credentials by exact URL, so keep `repoURL` on the SSH form.

| Setting | Meaning |
| --- | --- |
| `syncPolicy.automated` (`prune`, `selfHeal`), `CreateNamespace=true` | same as before: git is the truth, removed resources are deleted, the namespace is created |
| `ignoreApplicationDifferences` on `selfHeal` | the controller doesn't reset `selfHeal` on a generated Application, so the Rise repo's emergency maintenance procedure (`.config/base/maintenance/README.md`) can turn it off for one environment. **Turn it back on afterwards**: nothing else will |
| `preserveResourcesOnDeletion: true` | deleting the ApplicationSet (or removing a list entry) deletes the Application but leaves the pods, services and ingress running |

Every other field is owned by the ApplicationSet: an edit to `rise-staging` or `rise-production`
in the UI or with `kubectl` is undone. Change this file instead.

To add an environment, add a list entry (`env` = overlay folder = namespace) and follow
"Adding an environment" in the Rise repo's `.config/overlays/README.md`.

Check:

```bash
kubectl -n argocd get applicationset rise -o jsonpath='{.status.conditions}'
kubectl -n argocd get applications -o custom-columns='NAME:.metadata.name,OWNER:.metadata.ownerReferences[0].name'   # rise-* owned by rise
```

## Monitoring

`monitoring.yaml` installs the Helm chart
[kube-prometheus-stack](https://github.com/prometheus-community/helm-charts/tree/main/charts/kube-prometheus-stack)
as release `monitoring` in namespace `monitoring`. The chart versions of every Application are in
their `targetRevision`; Renovate opens a PR for new ones (major versions get the label `breaking`).

```
node_exporter (k3s nodes: chart; db: Ansible) ─┐
postgres_exporter (db VM, Ansible) ──────┤
kubelet / cAdvisor, API server ──────┼─▶ Prometheus ──▶ alert rules ──▶ Alertmanager ──▶ Discord
kube-state-metrics, CoreDNS ─────────┘        │
                                              └──────────▶ Grafana ◀── Loki ◀── Rise (Serilog)
```

| Component | Notes |
| --- | --- |
| Prometheus | 10 days retention, 10Gi volume. Every series gets `cluster="rise"` (default scrape class); the dotdc dashboards filter on it. The remote write receiver is on (`/api/v1/write`) for the OTLP metrics from Alloy |
| node_exporter | the chart's DaemonSet on every k3s node (hostNetwork, `:9100`), job `node-exporter`, labels `instance` and `node` set to the node name. The native package is purged from the k3s nodes by the Ansible role `node_exporter` (`node_exporter_state: absent`), as both bind the same port. The `db` VM is no k3s node: it keeps the native exporter (Ansible) as a static target (`10.11.2.113:9100`, scrape job `node-exporter-db` relabelled to job `node-exporter`, label `node="db"`), so the node alerts cover it too. UFW opens 9100 to the k3s nodes. The chart's exporter has no systemd collector, so `NodeSystemdServiceFailed` only covers `db` |
| postgres_exporter | on the `db` VM (Ansible role `postgres_exporter`, tag `monitoring`), port `9187`, open only to the k3s nodes. Logs in over the local socket as role `prometheus` (peer auth, member of `pg_monitor`), so no password. Scraped as job `postgres` with a static target (`additionalScrapeConfigs`, label `node="db"`): change the IP there if `db` moves |
| kube-state-metrics | deployed by the chart; source of the `kube_deployment_*` metrics used by the Rise alerts |
| Dropped metrics | k3s runs the control plane in one process, so the kubelet's `/metrics` also returned every `apiserver_*`, `etcd_*`, `scheduler_*` and `workqueue_*` series already scraped by job `apiserver` (and dashboards without a `job` filter counted them twice). Those are dropped from job `kubelet`, and the unused `_bucket` histograms from job `apiserver` (except `apiserver_client_certificate_expiration_seconds_bucket`, used by an alert). The chart's API server SLO/burn-rate rules are off, as they need those histograms. Before this, Prometheus held ~149k series, 70k from `kubelet` and 50k from `apiserver` |
| Not scraped | kube-controller-manager, kube-scheduler, etcd, kube-proxy: embedded in k3s and not exposed separately. Their rules are off too, so they don't alert |
| Alertmanager | config from the `AlertmanagerConfig` named `discord` (see [Alerting](#alerting)) |
| Grafana | admin user from secret `grafana-admin`, 1Gi volume, data sources Prometheus (from the chart), Loki and Tempo |

### Access

| Where | URL |
| --- | --- |
| Private network | `http://10.11.3.71:3001` (Service type LoadBalancer on port 3001; UFW opens 3001 only on the control plane, from `10.11.0.0/16`) |
| Through the reverse proxy | `https://monitoring.bnb1-gent01.vichogent.be` (Ingress on Traefik's `web` entrypoint; `grafana.ini.server.root_url` is set to this URL) |

### Dashboards

| Folder | Dashboards | Source |
| --- | --- | --- |
| Kubernetes | Global, Namespaces, Nodes, Pods, API server, CoreDNS | [dotdc/grafana-dashboards-kubernetes](https://github.com/dotdc/grafana-dashboards-kubernetes), downloaded at Grafana start (`master` branch, not pinned) |
| General | Application logs | `kubernetes/dashboards/rise-application-logs.json`, loaded through the dashboard sidecar |
| General | Cluster logs | `kubernetes/dashboards/cluster-logs.json`, loaded through the dashboard sidecar |
| General | Database server (db) | `kubernetes/dashboards/db-server.json`, loaded through the dashboard sidecar: host (CPU, load, memory, disks, network, services, last backup) and PostgreSQL (connections, transactions, rows, cache hit ratio, size, locks, deadlocks, temp files, longest transaction), with a database filter |
| General | Node memory | `kubernetes/dashboards/node-memory.json`, loaded through the dashboard sidecar: per node memory available, PSI (some/full), major page faults, swap, OOM kills, and memory requests/limits vs allocatable (overcommit), with a node filter |
| General | Rise HTTP | `kubernetes/dashboards/rise-http.json`, loaded through the dashboard sidecar: public URL status and uptime, requests by status code, 5xx share and p50/p95/p99 response time (Traefik), blackbox check duration per phase and TLS certificate expiry, with an environment filter. See [User-facing alerts](#user-facing-alerts) |
| General | Rise application | `kubernetes/dashboards/rise-app.json`, loaded through the dashboard sidecar: inside the app, from its OpenTelemetry metrics and traces. API requests, status codes and p95 per route (plus a per-route table for the time range), PostgreSQL query time, queries/s and connection pool (Npgsql), outgoing calls per host, .NET runtime per pod (CPU, memory, GC, thread pool, exceptions, lock contention) and tables of slow requests, slow SQL queries and failed traces from Tempo, with environment and pod filters. See [Rise application dashboard](#rise-application-dashboard) |

The chart's own ~20 dashboards are off (`defaultDashboardsEnabled: false`).

### Alerting

Alert rules are evaluated by Prometheus and sent by Alertmanager to Discord.

Besides the chart's default rules (pods crash-looping or not ready, deployments short of
replicas, nodes not ready, kubelet/API server down, targets down, PVCs filling up,
`NodeSystemdServiceFailed`, …; `KubeMemoryOvercommit` is off, see the Node memory dashboard instead), `monitoring.yaml` adds:

| Alert | Fires when | Severity |
| --- | --- | --- |
| `RiseDown` | `rise-server` has 0 available pods for 2 min while it should have more (planned maintenance with `replicas: 0` stays quiet) | critical |
| `RiseDegraded` | fewer available pods than desired for 10 min | warning |
| `RiseMaintenancePageDown` | `rise-maintenance` has no available pods for 5 min | warning |
| `ContainerRestarted` | a container restarted in the last 5 min; the message gives the reason (`OOMKilled`, `Error`, …). Deleted or rolled-out pods don't count | warning |
| `PodEvicted` | a pod was evicted (e.g. node memory or disk pressure); fires until the evicted pod object is cleaned up | warning |
| `NodeExporterDown` | a node_exporter is unreachable for 5 min | critical |
| `NodeDiskFull` | < 5% free (above 95% used) for 5 min | critical |
| `NodeMemoryLow` | < 10% memory available for 10 min | warning |
| `NodeCPUHigh` | CPU > 90% for 15 min | warning |
| `PostgresExporterDown` | postgres_exporter unreachable for 5 min | critical |
| `PostgresDown` | the exporter can't connect to PostgreSQL for 2 min | critical |
| `PostgresTooManyConnections` | > 80% of `max_connections` in use for 5 min | warning |
| `PostgresDeadlocks` | a deadlock in the last 10 min | warning |
| `RiseHighErrorRate` | > 5% of requests get a 5xx for 5 min (needs > 0.05 req/s) | warning |
| `RiseSlowResponses` | p95 response time > 2 s for 10 min (needs > 0.05 req/s) | warning |
| `RiseUnreachable` | the public URL fails its blackbox check for 3 min | critical |
| `BlackboxProbeNotRunning` | the blackbox probes aren't scraped for 10 min, so `RiseUnreachable` can't fire | warning |

Routing (`AlertmanagerConfig` `discord`):

- grouped by `alertname` and `namespace`, first message after 30 s, repeated every 12 h while
  firing, plus a message when resolved;
- `Watchdog`, `InfoInhibitor` and `severity="info"` go nowhere;
- a firing `critical` alert suppresses the `warning` of the same alert in the same namespace.

The webhook URL is never in git: the Discord receiver reads key `webhook-url` from the Secret
`alertmanager-discord`, which Ansible creates from the vault. To change the URL, edit
`alertmanager_discord_webhook_url` with `ansible-vault edit ansible/group_vars/all/vault.yaml`
and run the playbook.

Test the whole chain by scaling staging to 0 for ~3 minutes: `RiseDown` posts to Discord, and
posts again when it's resolved.

### User-facing alerts

The rules above mostly look at pods, nodes and the database. Group `rise-http` checks what a
visitor gets, per namespace:

- **Traefik metrics.** The PodMonitor `traefik` (in `monitoring.yaml`) scrapes the
  `metrics` port of k3s' Traefik. The recording rules `namespace:rise_http_requests:rate5m`,
  `namespace:rise_http_errors:rate5m` and `namespace:rise_http_request_duration_seconds:p95`
  are built from `traefik_service_*` (Traefik names the backend
  `<namespace>-rise-server-service-<port>@kubernetes`). The dashboard **Rise HTTP** shows them.
- **Blackbox probes.** The Probes `rise-production` and `rise-staging` have blackbox-exporter
  fetch `https://bnb1-gent01.vichogent.be/` and `https://staging.bnb1-gent01.vichogent.be/`
  every 30 s and expect a 2xx. They go through DNS and the external proxy, so they also
  catch problems outside the cluster. A 503 maintenance page counts as down.

Like `RiseDown`, all of them stay quiet while `rise-server` is scaled to 0 (planned
maintenance). The traffic minimum keeps a single error on a quiet site from triggering an alert.

Check:

```bash
kubectl -n monitoring port-forward svc/monitoring-kube-prometheus-prometheus 9090
# http://localhost:9090/targets: podMonitor/monitoring/traefik and probe/monitoring/rise-* are UP
# query: probe_success, namespace:rise_http_requests:rate5m
```

## Argo CD notifications

`argocd-notifications.yaml` configures the Argo CD notifications controller (part of the
standard install) to post to Discord through a generic webhook. The Applications `rise-staging`
and `rise-production` subscribe through annotations in the ApplicationSet template:

| Trigger | When | Message |
| --- | --- | --- |
| `on-sync-succeeded` | a sync finished; once per revision, so selfHeal re-syncs stay quiet | green "✅ rise-&lt;env&gt; deployed", with the image tag, namespace and short commit |
| `on-sync-failed` | a sync ended in `Error` or `Failed`; once per revision | red, with Argo CD's error message and every failed resource or hook (e.g. `Job/rise-smoke-test: …`) |
| `on-health-degraded` | health became `Degraded` | orange, with the health message |

For the Rise Applications a sync only succeeds after the PostSync hook `rise-smoke-test`
(app repo, `.config/base/smoke-test-job.yaml`) passed. Argo CD starts it once every resource
is Healthy, so the green message means migrated (`rise-migrate`), rolled out and answering on `/` and
`/api/rooms`. A failing smoke test or migration shows up in the red message under **Failed**. The
image tag is the `emiledeloofhg/devops` entry of the Application's image summary; for an Application
without that image the message falls back to "Synced, all resources healthy."

The URL is read from key `discord-webhook-url` of the Secret `argocd-notifications-secret`.
By default Ansible fills it with `alertmanager_discord_webhook_url`; to use another channel, set
`argocd_discord_webhook_url` in the vault. To subscribe another Application, add e.g.
`notifications.argoproj.io/subscribe.on-sync-failed.discord: ""` to its annotations.

## Storage

Volumes use k3s' `local-path` storage: a folder on one node under
`/var/lib/rancher/k3s/storage`. On the nodes in the inventory group `k3s_storage` (dpo-18 =
`ansible`, dpo-54 = `k3s-control`) the Ansible role `k3s_storage` bind-mounts
`/home/vicuser/k3s-storage` (on the 50GB data disk) at that path and labels the node
`rise/storage=data`. Loki and Tempo have `nodeSelector: rise/storage: data`, so their volumes are
always created on the data disk. The other nodes, dpo-53 (`k3s-node-1`) and `web`, aren't in the group
and run none of them.

Prometheus and Grafana run only on the nodes in the inventory group `k3s_monitoring` (now
`k3s-control`, the control plane): the role labels those nodes `rise/monitoring=true`, removes the
label from the other `k3s_storage` nodes, and both have `nodeSelector: rise/monitoring: "true"`.
They used to run on the build server, but with the Ansible runner, Loki, Tempo and Uptime Kuma its
3.8 GiB ran out and the node froze; the control plane has ~14 GiB, also enough for the CI runners. A `k3s_monitoring` node must
also be in `k3s_storage`, or their volumes don't land on the data disk.

Moving them to another node: change the group, run Ansible (tag `storage`), then recreate
their volumes as below, because a local-path volume can't follow its pod. You lose the
Prometheus history and Grafana's users/preferences; the dashboards come back from ConfigMaps.

```bash
kubectl -n monitoring get pvc                                   # find both claim names
kubectl -n monitoring delete pvc --wait=false <prometheus-…-db-…-0> <monitoring-grafana>  # stays Terminating until its pod is gone
kubectl -n monitoring delete pod -l app.kubernetes.io/name=prometheus
kubectl -n monitoring delete pod -l app.kubernetes.io/name=grafana
kubectl -n monitoring get pods -o wide                          # both on the new node
```

A volume stays on the node it was created on; its pod can only run there. To see where they
are:

```bash
kubectl get pv -o custom-columns='CLAIM:.spec.claimRef.name,NODE:.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0].values[0],PATH:.spec.local.path,SIZE:.spec.capacity.storage'
```

### Resources

The build server (dpo-18, `ansible`) runs Prometheus, Grafana and Loki next to its own VM
services and has no swap, so these pods have memory limits. Without them they could starve the
node:

| Pod | Requests | Memory limit |
| --- | --- | --- |
| Prometheus | 100m CPU, 512Mi | 1Gi (room for the WAL replay at startup) |
| Grafana | 50m CPU, 384Mi | 768Mi |
| Grafana sidecars (dashboards, data sources) | 10m CPU, 96Mi | 192Mi |
| Loki | 50m CPU, 128Mi | 512Mi |
| Loki rules sidecar | 5m CPU, 96Mi | 192Mi |
| Tempo | 20m CPU, 128Mi | 512Mi (~25Mi idle, measured locally; recheck once traces arrive) |
| Alloy (per node) | 20m CPU, 192Mi | 512Mi |
| blackbox-exporter | 10m CPU, 32Mi | 64Mi |

The requests are close to the measured usage. Above the limit a container is `OOMKilled`,
and `ContainerRestarted` reports it. Check the usage with `kubectl -n monitoring top pods`
before changing them.

## Logs (Loki)

`loki.yaml` installs the Helm chart `loki` as release `loki` in namespace
`monitoring`: one pod (single-binary mode), filesystem storage on a 10Gi volume, 7 days
retention, no gateway, caches, canary or MinIO. It receives pushes and queries on
`http://loki.monitoring:3100`.

The Rise app pushes its logs itself (Serilog sink `Serilog.Sinks.Grafana.Loki` in
`Program.cs`) when `Loki__Url` is set. Ansible sets it only in `rise-secrets` of the cluster
(`app_loki_url` in `group_vars/k3s_server`); on the prod VM's Docker deployment it stays empty,
which turns the sink off.

Every log line carries two labels: `app="rise"` and `env` = the ASP.NET environment
(`Production` for production, `Staging` for staging). Useful queries in **Explore → Loki**:

| What | LogQL |
| --- | --- |
| everything | `{app="rise"}` |
| one environment | `{app="rise", env="Staging"}` |
| API requests (one line per FastEndpoints call, from `GlobalResponseLogger`) | `{app="rise"} \|= "responded"` |
| failed requests | `{app="rise"} \|= "responded" \| json StatusCode="StatusCode" \| StatusCode >= 400` |

Only API calls produce `responded` lines; page loads, static files and health probes don't. With
no API traffic the request charts on the "Application logs" dashboard stay empty.

## Cluster logs (Alloy)

`alloy.yaml` installs the Helm chart `alloy` as release `alloy` in
namespace `monitoring`: a DaemonSet, so one pod per node. Each pod finds the pods on its own node
through the Kubernetes API, reads their log files under `/var/log/pods` (hostPath `/var/log`), parses
the CRI format and pushes the lines to `http://loki.monitoring:3100`.

```
pod stdout/stderr ──▶ /var/log/pods/<ns>_<pod>_<uid>/<container>/*.log ──▶ Alloy (same node) ──▶ Loki
```

Namespaces `staging` and `production` are collected too, so startup crashes, jobs and the maintenance
page are in Loki. Rise's own Serilog logs are therefore stored twice: filter with `source="cluster"` or `app="rise"`.

| Label | Value |
| --- | --- |
| `source` | always `cluster` (Rise's own logs don't have it) |
| `namespace`, `pod`, `container`, `node` | from Kubernetes |
| `workload` | pod label `app.kubernetes.io/name`, else `app`; missing when the pod has neither |

Useful queries:

| What | LogQL |
| --- | --- |
| Argo CD | `{source="cluster", namespace="argocd"}` |
| one Argo CD component | `{source="cluster", namespace="argocd", container="argocd-application-controller"}` |
| Traefik | `{source="cluster", namespace="kube-system", container="traefik"}` |
| Traefik requests that failed | `{source="cluster", container="traefik"} \| json \| DownstreamStatus >= 400` |
| the monitoring stack | `{source="cluster", namespace="monitoring"}` |

The dashboard **Cluster logs** has a namespace/pod picker and a search box, log volume per namespace,
error lines per pod, and a Traefik section (requests per status code and per host, failed requests).

Alloy's own metrics are scraped through a ServiceMonitor (`serviceMonitor.enabled`). Its UI is on
port 12345 of each pod: `kubectl -n monitoring port-forward ds/alloy 12345`.

All these logs share Loki's 10Gi volume and 7 days retention. Check the usage now and then:
`kubectl -n monitoring exec loki-0 -c loki -- df -h /var/loki`.

## OpenTelemetry (OTLP, Alloy)

The same Alloy pods are the cluster's OpenTelemetry collector. They receive OTLP on the Service
`alloy.monitoring`:

| Port | Protocol | Endpoint for an SDK (`OTEL_EXPORTER_OTLP_ENDPOINT`) |
| --- | --- | --- |
| 4317 | gRPC | `http://alloy.monitoring:4317` |
| 4318 | HTTP/protobuf | `http://alloy.monitoring:4318` |

```
app (OTLP) ──▶ Service alloy:4317/4318 ──▶ memory_limiter ──▶ k8sattributes ──▶ batch ─┬─ metrics ──▶ Prometheus (remote write)
                                                                                        ├─ logs ─────▶ Loki (/otlp)
                                                                                        └─ traces ───▶ Tempo (:4317)
```

| Step | What |
| --- | --- |
| `memory_limiter` | refuses data above 80% of Alloy's memory limit, so a burst can't get the pod `OOMKilled` (the sender retries) |
| `k8sattributes` | adds `k8s.namespace.name`, `k8s.pod.name`, `k8s.pod.uid` and `k8s.node.name`, found from the sender's pod IP. No deployment name: the chart's ClusterRole can't read ReplicaSets |
| metrics | converted to Prometheus series (`service.name` → `job`, `service.instance.id` → `instance`, other resource attributes in `target_info`) and remote-written with `cluster="rise"` |
| logs | sent to Loki's native OTLP endpoint; resource attributes such as `service.name` and `k8s.namespace.name` become labels (`service_name`, `k8s_namespace_name`), the rest structured metadata |
| traces | sent to Tempo over OTLP gRPC (`tempo.monitoring:4317`), see [Traces](#traces-tempo) |

The Service spreads the traffic over the Alloy pods of every node. Pod traffic between nodes is
already open in UFW (flannel VXLAN), so no firewall change is needed. Namespaces with a
default-deny NetworkPolicy need an egress rule to the `alloy` pods on 4317/4318; the Rise repo's
`rise-egress` has one.

Rise doesn't send OTLP yet: it still pushes its logs through Serilog (see [Logs](#logs-loki)).
When it does, turn one of the two off, or every log line is stored twice.

Check:

```bash
kubectl -n monitoring get svc alloy -o jsonpath='{.spec.ports[*].name}'     # … otlp-grpc otlp-http
kubectl -n monitoring port-forward ds/alloy 12345                           # UI: otelcol.* components healthy
# Explore → Prometheus: target_info; Explore → Loki: {service_name=~".+"}
```

## Rise application dashboard

Built on what Rise sends over OTLP (`Server/Telemetry/TelemetryExtensions.cs` in the app repo):
ASP.NET Core, HttpClient, .NET runtime and Npgsql metrics, and traces of `/api` requests.

- **Environment and pod filters.** Resource attributes (`k8s_namespace_name`, `k8s_pod_name`) are
  only on `target_info`, so every query joins them on:
  `… * on (job, instance) group_left (k8s_namespace_name, k8s_pod_name) target_info{…}`.
  `instance` is the SDK's `service.instance.id`, a new one per pod start.
- **`job="rise"` everywhere.** Alloy's own metrics use the same names (`http_server_request_duration_seconds`, job `alloy`).
- **5 min windows.** The SDK exports every 60 s; Grafana's `$__rate_interval` would hold a single sample and draw nothing.
- **API only where it says API.** Pages, Blazor files and the kubelet probes on `/` have no `http_route`; they're one line ("pages, files, probes") in **Requests by route**.
- **Not the same numbers as Rise HTTP.** That dashboard measures at Traefik (what the visitor gets, all paths); this one inside the app, so its response times leave out Traefik and the network.
- Outgoing calls leave out the app's own telemetry pushes (Alloy, Loki).

## Traces (Tempo)

`tempo.yaml` installs the Helm chart `tempo` from
[grafana-community](https://github.com/grafana-community/helm-charts) (the `grafana/tempo` chart
is deprecated and moved there) as release `tempo` in namespace `monitoring`: one pod
(single-binary mode), local storage on a 10Gi volume on the data disk, 7 days retention (as Loki).

Apps don't send to Tempo directly: they send OTLP to Alloy (see
[OpenTelemetry](#opentelemetry-otlp-alloy)), which forwards the traces to
`tempo.monitoring:4317`. Grafana queries it on `http://tempo.monitoring:3200`.

| Setting | Why |
| --- | --- |
| `nodeSelector: rise/storage: data`, `persistence.size: 10Gi` | WAL, live-store and blocks all live under `/var/tempo`, the volume, so on the 50GB data disk |
| `retention: 168h` | 7 days, like Loki; the backend worker deletes older blocks |
| `reportingEnabled: false` | no usage reports to Grafana Labs |
| receivers | the chart's defaults (OTLP and Jaeger); only Alloy's OTLP is used. The chart's templates break without the Jaeger block |

Grafana:

| Data source | Link |
| --- | --- |
| Tempo | **Logs for this span** opens Loki with the trace ID (`tracesToLogsV2`) |
| Loki | OTLP log lines with a `trace_id` get a **TraceID** link to Tempo (`derivedFields`). Serilog lines have no trace ID, so no link |

Useful TraceQL in **Explore → Tempo**:

| What | TraceQL |
| --- | --- |
| everything from Rise | `{ resource.service.name = "rise" }` |
| slow requests | `{ resource.service.name = "rise" && duration > 1s }` |
| slow SQL queries, with their SQL | `{ resource.service.name = "rise" && span.db.system.name = "postgresql" && duration > 100ms } \| select(span.db.query.text)` |
| failed spans | `{ status = error }` |
| one namespace | `{ resource.k8s.namespace.name = "staging" }` |

The metrics generator (span metrics, service graph) is off: it costs memory and needs traffic first.
Turn it on with `tempo.metricsGenerator` when the app sends traces.

Check:

```bash
kubectl -n monitoring get pods -l app.kubernetes.io/name=tempo -o wide     # on a rise/storage=data node
kubectl -n monitoring exec tempo-0 -- df -h /var/tempo
kubectl -n monitoring port-forward svc/tempo 3200
curl -s localhost:3200/ready                                               # ready
```

## Status page (Uptime Kuma)

Uptime Kuma runs **outside** the cluster, as a Docker container on the build server (Ansible
role `uptime_kuma`, port `3002`, opened in UFW to `10.11.0.0/16` and the VPN gateway). Its
monitors and the status page `rise` are set up in its own UI, not in git. The nightly restore
test in this repo (`.github/workflows/backup-test.yaml`) reports to one of its push monitors.

`uptime-kuma-ingress.yaml` publishes only the status page:

| Object | What |
| --- | --- |
| Service `uptime-kuma-status` + EndpointSlice | a selector-less Service pointing at `10.11.2.114:3002` (the build server) |
| Ingress `uptime-kuma-status` | host `status.bnb1-gent01.vichogent.be`, only the paths the status page needs: `/status/rise`, `/api/status-page`, `/assets`, `/upload`, `/icon.svg` |
| Ingress `uptime-kuma-status-root` + Middleware `status-root-redirect` | `/` redirects to `/status/rise` (priority 30) |
| everything else | no router, so Traefik answers 404 (dashboard, login, API stay unreachable) |

Check:

```bash
curl -sI https://status.bnb1-gent01.vichogent.be/              # 302 to /status/rise
curl -sI https://status.bnb1-gent01.vichogent.be/dashboard     # 404
```

If the build server's IP changes, update the EndpointSlice.

## Troubleshooting

| Symptom | Cause | Check |
| --- | --- | --- |
| Redirect loop (`ERR_TOO_MANY_REDIRECTS`) | argocd-server still redirects to HTTPS: `server.insecure` missing or argocd-server not restarted | `kubectl -n argocd get cm argocd-cmd-params-cm -o yaml`, then restart |
| 404 page not found from Traefik | no router matches: Ingress not applied, wrong hostname, or the proxy connects on 443 instead of 80 | `kubectl get ingress -A`, `curl -sI -H 'Host: argo.bnb1-gent01.vichogent.be' http://<node ip>/` |
| UI unreachable, Traefik logs "middleware does not exist" | wrong middleware reference or Middleware not applied | `kubectl get middleware -n argocd` |
| Login works but redirects go to `http://` | `X-Forwarded-Proto` doesn't reach Argo CD | `kubectl get middleware forwarded-https -n argocd` |
| 502 Bad Gateway / 503 Service Unavailable | `argocd-server` isn't running | `kubectl get pods -n argocd` |
| Argo CD sync of `monitoring` hangs on "waiting for healthy state of …" | a pod of the chart doesn't become ready; hooks only run after that | `kubectl -n monitoring get pods`, then `describe` / `logs` of the unready pod |
| Grafana dashboards empty, Explore has no Prometheus | Grafana updated its bundled plugins at startup and failed (read-only directory), leaving the data source without a plugin (`Could not find plugin definition`) | `preinstall_auto_update: false` must be in `grafana.ini`; `kubectl -n monitoring logs deploy/monitoring-grafana -c grafana \| grep -i plugin` |
| dotdc dashboards empty, `cluster` filter set to a value no current data has | the `cluster` label changed; old series still fill the filter | `count by (cluster) (up)` in Explore; every series should have `cluster="rise"` |
| No Alertmanager pod, operator logs `failed to initialize from secret` | invalid Alertmanager config (e.g. a field this version doesn't know) | `kubectl -n monitoring logs deploy/monitoring-kube-prometheus-operator \| grep -i error` |
| No Discord messages | secret `alertmanager-discord` missing or wrong URL | `kubectl -n monitoring get secret alertmanager-discord`, Alertmanager logs |
| No Argo CD messages in Discord | secret `argocd-notifications-secret` missing the key, Application not subscribed, or a template error | `kubectl -n argocd logs deploy/argocd-notifications-controller \| grep -i error` |
| `RiseUnreachable` fires but the site works in a browser | the cluster can't reach the public URL itself (DNS or hairpin through the proxy) | `kubectl -n monitoring port-forward svc/blackbox-exporter 9115`, then `http://localhost:9115/probe?module=http_2xx&target=https://bnb1-gent01.vichogent.be/&debug=true` |
| No `traefik_*` metrics | PodMonitor `traefik` finds no `metrics` port | `kubectl -n kube-system get pod -l app.kubernetes.io/name=traefik -o jsonpath='{.items[0].spec.containers[0].ports}'` |
| Rise times out on the database, Loki or Stripe; or Traefik gives 504 | a NetworkPolicy in `staging`/`production` blocks it (from `rise-dev-group-4/.config/base/networkpolicy.yaml`: default deny, then DNS, Traefik → 8080, and rise → db:5432, Loki:3100, Alloy OTLP:4317/4318, public :443/:587/:465) | `kubectl -n staging get networkpolicy`; test with the same rules as the app: `kubectl -n staging run np-test --rm -it --labels app=rise-migrate --image=nicolaka/netshoot -- nc -zv -w 5 10.11.2.113 5432`; if the db IP changed, update the `ipBlock` there |
| No logs in Loki | `Loki__Url` not in `rise-secrets` or pods not restarted, or Loki not running | `kubectl -n staging get secret rise-secrets -o jsonpath='{.data.Loki__Url}' \| base64 -d`, `kubectl -n monitoring get pods -l app.kubernetes.io/name=loki` |
| No PostgreSQL data, `up{job="postgres"}` is 0 | exporter not running or port 9187 blocked on `db` | on `db`: `systemctl status prometheus-postgres-exporter`, `curl -s localhost:9187/metrics \| grep pg_up`, `ufw status \| grep 9187` |
| `pg_up` is 0 | exporter runs but can't log in (role `prometheus` missing or peer auth not allowed in `pg_hba.conf`) | on `db`: `journalctl -u prometheus-postgres-exporter`, `sudo -u prometheus psql -h /run/postgresql -d postgres -c 'select 1'` |
| No logs from a namespace in Loki | Alloy pod not running on that node | `kubectl -n monitoring get pods -l app.kubernetes.io/name=alloy -o wide`, `kubectl -n monitoring logs ds/alloy -c alloy \| grep -i error` |
| Loki rejects pushes (`429`, `rate limit`) | more log volume than Loki's default ingestion limits | Alloy logs; raise `loki.limits_config.ingestion_rate_mb` in `loki.yaml` |
| OTLP sender times out on `alloy.monitoring:4317/4318` | NetworkPolicy in the sender's namespace blocks it, or the Alloy pods aren't running | `kubectl -n monitoring get pods -l app.kubernetes.io/name=alloy`; `kubectl -n <ns> get networkpolicy` |
| Traces missing in Tempo | Tempo not running, or Alloy can't reach it | `kubectl -n monitoring get pods -l app.kubernetes.io/name=tempo`; `kubectl -n monitoring logs ds/alloy -c alloy \| grep -i tempo` |
| OTLP metrics missing in Prometheus | remote write refused (receiver off) or failing | `kubectl -n monitoring logs ds/alloy -c alloy \| grep -i remote_write` |
| Status page gives 502 / 504 | Uptime Kuma container down, or port 3002 blocked on the build server | on `ansible`: `docker ps --filter name=uptime-kuma`, `ufw status \| grep 3002` |
| Grafana pod stuck in `Init:` | an init container doesn't finish (e.g. a dashboard download) | `kubectl -n monitoring get pod <pod> -o jsonpath='{.status.initContainerStatuses}'` |
