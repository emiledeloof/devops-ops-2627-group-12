# devops-ops-2627-group-12

## Team Members
- Cottrell Guss - guss.cottrell@student.hogent.be - gussderuss
- Deloof Emile - emile.deloof@student.hogent.be - emiledeloof
- Ongena Ruben - ruben.ongena@student.hogent.be - RubenOngena148
- Simon Barth - simon.barth@student.hogent.be - SimonHogent

## Repository
- Repository URL: <https://github.com/emiledeloof/devops-ops-2627-group-12.git>

This repository contains the lab assignments for the course DevOps starting academic year 2026-2027. The course is part of the [Bachelor Applied Computer Science programme](https://www.hogent.be/opleidingen/bachelors/toegepaste-informatica/) at [HOGENT](https://www.hogent.be/).

This repository is structured as follows:

- [Ansible](ansible/): playbook and roles for every VM: firewall, k3s, Argo CD, the database server and its backups, app secrets ([README](ansible/README.md))
- [Kubernetes](kubernetes/): cluster configuration applied by Ansible: Argo CD ingress and notifications, Traefik settings, the ApplicationSet for Rise, monitoring (Prometheus, Grafana, Alertmanager → Discord, blackbox), logging (Loki, Alloy) and the status page ([README](kubernetes/README.md))
- [Scripts](scripts/): `restore-test.sh`, the nightly backup restore test
- [Workflows](.github/workflows/): `ansible.yaml` runs the playbook on every push to `main`, `backup-test.yaml` runs the restore test every night
- [Vagrant](vagrant/): Contains the files required for the Vagrant local environment
- `renovate.json`: Renovate opens PRs for new versions of k3s, Argo CD, Uptime Kuma, the Helm charts and the GitHub Actions
