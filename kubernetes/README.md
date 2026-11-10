# Kubernetes

Cluster configuration kept in this repository. It currently contains one manifest:

| File | Contents |
| --- | --- |
| `argocd-ingress.yaml` | a Traefik **Ingress** and **Middleware** that make the Argo CD web UI reachable through the cluster's ingress controller |

Both objects go into the `argocd` namespace, where Argo CD is installed. They expect:

- **Traefik** as ingress controller, as bundled with k3s. The `traefik.io/v1alpha1` Middleware
  CRD comes with it.
- **Argo CD** installed in `argocd`, with its standard Service `argocd-server` that has a port
  named `http`.

## Applying

```bash
kubectl apply -f kubernetes/argocd-ingress.yaml
```

Nothing applies this file automatically: Argo CD doesn't sync it and Ansible doesn't deploy
it. Apply it again after every change. It's safe to re-apply; unchanged objects are left as
they are.

Check the result:

```bash
kubectl get ingress,middleware -n argocd
kubectl describe ingress argocd-server-ingress -n argocd
```

Remove it again:

```bash
kubectl delete -f kubernetes/argocd-ingress.yaml
```

## Ingress `argocd-server-ingress`

```yaml
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: argocd-server-ingress
  namespace: argocd
  annotations:
    traefik.ingress.kubernetes.io/router.entrypoints: web, websecure
    traefik.ingress.kubernetes.io/router.tls: "true"
    traefik.ingress.kubernetes.io/router.middlewares: argocd-redirect-https@kubernetescrd
spec:
  rules:
  - http:
      paths:
      - path: /
        pathType: Prefix
        backend:
          service:
            name: argocd-server
            port:
              name: http
```

### Rules

| Field | Value | Meaning |
| --- | --- | --- |
| `host` | not set | the rule matches **every** hostname and IP address |
| `path` / `pathType` | `/` / `Prefix` | every path goes to Argo CD (UI, API, `/auth/callback`) |
| backend service | `argocd-server` | the Argo CD API and UI server |
| backend port | `name: http` | Traefik connects to Argo CD over plain HTTP inside the cluster |

Because there is no `host`, this Ingress is a **catch-all**. Traefik prefers rules with a
host, so Ingresses for specific hostnames (such as the Rise staging and production hosts)
still get their own traffic. Every other request goes to Argo CD, including requests to the
bare node IPs. To serve Argo CD on its own hostname only, add a host to the rule:

```yaml
spec:
  rules:
  - host: argocd.bnb1-gent01.vichogent.be
    http:
      ...
```

That hostname then needs a DNS record pointing to the cluster nodes.

The port is referenced by name (`http`) instead of number, so it keeps working if Argo CD's
Service changes its port numbers.

### Annotations

These are Traefik-specific settings. Traefik reads them from the Ingress and builds a router
from them.

| Annotation | Value | Meaning |
| --- | --- | --- |
| `router.entrypoints` | `web, websecure` | the router listens on both Traefik entrypoints: `web` (port 80) and `websecure` (port 443) |
| `router.tls` | `"true"` | the router serves TLS. No certificate is configured, so Traefik uses its default self-signed certificate and browsers show a warning. |
| `router.middlewares` | `argocd-redirect-https@kubernetescrd` | requests pass through the Middleware below before they reach Argo CD |

The middleware reference has the format `<namespace>-<name>@<provider>`: namespace `argocd`,
name `redirect-https`, defined as a Kubernetes CRD (`kubernetescrd`). If the Middleware is
renamed or moved to another namespace, this annotation has to change with it. A wrong
reference makes Traefik skip the whole router, so the UI is unreachable. Traefik logs it:

```bash
kubectl logs -n kube-system deploy/traefik | grep -i middleware
```

## Middleware `redirect-https`

```yaml
apiVersion: traefik.io/v1alpha1
kind: Middleware
metadata:
  name: redirect-https
  namespace: argocd
spec:
  headers:
    sslRedirect: true
    customRequestHeaders:
      X-Forwarded-Proto: "https"
```

| Setting | Meaning |
| --- | --- |
| `headers.sslRedirect: true` | meant to redirect HTTP requests to HTTPS |
| `customRequestHeaders.X-Forwarded-Proto: "https"` | adds the header `X-Forwarded-Proto: https` to every request forwarded to Argo CD, so Argo CD knows the client used HTTPS even though Traefik talks to it over HTTP |

## Request flow

```
browser ──https──▶ node :443 ──▶ Traefik (entrypoint websecure, TLS ends here)
                                   └─ router from argocd-server-ingress
                                        └─ middleware argocd-redirect-https
                                             (adds X-Forwarded-Proto: https)
                                             └─ http ──▶ Service argocd-server :http ──▶ Argo CD
```

TLS ends at Traefik. From there to Argo CD the traffic is plain HTTP inside the cluster.

## Checks and known issues

The manifest depends on the Traefik and Argo CD versions in the cluster, which this repository
doesn't pin. Check these points when the UI doesn't load or redirects in a loop.

### 1. `sslRedirect` doesn't exist in Traefik v3

`sslRedirect` was deprecated in Traefik v2 and removed from the headers middleware in
Traefik v3, which recent k3s versions ship. On v3 the setting is ignored, so HTTP isn't
redirected. Check the version:

```bash
kubectl -n kube-system get deploy traefik -o jsonpath='{.spec.template.spec.containers[0].image}'
```

The v3 way to redirect is a `redirectScheme` Middleware. Keep the header in a Middleware of
its own:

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
---
apiVersion: traefik.io/v1alpha1
kind: Middleware
metadata:
  name: forwarded-https
  namespace: argocd
spec:
  headers:
    customRequestHeaders:
      X-Forwarded-Proto: "https"
```

Reference both in the annotation, separated by a comma:
`argocd-redirect-https@kubernetescrd, argocd-forwarded-https@kubernetescrd`.

### 2. `router.tls: "true"` on port 80

With `router.tls: "true"` the router only accepts TLS connections. On the `web` entrypoint
(port 80) clients send plain HTTP, so those requests don't match this router and never reach
the redirect: they get a 404 from Traefik instead. Test it:

```bash
curl -sI http://<node ip>/
curl -skI https://<node ip>/
```

The usual setup is two routers: one on `web` that only redirects, and one on `websecure` with
TLS. With Ingress annotations that means two Ingress objects, or a Traefik `IngressRoute`
for each. Another option is a global redirect on the `web` entrypoint in Traefik's own
configuration (on k3s through a `HelmChartConfig` for Traefik).

### 3. Argo CD must serve plain HTTP

Traefik forwards to Argo CD over HTTP. By default `argocd-server` answers HTTP requests with a
redirect to HTTPS, which ends in a redirect loop behind a TLS-terminating proxy. Argo CD's
documented setting for this setup is `server.insecure: "true"` in the ConfigMap
`argocd-cmd-params-cm`:

```bash
kubectl -n argocd get cm argocd-cmd-params-cm -o yaml
kubectl -n argocd patch cm argocd-cmd-params-cm --type merge -p '{"data":{"server.insecure":"true"}}'
kubectl -n argocd rollout restart deploy argocd-server
```

That setting isn't in this repository. Note it down if you set it, so it's set again after a
reinstall.

### 4. Self-signed certificate

Without a certificate Traefik serves its default self-signed one. Browsers warn about it, and
the `argocd` CLI needs `--insecure` to log in through this Ingress. For a trusted
certificate, give the Ingress a host and a `tls` section with a certificate Secret, for example
from cert-manager with Let's Encrypt:

```yaml
spec:
  tls:
  - hosts:
    - argocd.bnb1-gent01.vichogent.be
    secretName: argocd-tls
```

### 5. Catch-all exposure

Because the rule has no host, the Argo CD login page answers on every address that reaches
Traefik. Adding a host (see [Rules](#rules)) limits that.

## Troubleshooting

| Symptom | Cause | Check |
| --- | --- | --- |
| 404 page not found from Traefik | no router matches: HTTP on port 80 (issue 2), or the Ingress isn't applied | `kubectl get ingress -n argocd`, `curl -skI https://<node ip>/` |
| Redirect loop (`ERR_TOO_MANY_REDIRECTS`) | Argo CD redirects to HTTPS itself (issue 3) | `server.insecure` in `argocd-cmd-params-cm` |
| UI unreachable, Traefik logs "middleware does not exist" | wrong middleware reference or Middleware not applied | `kubectl get middleware -n argocd` |
| HTTP isn't redirected to HTTPS | `sslRedirect` ignored on Traefik v3 (issue 1) | Traefik version |
| 502 Bad Gateway / Service Unavailable | `argocd-server` isn't running | `kubectl get pods -n argocd` |
| Certificate warning in the browser | Traefik's default certificate (issue 4) | expected without a `tls` section |
