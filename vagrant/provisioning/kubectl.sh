#!/bin/bash
set -euo pipefail 

# Install K3S
curl -sfL https://get.k3s.io | sh -

kubectl create namespace argocd
kubectl apply -n argocd --server-side --force-conflicts -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml


