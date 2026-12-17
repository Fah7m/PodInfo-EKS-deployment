#!/usr/bin/env bash

set -euo pipefail

# Guards

# for env look into running an aws command to check which cluster is up and parse that if it's dev or pod via a regex
ENV="${1:-}"
REGION=eu-west-2

# set kubeconfig
aws eks update-kubeconfig --name eks-${ENV}-eks-cluster --region $REGION --alias eks-${ENV}-eks-cluster

# capture vpc id, hosted zone id, volume ids
VPC_ID=$(aws eks describe-cluster --name eks-${ENV}-eks-cluster --region $REGION \
  --query cluster.resourcesVpcConfig.vpcId --output text); echo $VPC_ID

case "${ENV}" in
  prod) ZONE_ID=Z02290411JA35JCBMQUUJ ;;
  dev) ZONE_ID=Z02493523BQMHQ5HFY4SM ;;
  *) echo "Unknown environment: $ENV" >&2; exit 1 ;;
esac

VOLUME_IDS=$(kubectl get pv -o jsonpath='{.items[*].spec.csi.volumeHandle}')

# stop argocd from autosyncing root app (syncPolicy.automated)

kubectl get nodes

kubectl -n argocd patch applications.argoproj.io root-app --type merge \
  -p '{"spec":{"syncPolicy":{"automated":null}}}' || echo "root-app not found, skipping"

# remove apps and namespaces
echo "Removing apps and namespaces"

kubectl -n argocd delete applications.argoproj.io podinfo-frontend podinfo-backend podinfo-redis kube-prometheus-stack --wait=true --ignore-not-found --timeout=300s

kubectl delete namespace podinfo monitoring --wait=true --timeout=300s --ignore-not-found 

if [ -z "$(kubectl get pvc -A --no-headers 2>/dev/null)" ]; then
  echo "No PVCs present, skipping"
else
  echo "PVCs present, deleting.."
  kubectl delete pvc --all -A --wait=true --timeout=300s || {
  echo "PVCs could not be deleted:" >&2
  kubectl get pvc -A >&2
  kubectl get pods -A >&2
  exit 1
  }
fi

# delete ingress and wait for dns to clear
kubectl -n argocd get ingress 
kubectl -n argocd delete ingress --all

# poll for dns records of ingress to be removed
for i in {1..30}; do
  left=$(aws route53 list-resource-record-sets --hosted-zone-id "$ZONE_ID" \
    --query "ResourceRecordSets[?Type=='A' || Type=='CNAME' || Type=='TXT'].Name" --output text)
  if [ -z "$left" ]; then
    echo "DNS records for ingress cleared"
    break
  fi
  echo "Waiting for record to clear: $left"
  sleep 10 
done

[ -z "$left" ] || { echo "DNS records still present: $left" >&2; exit 1; }


# volume step to check for remaining volumes
if [ -n "$(kubectl get pv --no-headers 2>/dev/null)" ]; then
  echo "PVs present, deleting.."
  kubectl delete pv --all --wait=true --timeout=300s
fi

if [ -n "$VOLUME_IDS" ]; then
  for i in {1..30}; do
    left=$(aws ec2 describe-volumes --region "$REGION" \
      --filters "Name=volume-id,Values=${VOLUME_IDS// /,}" \
      --query "Volumes[?State!='deleted'].[VolumeId,State]" --output text)
    if [ -z "$left" ]; then
      echo "All cluster EBS volumes deleted"
      break
    fi
    echo "Waiting for EBS volumes to delete:"
    echo "$left"
    sleep 10
  done
  [ -z "$left" ] || { echo "EBS volumes still present:" >&2; echo "$left" >&2; exit 1; }
else
  echo "No PV-backed volumes were captured, nothing to wait for"
fi


# remove traefik 
kubectl delete applications.argoproj.io traefik -n argocd --wait=true --timeout=300s --ignore-not-found

if [ -n "$(kubectl get targetgroupbindings -A --no-headers)" ]; then
  echo "TargetGroupBindings present, deleting.."
  kubectl delete targetgroupbindings --all -A --wait=true --timeout=300s
fi

for i in {1..30}; do
  left=$(aws elbv2 describe-load-balancers --region "$REGION" \
    --query "LoadBalancers[?VpcId=='$VPC_ID'].LoadBalancerName" --output text)
  if [ -z "$left" ]; then
    echo "All load balancers deleted"
    break
  fi
  echo "Waiting for load balancers to delete:"
  echo "$left"
  sleep 10
done
[ -z "$left" ] || { echo "Load balancers still present:" >&2; echo "$left" >&2; exit 1; }


# remove remaining applications (external dns, cert configs and manager, lbc, root-app)
kubectl delete applications.argoproj.io external-dns cert-manager cert-manager-configs -n argocd --wait=true --ignore-not-found --timeout=300s
kubectl delete applications.argoproj.io aws-load-balancer-controller -n argocd --wait=true --ignore-not-found --timeout=300s
kubectl delete applications.argoproj.io root-app -n argocd --wait=true --ignore-not-found --timeout=300s


# remove argocd with helm 
if helm status argocd -n argocd >/dev/null 2>&1; then
  helm uninstall argocd -n argocd --wait --timeout 5m
fi

for a in $(kubectl get applications.argoproj.io -n argocd -o name); do
  kubectl patch $a -n argocd --type merge -p '{"metadata":{"finalizers":null}}'
done

kubectl delete ns argocd --ignore-not-found --wait=true --timeout=300s

# leftover checks scoped to vpc_id
for i in {1..30}; do
  lbs=$(aws elbv2 describe-load-balancers --region "$REGION" \
    --query "LoadBalancers[?VpcId=='$VPC_ID'].LoadBalancerName" --output text)
  tgs=$(aws elbv2 describe-target-groups --region "$REGION" \
    --query "TargetGroups[?VpcId=='$VPC_ID'].TargetGroupName" --output text)
  sgs=$(aws ec2 describe-security-groups --region "$REGION" \
    --filters "Name=vpc-id,Values=$VPC_ID" \
    --query 'SecurityGroups[?starts_with(GroupName,`k8s-`)].GroupId' --output text)
  enis=$(aws ec2 describe-network-interfaces --region "$REGION" \
    --filters "Name=vpc-id,Values=$VPC_ID" "Name=status,Values=available" \
    --query 'NetworkInterfaces[].NetworkInterfaceId' --output text)

  left="$lbs$tgs$sgs$enis"
  if [ -z "$left" ]; then
    echo "No leftover AWS resources in $VPC_ID"
    break
  fi
  echo "Waiting for leftovers: LBs[$lbs] TGs[$tgs] SGs[$sgs] ENIs[$enis]"
  sleep 10
done

[ -z "$left" ] || {
  echo "Leftovers remain in $VPC_ID. Delete them in the console, then rerun:" >&2
  echo "LBs[$lbs] TGs[$tgs] SGs[$sgs] ENIs[$enis]" >&2
  exit 1
}
# run the destroy infra with terragrunt
( cd infra/env/${ENV} && terragrunt run --all destroy )

# run final checks e.g. aws eks describe cluster making sure it returns null
left=$(aws eks list-clusters --region $REGION --query "clusters[?@=='eks-${ENV}-eks-cluster']" --output text)
if [ -z "$left" ] || { echo "Cluster eks-${ENV}-eks-cluster still exists" >&2; exit 1; }
echo "Teardown of $ENV complete"