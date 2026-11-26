# Running on the test environment in Virtualbox

## Setup

Since we are using Ansible to provision our VM's we must take a couple of steps to setup our local test environment.

1. 

Use the following command to test your playbooks on your local test environment instead of on production

```bash
ansible-playbook 
```
## Kubernetes and monitoring

| Role | Hosts | What it does |
| --- | --- | --- |
| `k3s` | `k3s_server`, then `k3s_agents` (tag `k3s`) | installs k3s `k3s_version` (server on dpo-54 `k3s-control`; agents `k3s-node-1` (dpo-53), `ansible` (dpo-18) and `web` join with the server's token); only (re)installs when the installed version differs; reserves memory for the system on every node (`k3s_system_reserved_memory`, `k3s_kube_reserved_memory`) and evicts pods below `k3s_eviction_hard_memory` available, through `/etc/rancher/k3s/config.yaml.d/50-memory.yaml` |
| `argocd` | `k3s_server` (tags `k3s`, `argocd`) | installs Argo CD from the upstream `install.yaml` of `argocd_version` (pinned in the role defaults) and registers `argocd_repositories`; only (re)installs when the version marker differs |
| `app` | `k3s-control` | writes the app env files `/opt/rise/.env` (production) and `/opt/rise/.env-test` (staging) from `group_vars/all/app.yaml` and the vault |
| `k8s_secret` | `k3s-control` | creates `rise-secrets` in `staging` and `production` from those env files and restarts `rise-server` when it changed |
| `k8s_manifests` | `k3s-control` (tag `k8s`) | creates the secrets `grafana-admin`, `alertmanager-discord` and `argocd-notifications-secret` and the dashboard ConfigMaps, then applies every `kubernetes/*.yaml` (see [kubernetes/README.md](../kubernetes/README.md)) |
| `k3s_storage` | group `k3s_storage` (tags `k8s`, `storage`) | bind-mounts `/home/vicuser/k3s-storage` (data disk) at `/var/lib/rancher/k3s/storage` and labels the node `rise/storage=data`; labels the `k3s_monitoring` nodes `rise/monitoring=true` (Prometheus, Grafana) and removes that label elsewhere |
| `swap` | `ansible` | a 2 GiB swap file `/swapfile` with `vm.swappiness=10`, so the build server slows down instead of freezing when memory runs out |
| `common_setup` | all | UFW rules, and stops/masks `openipmi` (the VMs have no IPMI hardware, the failed service triggered `NodeSystemdServiceFailed`) |
| `node_exporter` | `db` (tag `monitoring`) | `prometheus-node-exporter` on `:9100`, scraped by the cluster Prometheus; masks the smartmon collector (no SMART data on the VMs, it failed every run). On `k3s_cluster` it runs with `node_exporter_state: absent`: stops and purges the package and its collectors, because the chart's node-exporter DaemonSet runs there and binds the same port |
| `postgres_exporter` | `db` (tag `monitoring`) | postgres_exporter on `:9187`, logs in as role `prometheus` over the local socket |
| `prometheus`, `grafana`, `loki` | not run (legacy, play commented out) | a monitoring stack as VM services on the build server: Prometheus (localhost only, scrapes node_exporter on every host), Grafana on `:3000`, Loki. Replaced by the cluster stack; kept for reference |
| `legacy_monitoring_cleanup` | `ansible` (tag `monitoring`) | removes the old native monitoring stack (Prometheus, Grafana, Loki): stops and purges the packages, unmounts and deletes the Loki data image, removes their config, data, users, the Loki journal namespace and the Grafana apt repository, and closes UFW ports 3000 and 3100. Monitoring runs only in the cluster now |
| `uptime_kuma` | `ansible` (tag `monitoring`) | Uptime Kuma in Docker on `:3002`, published as status page by `kubernetes/uptime-kuma-ingress.yaml` |

## Database and backups

| Role | Hosts | What it does |
| --- | --- | --- |
| `db` | `db` | PostgreSQL, the databases `devops` (production) and `devops-test` (staging), and `pg_hba.conf` for `db_allowed_clients` (every `k3s_cluster` node) |
| `postgres_backup` | `db` (tag `backup`) | nightly encrypted (`age`) dump at 02:00, kept 7 days, copied to the build server with rsync; the pipeline key `backup_trigger_pubkey` may only start a labelled pre-deploy backup (used by the Rise release pipeline) |
| `backup_target` | `ansible` (tag `backup`) | user `pgbackup` that receives the offsite copies in `/srv/backups/postgresql`, kept 30 days |

The workflow `.github/workflows/backup-test.yaml` restores the newest offsite copy every night in a
throw-away PostgreSQL container (`scripts/restore-test.sh`), checks that it holds data and
reports the result to an Uptime Kuma push monitor.

## Pipeline

`.github/workflows/ansible.yaml` runs the whole playbook on every push to `main`, on the
self-hosted runner with label `ops` (vault password in `~/.vault_pass` on that runner).
Renovate (`renovate.json`) opens PRs for the versions marked `# renovate:` in the role defaults
(`k3s_version`, `argocd_version`, `uptime_kuma_tag`) and the Helm charts in `kubernetes/`; merging
one applies it on the next run. k3s and Argo CD PRs get the label `cluster-upgrade`.

Variables used by these roles:

| Variable | Where | Used for |
| --- | --- | --- |
| `alertmanager_discord_webhook_url` | vault (`group_vars/all/vault.yaml`) | Discord webhook for alerts |
| `argocd_discord_webhook_url` | `k8s_manifests` defaults | Discord webhook for Argo CD notifications; defaults to `alertmanager_discord_webhook_url` |
| `grafana_admin_password` | `host_vars/ansible.yaml` | admin password of the cluster Grafana |
| `app_loki_url` | `group_vars/k3s_server/vars.yaml` | `Loki__Url` in `rise-secrets`; empty elsewhere, which turns the app's Loki sink off |
| `app_env_test_overrides.ASPNETCORE_ENVIRONMENT` | `group_vars/all/app.yaml` | `Staging` for the staging namespace |

Edit the vault with `ansible-vault edit group_vars/all/vault.yaml --ask-vault-pass`.

### Rebuilding the cluster

Checklist for rebuilding the k3s cluster on fresh VMs (dpo-54 control plane; dpo-53, dpo-18 and
`web` agents). The PostgreSQL server is not in the cluster, so the application data survives;
metrics, logs and Grafana's database start empty.

**Before running the playbook**

1. The VMs run Ubuntu and the Ansible host can reach them over SSH; `inventory.yaml` has the
   right IPs.
2. On dpo-18 and dpo-54 the 50GB data disk is mounted at `/home/vicuser` (in `/etc/fstab`, with
   the home directory copied onto it). The role `k3s_storage` puts the cluster volumes in
   `/home/vicuser/k3s-storage`.
3. The vault contains `alertmanager_discord_webhook_url` and the existing app secrets
   (`ansible-vault edit group_vars/all/vault.yaml --ask-vault-pass`).
4. Argo CD can read the private app repo: the vault contains `vault_argocd_rise_ssh_key`, an SSH
   deploy key of `emiledeloof/rise-dev-group-4`. `argocd_repositories` in
   `roles/argocd/defaults/main.yaml` registers the repo with it.
5. `k3s_version` and `argocd_version` (role defaults) are the versions you want.

**Run the playbook**

```bash
ansible-playbook -i inventory.yaml playbook.yaml --ask-vault-pass
```

In order it sets up: the firewall, k3s (server, then agents), Argo CD, the database server and
its backups, Uptime Kuma, `rise-secrets`, the storage mounts and node labels, everything in
`kubernetes/` (Argo CD ingress, Traefik settings, monitoring, Loki, Alloy, blackbox, the
ApplicationSet `rise`) and the exporters. Argo CD then deploys Rise from the app repo.

**After the playbook (by hand)**

6. Docker Hub pull secret `regcred` in `staging` and `production`, otherwise the Rise pods stay in
   `ImagePullBackOff` (the playbook already created both namespaces):
   ```bash
   kubectl create secret docker-registry regcred -n production --docker-server=https://index.docker.io/v1/ --docker-username=<docker hub user> --docker-password=<access token>
   kubectl create secret docker-registry regcred -n staging --docker-server=https://index.docker.io/v1/ --docker-username=<docker hub user> --docker-password=<access token>
   ```
   Use a read-only access token. Both environments pull from `emiledeloofhg/devops`.
7. ARC: apply `.config/arc/applications.yaml` from the app repo, label a node for the runners
   and create the secrets in `arc-runners` (details in the app repo's `.config/arc/README.md`):
   ```bash
   kubectl create secret generic arc-github-app -n arc-runners --from-literal=github_app_id=<app id> --from-literal=github_app_installation_id=<installation id> --from-file=github_app_private_key=<path to .pem>
   kubectl create secret docker-registry ghcr-pull -n arc-runners --docker-server=ghcr.io --docker-username=<github username> --docker-password=<PAT with read:packages>
   ```
8. Argo CD admin password: read it, log in, change it, then delete the initial secret.
   ```bash
   kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo
   ```
9. Outside the cluster: if node IPs changed, update the reverse proxy (it forwards to port 80 of
   the nodes) and the DNS records.

**Check**

```bash
kubectl get nodes -L rise/storage,rise/monitoring          # 4 Ready; dpo-18 and dpo-54 labelled data, dpo-18 monitoring
kubectl -n argocd get applications                         # all Synced / Healthy
kubectl get pods -A | grep -vE 'Running|Completed'         # nothing left except headers
```

Then log in to Grafana (`http://10.11.3.71:3001` or `https://monitoring.bnb1-gent01.vichogent.be`,
user `admin`) and test alerting by scaling
staging to 0 for ~3 minutes: `RiseDown` should post to Discord.
