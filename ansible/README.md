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
| `k3s` | `k3s_server`, then `k3s_agents` (tag `k3s`) | installs k3s `k3s_version` (server on dpo-54, agents dpo-53 and dpo-18 join with the server's token); only (re)installs when the installed version differs |
| `argocd` | `k3s_server` (tags `k3s`, `argocd`) | installs Argo CD from the upstream `install.yaml` (`argocd_version`, default `stable`) and registers `argocd_repositories`; only (re)installs when the version marker differs |
| `k8s_secret` | `k3s-control` | creates `rise-secrets` in `staging` and `production` from the app env files and restarts `rise-server` when it changed |
| `k8s_manifests` | `k3s-control` (tag `k8s`) | creates the secrets `grafana-admin`, `alertmanager-discord` and `argocd-notifications-secret` and the log dashboard ConfigMap, then applies every `kubernetes/*.yaml` (see [kubernetes/README.md](../kubernetes/README.md)) |
| `k3s_storage` | group `k3s_storage` (tags `k8s`, `storage`) | bind-mounts `/home/vicuser/k3s-storage` (data disk) at `/var/lib/rancher/k3s/storage` and labels the node `rise/storage=data`; labels the `k3s_monitoring` nodes `rise/monitoring=true` (Prometheus, Grafana) and removes that label elsewhere |
| `common_setup` | all | UFW rules, and stops/masks `openipmi` (the VMs have no IPMI hardware, the failed service triggered `NodeSystemdServiceFailed`) |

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

Checklist for rebuilding the k3s cluster on fresh VMs (dpo-54 control plane, dpo-53 and dpo-18
agents). The PostgreSQL server is not in the cluster, so the application data survives;
metrics, logs and Grafana's database start empty.

**Before running the playbook**

1. The VMs run Ubuntu and the Ansible host can reach them over SSH; `inventory.yaml` has the
   right IPs.
2. On dpo-18 and dpo-54 the 50GB data disk is mounted at `/home/vicuser` (in `/etc/fstab`, with
   the home directory copied onto it). The role `k3s_storage` puts the cluster volumes in
   `/home/vicuser/k3s-storage`.
3. The vault contains `alertmanager_discord_webhook_url` and the existing app secrets
   (`ansible-vault edit group_vars/all/vault.yaml --ask-vault-pass`).
4. Argo CD can read the private app repo: add an SSH deploy key of `emiledeloof/rise-dev-group-4`
   to the vault and set it in `group_vars/k3s_server/vars.yaml`:
   ```yaml
   argocd_repositories:
     - { name: rise-dev, url: "git@github.com:emiledeloof/rise-dev-group-4.git", ssh_private_key: "{{ vault_argocd_rise_ssh_key }}" }
   ```
5. `argocd_version` is pinned to the release you want (v3.6.1).

**Run the playbook**

```bash
ansible-playbook -i inventory.yaml playbook.yaml --ask-vault-pass
```

In order it sets up: the firewall, k3s (server, then agents), Argo CD, `rise-secrets`, the
storage mounts and node labels, and everything in `kubernetes/` (Argo CD ingress, Traefik
settings, monitoring, Loki, the Argo CD Applications). Argo CD then deploys Rise and ARC from the
app repo.

**After the playbook (by hand)**

6. Docker Hub pull secret `regcred` in `staging` and `production`, otherwise the Rise pods stay in
   `ImagePullBackOff` (namespaces exist once Argo CD has synced; create them first with
   `kubectl create namespace` if needed):
   ```bash
   kubectl create secret docker-registry regcred -n production --docker-server=https://index.docker.io/v1/ --docker-username=<docker hub user> --docker-password=<access token>
   kubectl create secret docker-registry regcred -n staging --docker-server=https://index.docker.io/v1/ --docker-username=<staging docker hub user> --docker-password=<access token>
   ```
   Use read-only access tokens. Production and staging images are on different accounts.
7. ARC secrets in `arc-runners` (details in the app repo's `.config/arc/README.md`):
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
kubectl get nodes -L rise/storage                          # 3 Ready, dpo-18 and dpo-54 labelled data
kubectl -n argocd get applications                         # all Synced / Healthy
kubectl get pods -A | grep -vE 'Running|Completed'         # nothing left except headers
```

Then log in to Grafana (`http://10.11.3.71:3001`, user `admin`) and test alerting by scaling
staging to 0 for ~3 minutes: `RiseDown` should post to Discord.
