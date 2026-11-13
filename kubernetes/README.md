# Kubernetes

Cluster configuration kept in this repository.

| File | Contents |
| --- | --- |
| `argocd-ingress.yaml` | makes the Argo CD web UI reachable over **plain HTTP** through Traefik: Argo CD's `server.insecure` setting, an **Ingress** and a **Middleware** |
| `traefik-config.yaml` | a k3s `HelmChartConfig` for the bundled Traefik: `allowEmptyServices`, needed by the Rise maintenance page |

They expect:

- **Traefik** as ingress controller, as bundled with k3s. The `traefik.io/v1alpha1` Middleware
  CRD comes with it.
- **Argo CD** installed in `argocd` from the standard `install.yaml`
  (`vagrant/provisioning/kubectl.sh`), with its Service `argocd-server` that has a port named `http`.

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

`.github/workflows/ansible.yaml` applies both files on every push to `main`, after the Ansible
playbook. By hand:

```bash
kubectl apply -f kubernetes/traefik-config.yaml
kubectl apply -f kubernetes/argocd-ingress.yaml
```

It's safe to re-apply; unchanged objects are left as they are. Objects **removed** from a file
are not deleted from the cluster: delete them with `kubectl delete`.

argocd-server reads `server.insecure` only at startup. After the first apply, or after changing
it:

```bash
kubectl -n argocd rollout restart deploy argocd-server
```

Check the result:

```bash
kubectl get ingress,middleware -n argocd
kubectl -n argocd get cm argocd-cmd-params-cm -o jsonpath='{.data.server\.insecure}'   # true
curl -sI http://<node ip>/                                                             # 200 from Argo CD, no redirect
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
| `host` | not set | the rule matches **every** hostname and IP address |
| `path` / `pathType` | `/` / `Prefix` | every path goes to Argo CD (UI, API, `/auth/callback`) |
| backend | `argocd-server`, port `http` | Traefik connects to Argo CD over HTTP inside the cluster |

Because there is no `host`, this Ingress is a **catch-all**. Traefik prefers rules with a host,
so the Rise staging and production hosts still get their own traffic; every other request goes
to Argo CD, including requests to the bare node IPs. To serve Argo CD on its own hostname only,
add a host to the rule (the reverse proxy then has to forward that hostname):

```yaml
spec:
  rules:
  - host: argocd.bnb1-gent01.vichogent.be
    http:
      ...
```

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

The Rise app repo (`.config/base/maintenance`) needs this: its errors middleware turns that 503
into the maintenance page. Without it, requests for a Rise host with no ready pods fall through
to the Argo CD catch-all above.

## Troubleshooting

| Symptom | Cause | Check |
| --- | --- | --- |
| Redirect loop (`ERR_TOO_MANY_REDIRECTS`) | argocd-server still redirects to HTTPS: `server.insecure` missing or argocd-server not restarted | `kubectl -n argocd get cm argocd-cmd-params-cm -o yaml`, then restart |
| 404 page not found from Traefik | no router matches: Ingress not applied, or the proxy connects on 443 instead of 80 | `kubectl get ingress -n argocd`, `curl -sI http://<node ip>/` |
| UI unreachable, Traefik logs "middleware does not exist" | wrong middleware reference or Middleware not applied | `kubectl get middleware -n argocd` |
| Login works but redirects go to `http://` | `X-Forwarded-Proto` doesn't reach Argo CD | `kubectl get middleware forwarded-https -n argocd` |
| 502 Bad Gateway / 503 Service Unavailable | `argocd-server` isn't running | `kubectl get pods -n argocd` |
