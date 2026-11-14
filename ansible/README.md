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
| `k8s_secret` | `k3s-control` | creates `rise-secrets` in `staging` and `production` from the app env files and restarts `rise-server` when it changed |
| `k8s_manifests` | `k3s-control` (tag `k8s`) | creates the secrets `grafana-admin` and `alertmanager-discord` and the log dashboard ConfigMap, then applies every `kubernetes/*.yaml` (see [kubernetes/README.md](../kubernetes/README.md)) |
| `k3s_storage` | group `k3s_storage` (tags `k8s`, `storage`) | bind-mounts `/home/vicuser/k3s-storage` (data disk) at `/var/lib/rancher/k3s/storage` and labels the node `rise/storage=data` |
| `common_setup` | all | UFW rules, and stops/masks `openipmi` (the VMs have no IPMI hardware, the failed service triggered `NodeSystemdServiceFailed`) |

Variables used by these roles:

| Variable | Where | Used for |
| --- | --- | --- |
| `alertmanager_discord_webhook_url` | vault (`group_vars/all/vault.yaml`) | Discord webhook for alerts |
| `grafana_admin_password` | `host_vars/ansible.yaml` | admin password of the cluster Grafana |
| `app_loki_url` | `group_vars/k3s_server/vars.yaml` | `Loki__Url` in `rise-secrets`; empty elsewhere, which turns the app's Loki sink off |
| `app_env_test_overrides.ASPNETCORE_ENVIRONMENT` | `group_vars/all/app.yaml` | `Staging` for the staging namespace |

Edit the vault with `ansible-vault edit group_vars/all/vault.yaml --ask-vault-pass`.
