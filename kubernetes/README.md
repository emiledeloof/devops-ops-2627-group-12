# Kubernetes

This directory documents the Kubernetes cluster that runs the Rise application, and holds the
cluster configuration that doesn't belong to the application itself.

What runs **in** the cluster (the Rise manifests, the Argo CD Applications, the CI runners) is
in the application repository
[`emiledeloof/rise-dev-group-4`](https://github.com/emiledeloof/rise-dev-group-4), directory
`.config/`, with its own READMEs:

| Topic | Where |
| --- | --- |
| Overview, environments, secrets, deploy flow, operations | `rise-dev-group-4/.config/README.md` |
| Deployment, Service, PDB, Ingress explained | `rise-dev-group-4/.config/base/README.md` |
| Staging and production overlays, releases, rollback | `rise-dev-group-4/.config/overlays/README.md` |
| GitHub Actions runners in the cluster (ARC) | `rise-dev-group-4/.config/arc/README.md` |

This repository covers the cluster around it: the platform, Argo CD access, the database
server the pods connect to, monitoring, and the local test cluster.

| File | Purpose |
| --- | --- |
| `argocd-ingress.yaml` | Traefik Ingress and Middleware that make the Argo CD web UI reachable |
| `../vagrant/provisioning/kubectl.sh` | installs k3s, Argo CD and Docker on the local Vagrant VM `kubectl` |
| `../ansible/roles/db/` | allows the Kubernetes nodes to connect to PostgreSQL (`db_k8s_node_ips`) |
| `../ansible/roles/app/` | writes the env files that `rise-secrets` is created from |

## The cluster

| | |
| --- | --- |
| Distribution | [k3s](https://k3s.io) |
| Kubernetes version | 1.37 (Argo CD renders charts with `--kube-version 1.37.2`) |
| Nodes | `10.11.3.70`, `10.11.3.71` (as listed in `db_k8s_node_ips`). The prod VM `web` (`10.11.2.112`) is not part of the cluster. |
| Ingress controller | Traefik, bundled with k3s (namespace `kube-system`) |
| Load balancer | k3s ServiceLB (klipper-lb): `LoadBalancer` Services get the node IPs |
| Storage | k3s local-path provisioner: volumes live on one node's disk (`ReadWriteOnce`) |
| Metrics | metrics-server (bundled), so `kubectl top` works |
| GitOps | Argo CD in namespace `argocd` |
| Pod network | flannel VXLAN, MTU 1450 |

Check the current state:

```bash
kubectl get nodes -o wide
kubectl version
kubectl get pods -A
```

### Namespaces

| Namespace | What runs there | Managed by |
| --- | --- | --- |
| `kube-system` | k3s components: Traefik, CoreDNS, metrics-server, local-path, ServiceLB | k3s |
| `argocd` | Argo CD | installed by hand (see [Installing Argo CD](#installing-argo-cd)) |
| `staging` | Rise staging (`rise-server`, 3 pods) | Argo CD, Application `rise-staging` |
| `production` | Rise production (`rise-server`, 3 pods) | Argo CD, Application `rise-production` |
| `arc-systems` | ARC controller and listener | Argo CD, Application `arc-controller` |
| `arc-runners` | ephemeral CI runner pods | Argo CD, Application `arc-rise-build` |

### Node roles

| Label / taint | Node | Meaning |
| --- | --- | --- |
| `rise.dev/ci-runner=true` | the node with the most free memory | CI runner pods (ARC) only run here; each can use up to 8 Gi |

```bash
kubectl get nodes -L rise.dev/ci-runner
```

The Rise pods spread over all nodes (topology spread constraint on `kubernetes.io/hostname`).

### Things to know about this platform

- **Volumes are node-local.** A local-path volume exists on one node only, and a pod using it
  can only run there. The Rise deployment therefore uses no PersistentVolumes; its logs go to a
  per-pod `emptyDir`.
- **MTU 1450.** Anything that runs its own network inside a pod (Docker-in-Docker, BuildKit)
  must use an MTU of at most 1450, or large transfers hang. The CI runners are configured for
  this; see the ARC README.
- **ServiceLB binds ports on the nodes.** Traefik's `LoadBalancer` Service takes ports 80 and
  443 on every node. Nothing else on a node can listen on those ports, so don't run other
  web servers on the nodes. (The Docker deployment of Rise on the prod VM `10.11.2.112` is
  fine: that VM isn't a node.)

## Traffic into the cluster

```
client ──▶ node IP :80 / :443 (ServiceLB) ──▶ Traefik ──▶ Ingress rules
                                                            ├─ staging.bnb1-gent01.vichogent.be    → staging/rise-server-service
                                                            ├─ kubernetes.bnb1-gent01.vichogent.be → production/rise-server-service
                                                            └─ any other host                      → argocd/argocd-server
```

DNS for the hostnames must point to one or more node IPs. Traefik picks the Ingress rule by
the `Host` header. A rule with a host is more specific than one without, so the Argo CD
Ingress (no host) only gets the requests no other rule matches.

## Argo CD

### Installing Argo CD

On the local Vagrant cluster `vagrant/provisioning/kubectl.sh` does it. On the cloud cluster
it was done by hand with the same steps:

```bash
kubectl create namespace argocd
kubectl apply -n argocd --server-side --force-conflicts -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml
```

- `--server-side` is needed because Argo CD's CRDs are too large for client-side apply.
- `stable` always installs the newest release. To reinstall the same version after a rebuild,
  replace `stable` with a release tag, e.g. `v3.x.y` (see `kubectl -n argocd get deploy argocd-server -o jsonpath='{.spec.template.spec.containers[0].image}'`).

Initial admin password:

```bash
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath="{.data.password}" | base64 --decode
```

Log in as `admin`, change the password (**User Info → Update Password**), then delete the
initial secret:

```bash
kubectl -n argocd delete secret argocd-initial-admin-secret
```

### `argocd-ingress.yaml`

Makes the Argo CD web UI reachable through Traefik instead of a separate port.

```bash
kubectl apply -f kubernetes/argocd-ingress.yaml
```

It isn't synced by Argo CD or Ansible, so apply it again after changing it.

| Object | Settings | Effect |
| --- | --- | --- |
| Ingress `argocd-server-ingress` | no `host`, path `/` | catch-all: every request no other Ingress matches goes to Argo CD |
| | backend `argocd-server`, port `http` | Traefik forwards to Argo CD over plain HTTP inside the cluster |
| | `router.entrypoints: web, websecure` | listen on port 80 and 443 |
| | `router.tls: "true"` | serve with TLS; without a certificate configured this is Traefik's self-signed default certificate |
| | `router.middlewares: argocd-redirect-https@kubernetescrd` | apply the Middleware below (`<namespace>-<name>@kubernetescrd`) |
| Middleware `redirect-https` | `headers.sslRedirect: true`, `X-Forwarded-Proto: https` | meant to redirect HTTP to HTTPS and tell Argo CD the original request was HTTPS |

Points to check, because they depend on versions that aren't pinned in this repo:

- **`sslRedirect` was removed from Traefik's headers middleware in Traefik v3**, which current
  k3s versions ship. On v3 this Middleware doesn't redirect. The v3 way is a separate
  Middleware:
  ```yaml
  apiVersion: traefik.io/v1alpha1
  kind: Middleware
  metadata:
    name: redirect-https
    namespace: argocd
  spec:
    redirectScheme:
      scheme: https
      permanent: true
  ```
  Check the Traefik version with
  `kubectl -n kube-system get deploy traefik -o jsonpath='{.spec.template.spec.containers[0].image}'`.
- **`router.tls: "true"` on the `web` entrypoint** makes the router answer only TLS
  connections, so plain HTTP on port 80 may not reach the redirect at all. A common setup is two
  routers: one on `web` with only the redirect, one on `websecure` with TLS.
- **TLS ends at Traefik**, so Argo CD itself must serve plain HTTP, or it redirects to HTTPS
  again. Argo CD's documented setting for that is `server.insecure: "true"` in the ConfigMap
  `argocd-cmd-params-cm` (then restart `argocd-server`). Check it with
  `kubectl -n argocd get cm argocd-cmd-params-cm -o yaml`.
- The catch-all also means the Argo CD login page answers on the bare node IPs. Give the
  Ingress a host (e.g. `argocd.bnb1-gent01.vichogent.be`) to limit that.

### Repositories registered in Argo CD

| URL | Type | Secret |
| --- | --- | --- |
| `git@github.com:emiledeloof/rise-dev-group-4.git` | git over SSH (private repo, deploy key) | `repo-1608328438` |
| `ghcr.io/actions/actions-runner-controller-charts` | Helm OCI (public) | `arc-helm-charts` (from the rise repo) |

```bash
kubectl -n argocd get secret -l argocd.argoproj.io/secret-type=repository
```

Applications must use exactly these URLs. An Application with the HTTPS URL of the rise repo
gets no credentials and fails with *Repository not found*.

### Applications

| Application | Source | Namespace | Defined in (rise repo) |
| --- | --- | --- | --- |
| `rise-staging` | `main`, `.config/overlays/staging` | `staging` | `.config/argo-applications.yaml` |
| `rise-production` | `release`, `.config/overlays/production` | `production` | `.config/argo-applications.yaml` |
| `arc-controller` | Helm `gha-runner-scale-set-controller` 0.15.1 | `arc-systems` | `.config/arc/applications.yaml` |
| `arc-rise-build` | Helm `gha-runner-scale-set` 0.15.1 + values from `main` | `arc-runners` | `.config/arc/applications.yaml` |

All sync automatically with `prune` and `selfHeal`: manual changes in the cluster are reverted
and resources removed from git are deleted.

```bash
kubectl get applications -n argocd
kubectl -n argocd logs deploy/argocd-repo-server --since=15m   # rendering and git errors
```

## Database access from the cluster

The Rise pods use the PostgreSQL server `db` (`10.11.2.113`), managed by the Ansible role
`db`. There is no database in the cluster.

```
pod (staging or production) ──▶ node IP (source NAT) ──▶ 10.11.2.113:5432
                                                          pg_hba.conf: host devops,devops-test devops <node ip>/32 scram-sha-256
```

Traffic from a pod to an address outside the cluster leaves with the **node's** IP. PostgreSQL
therefore sees the node IPs, never pod IPs, so `pg_hba.conf` needs one rule per node.

The node list is in `ansible/roles/db/defaults/main.yaml`:

```yaml
db_k8s_node_ips:
  - "10.11.3.71"
  - "10.11.3.70"

db_allowed_clients: "{{ db_k8s_node_ips | map('regex_replace', '$', '/32') | list }}"
```

The task "Allow application clients in pg_hba.conf" adds a rule for both databases
(`devops`, `devops-test`) and the user `devops` per entry, with `scram-sha-256`, and reloads
PostgreSQL.

### Adding a node

1. Find its IP: `kubectl get nodes -o wide` (column `INTERNAL-IP`).
2. Add it to `db_k8s_node_ips` and push to `main`. The Ansible workflow applies it.
3. Until then, Rise pods scheduled on the new node fail with
   `no pg_hba.conf entry for host "<ip>"`.

### Removing a node

Removing an IP from the list doesn't delete its existing `pg_hba.conf` rule: the task only
adds rules. Remove the rule with a one-off task (`community.postgresql.postgresql_pg_hba`
with `state: absent`) or by hand on the DB server, then
`sudo systemctl reload postgresql`.

### Testing the connection from the cluster

```bash
kubectl run psql -it --rm -n staging --image=postgres:17 --restart=Never -- psql "host=10.11.2.113 dbname=devops-test user=devops"
```

The pod lands on any node; add `--overrides='{"spec":{"nodeName":"<node>"}}'` to test a
specific one.

The DB server's firewall (role `common_setup`) opens port 5432 to every address;
`pg_hba.conf` is what limits access.

## Secrets for the application

`rise-secrets` in `staging` and `production` contains the app's environment variables. The
Ansible role `app` already renders them to env files on `web` (`10.11.2.112`):

| File | Source variable (`host_vars/web.yaml`) | Namespace |
| --- | --- | --- |
| `/opt/rise/.env` | `app_env` | `production` |
| `/opt/rise/.env-test` | `app_env_test` (`app_env` with the test database and staging URLs) | `staging` |

Create or update the secrets from them (on a machine with both the file and cluster access):

```bash
kubectl create secret generic rise-secrets -n production --from-env-file=/opt/rise/.env --dry-run=client -o yaml | kubectl apply -f -
kubectl create secret generic rise-secrets -n staging --from-env-file=/opt/rise/.env-test --dry-run=client -o yaml | kubectl apply -f -
kubectl rollout restart deployment/rise-server -n production
kubectl rollout restart deployment/rise-server -n staging
```

The values come from Ansible Vault (`group_vars/all/vault.yaml`), so a change there needs an
Ansible run (to update the files) and then the commands above. `app_base_url` in
`host_vars/web.yaml` is `https://bnb1-gent01.vichogent.be`, while the production Ingress uses
`kubernetes.bnb1-gent01.vichogent.be`. The Stripe URLs must match the host users actually use.

## Monitoring

Prometheus and Grafana run on the build server (`ansible`, roles `prometheus` and `grafana`).
Prometheus scrapes node_exporter on every host **in the Ansible inventory**: `web`, `db` and
`ansible`.

Not covered yet:

- the Kubernetes nodes `10.11.3.70` and `10.11.3.71`, which aren't in the inventory;
- anything inside the cluster: pod restarts, failed rollouts, Argo CD sync state.

Options: add the nodes to the inventory (they then also get node_exporter), and/or install
`kube-prometheus-stack` in the cluster. Until then, use `kubectl top`, `kubectl get events` and
the Argo CD UI.

## Local test cluster (Vagrant)

`vagrant/vagrant-hosts.yml` defines a VM `kubectl` (`10.11.2.115`) that runs a single-node
k3s cluster with Argo CD, for trying out changes before they reach the real cluster.

```bash
cd vagrant
vagrant up kubectl
vagrant ssh kubectl
sudo kubectl get nodes
```

`provisioning/kubectl.sh`:

1. installs k3s with the official installer (`curl -sfL https://get.k3s.io | sh -`);
2. creates the `argocd` namespace and installs Argo CD `stable`;
3. changes the `argocd-server` Service to `LoadBalancer`, to make the UI reachable on the VM's
   IP. Traefik's Service already holds ports 80 and 443 on this single node, so ServiceLB may
   not be able to give Argo CD the same ports: if `kubectl get svc -n argocd argocd-server`
   shows `EXTERNAL-IP <pending>`, use
   `sudo kubectl port-forward -n argocd svc/argocd-server 8080:443 --address 0.0.0.0` and open
   `https://10.11.2.115:8080`, or apply `argocd-ingress.yaml` there as well;
4. prints the initial admin password;
5. installs Docker.

The k3s kubeconfig is `/etc/rancher/k3s/k3s.yaml` and only root can read it, hence
`sudo kubectl`. To use it from your machine, copy it and replace `127.0.0.1` with
`10.11.2.115`.

Differences with the cloud cluster: one node, no DB server rules for `10.11.2.115`, no secrets,
and no DNS. To deploy Rise there, add the repository to Argo CD, apply the Applications from
the rise repo, create the secrets, and use `--resolve` or `/etc/hosts` for the ingress hosts.

## Rebuilding the cluster

Almost everything is in git; the secrets aren't. In order:

1. Install k3s on the nodes and join them.
2. Install Argo CD and apply `argocd-ingress.yaml`; change the admin password.
3. Register the rise repo in Argo CD over SSH (**Settings → Repositories → Connect repo**,
   SSH, URL `git@github.com:emiledeloof/rise-dev-group-4.git`, with a read-only deploy key).
4. Create the secrets: `rise-secrets` and `regcred` in `staging` and `production`;
   `arc-github-app` and `ghcr-pull` in `arc-runners`.
5. Label the CI node: `kubectl label node <node> rise.dev/ci-runner=true`.
6. Apply the Applications from the rise repo:
   ```bash
   kubectl apply -f .config/argo-applications.yaml      # switch repoURL to the SSH URL first
   kubectl apply -f .config/arc/applications.yaml
   ```
7. Check that every node IP is in `db_k8s_node_ips` and run Ansible.

## Known gaps

- No HTTPS certificates for the app hosts. cert-manager with Let's Encrypt would provide them.
- Argo CD and k3s versions aren't pinned, so a rebuild can install newer versions than before.
- The cluster's own state (k3s datastore) isn't backed up. With git and the secrets above it
  can be rebuilt, but the secrets themselves have to be kept somewhere safe. Sealed Secrets or
  SOPS would put them in git encrypted.
- `pg_hba.conf` rules are only added, never removed automatically.
