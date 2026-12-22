#!/usr/bin/env bash

set -euo pipefail

# script fails if htpasswd missing
command -v htpasswd > /dev/null || { echo "htpasswd missing" >&2; exit 1 ; }

# One-time per machine (htpasswd makes the bcrypt hash)
#sudo apt install -y apache2-utils - add as workflow step

# forces correct usage
ENV="${1:-}"
case "$ENV" in (dev|prod) ;; (*) echo "usage: $0 <dev|prod>" >&2; exit 1 ;; esac

REGION=eu-west-2
ARGOCD_CHART_VERSION=10.19.0
SHA=$(git rev-parse --short HEAD)

aws eks update-kubeconfig --name eks-${ENV}-eks-cluster --region $REGION --alias eks-${ENV}-eks-cluster

kubectl wait --for=condition=Ready node --all --timeout=300s

# 2. New VPC ID into the LBC values, pushed so ArgoCD sees it (before step 5)
VPC_ID=$(aws eks describe-cluster --name eks-${ENV}-eks-cluster --region $REGION \
  --query cluster.resourcesVpcConfig.vpcId --output text); echo $VPC_ID

sed -i -E "s|^vpcId:.*|vpcId: ${VPC_ID}|" argocd/values/${ENV}/aws-load-balancer-controller.yaml

grep -qx "vpcId: ${VPC_ID}" argocd/values/${ENV}/aws-load-balancer-controller.yaml || {
  echo "vpcId not set correctly" >&2; exit 1
}

# needed for push back into repo 

git config user.name "github-actions[bot]"
git config user.email "41898282+github-actions[bot]@users.noreply.github.com"

if ! git diff --quiet -- argocd/values/${ENV}/aws-load-balancer-controller.yaml; then
  git add argocd/values/${ENV}/aws-load-balancer-controller.yaml
  git commit -m "Set LBC vpcId for ${ENV}:$SHA"  
  git pull --rebase origin main
  git push
  echo "VPC ID updated in argocd/values/${ENV}/aws-load-balancer-controller.yaml"
else
  echo "No changes to argocd/values/${ENV}/aws-load-balancer-controller.yaml"
fi


# 3. Grafana admin secret from SSM
GRAFANA_PASS=$(aws ssm get-parameter --region $REGION --name /eks/prod/grafana/admin-password \
  --with-decryption --query Parameter.Value --output text)
kubectl create namespace monitoring --dry-run=client -o yaml | kubectl apply -f -
kubectl -n monitoring create secret generic grafana-admin-secret \
  --from-literal=admin-user=admin --from-literal=admin-password="$GRAFANA_PASS" \
  --dry-run=client -o yaml | kubectl apply -f -



# 4. Install ArgoCD with the password from SSM
ARGOCD_PASS=$(aws ssm get-parameter --region $REGION --name /eks/prod/argocd/admin-password \
  --with-decryption --query Parameter.Value --output text)
ARGOCD_HASH=$(htpasswd -nbBC 10 "" "$ARGOCD_PASS" | tr -d ':\n' | sed 's/^\$2y/\$2a/')
helm repo add argo https://argoproj.github.io/argo-helm && helm repo update
helm upgrade --install argocd argo/argo-cd --version $ARGOCD_CHART_VERSION -n argocd --create-namespace \
  -f argocd/values/common/argocd.yaml -f argocd/values/${ENV}/argocd.yaml \
  --set-string configs.secret.argocdServerAdminPassword="$ARGOCD_HASH" \
  --wait --timeout 10m
kubectl -n argocd patch secret argocd-secret --type merge \
  -p "{\"stringData\":{\"admin.password\":\"$ARGOCD_HASH\",\"admin.passwordMtime\":\"$(date -u +%FT%TZ)\"}}"
kubectl -n argocd rollout restart deploy/argocd-server
kubectl -n argocd rollout status deploy/argocd-server --timeout=180s

# 5. Hand off to GitOps (private repo? apply your repo-credentials Secret first)
kubectl apply -f argocd/roots/${ENV}.yaml
kubectl get applications -n argocd -w
