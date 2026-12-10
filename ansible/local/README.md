# Local monitoring, logging and alerting (Vagrant only)

Monitoring for the **local Vagrant environment**, as VM services instead of the Kubernetes stack
the cloud uses (`kubernetes/`). Everything here is separate from the cloud setup: its own
playbook, inventory, variables and roles. `../playbook.yaml` and the GitHub workflow don't
use it, and `../group_vars/all/vault.yaml` (production vault) is never loaded.

```
node_exporter (web, db, ansible) ─────────▶ Prometheus ──┐
Alloy: systemd journal (web, db, ansible) ─┐              ├─▶ Grafana: dashboards + alert rules ──▶ Discord
Rise (Serilog Loki sink, devops-local) ────┴─▶ Loki ──────┘          ◀── Loki (cloud, optional, read-only)
```

| Component | Where | Port | Installed from |
| --- | --- | --- | --- |
| node_exporter | all 3 VMs | 9100 (only from 10.11.2.114) | Ubuntu, existing role `../roles/node_exporter` |
| Alloy | all 3 VMs | – | Grafana apt repo |
| Loki | ansible-control | 3100 | Grafana apt repo |
| Prometheus | ansible-control | 9090 | Ubuntu (`prometheus`) |
| Grafana | ansible-control | 3000 | Grafana apt repo |

Ports on ansible-control are opened in UFW for `10.11.2.0/24` only (VMs and the Windows host).
The rules are only added; this playbook doesn't enable UFW.

## Run

`vagrant up` runs it automatically: `vagrant/provisioning/ansible-control.sh` runs
`monitoring.yaml` after the full playbook (ansible-control is the last VM to start). It also runs
when the full playbook fails; `vagrant up` still reports that failure.

Run it again by hand (e.g. after changing a file in Windows):

```bash
vagrant ssh ansible-control
sync-ansible                                  # copy /ansible-src (your repo) to ~/ansible
cd ~/ansible/local && ansible-playbook monitoring.yaml
```

## Secrets (optional)

Copy `local-secrets.example.yaml` to `local-secrets.yaml` (ignored by git), fill in what you need
and encrypt it with the local vault password (`password`):

```bash
cd ~/ansible/local && ansible-vault encrypt local-secrets.yaml
```

The playbook loads it when it exists. Without it there is no Discord contact point (the alert rules
still fire and show under Alerting > Alert rules), Grafana's admin password is `admin` and there's
no cloud data source.

| Variable | Used for |
| --- | --- |
| `local_alert_discord_webhook_url` | Discord webhook for Grafana's contact point "Discord" |
| `local_grafana_admin_password` | Grafana admin password; only applies on Grafana's first start |
| `local_cloud_grafana_token` | Service account token (Viewer) of the cloud Grafana, for "Loki (cloud)" |

## URLs (from Windows)

| What | URL |
| --- | --- |
| Grafana: folder **DevOps** ("System monitoring", "Application logs"), Alerting > Alert rules | http://10.11.2.114:3000 |
| Prometheus targets | http://10.11.2.114:9090/targets |
| Loki | http://10.11.2.114:3100/ready |

## Alerts

Grafana-managed alert rules, folder **DevOps** (`roles/local_grafana/files/alerting/alert-rules.yaml`,
exported from Grafana). They are routed by the notification policy to the contact point
**Discord** (`templates/contact-points.yaml.j2`, only created when a webhook is set).

| Alert | Data source | Fires when |
| --- | --- | --- |
| Target down | Prometheus | `up{job="node"}` < 1 for 1 min (machine down) |
| CPU high | Prometheus | CPU > 90% for 1 min |
| Disk almost full | Prometheus | ext4/xfs disk > 85% used for 1 min |
| Server fault | Loki | > 5 Rise requests with `StatusCode >= 500` in 5 min (`env="Production"`) |

Dashboards (same folder): `roles/local_grafana/files/dashboards/system-monitoring.json` and
`application-logs.json`. They use the data source uids `prometheus` and `loki` and the labels
`host` (Prometheus) and `job="systemd-journal"`, `host`, `unit` (Alloy).

## Application logs

**Local app.** Rise runs on devops-local with `deploy-local` (docker compose, needs the dev repo
`rise-dev-group-4` next to this repo). The role `local_app_logging` writes
`/opt/rise-local/docker-compose.loki.yml`, which sets `Loki__Url=http://10.11.2.114:3100`;
`deploy-local` adds that file when it exists. The app's Serilog sink then pushes its logs with
labels `app="rise"` and `env` (its ASP.NET environment). After changing `devops-local.sh`, run
`vagrant provision devops-local` once so `deploy-local` is rewritten.

**Cloud app (read-only).** With `local_cloud_grafana_token` set, Grafana gets the data source
**Loki (cloud)**. It queries the cloud Loki through the cloud Grafana's data source proxy
(`<cloud grafana>/api/datasources/proxy/uid/loki`). Nothing changes on the cloud and no cloud
logs are copied. In "Local - Logs", pick it in the **Loki** dropdown. Create the token in the
cloud Grafana (Administration > Users and access > Service accounts, role Viewer; needs a
Grafana admin of the team). The VM must reach the cloud Grafana URL (school network or VPN on
your PC).

## Test

```bash
# Machine down: "Target down" fires after ~1-2 min (Grafana > Alerting, Discord)
vagrant halt devops-db        # in Windows PowerShell, in vagrant/
vagrant up devops-db          # resolved

# Log alert "Server fault", without the app: push 6 fake 5xx lines with env Production (on any VM)
for i in 1 2 3 4 5 6; do curl -s -H 'Content-Type: application/json' -X POST http://10.11.2.114:3100/loki/api/v1/push \
  --data "{\"streams\":[{\"stream\":{\"app\":\"rise\",\"env\":\"Production\"},\"values\":[[\"$(date +%s%N)\",\"{\\\"Message\\\":\\\"HTTP GET /api/test responded 500\\\",\\\"StatusCode\\\":500}\"]]}]}"; done
# Fires within ~2 min, resolves ~5 min later
```

## Troubleshooting

| Problem | Check |
| --- | --- |
| A target is DOWN in Prometheus | `ss -ltn \| grep 9100` on that VM, `sudo ufw status` |
| No journal logs in Loki | `systemctl status alloy`, `journalctl -u alloy -n 50` (Alloy started before Loki: `sudo systemctl restart alloy`) |
| Alert rules or contact point missing | `journalctl -u grafana-server -n 100 \| grep -i provision` |
| No Discord message | `local_alert_discord_webhook_url` set? Grafana > Alerting > Contact points > Discord > Test |
