# PodInfo EKS Deployment

![Architecture diagram](images/arc-diagram.png)

## Contents

- [Overview](#overview)
- [Architecture](#architecture)
- [Components](#components)
- [Repo structure](#repo-structure)
- [Deploy and destroy](#deploy-and-destroy)
- [Security decisions](#security-decisions)
- [Screenshots](#screenshots)
- [Known limits and next steps](#known-limits-and-next-steps)

## Overview

This project runs podinfo on Amazon EKS, with separate dev and prod environments. Terraform and Terragrunt build the infrastructure, GitHub Actions runs the pipelines, and ArgoCD deploys everything inside the cluster from this repo.

### What podinfo does

[Podinfo](https://github.com/stefanprodan/podinfo) is a small web app written in Go that shows good practices for running microservices on Kubernetes. It has a simple web page that shows the version and which pod served the request, and an API with health checks, Prometheus metrics and a Redis cache.

Here, the same image runs as two services: a frontend that users reach, and a backend that connects to Redis.

### Why I used it

I wanted the focus to be on the platform rather than on writing an app. Podinfo is small, but it still gives the platform something realistic to run:

- Its health endpoints work with Kubernetes liveness and readiness probes.
- Running it as a frontend, backend and Redis cache covers service-to-service traffic, persistent storage and network policies.
- The page shows the version and pod name, so it's easy to see which release is live and which pod answered.

### Stack

| Area | Tools |
| --- | --- |
| Cloud | AWS (EKS, VPC, Route 53, ECR, KMS, SSM) |
| Infrastructure as code | Terraform, Terragrunt |
| CI/CD and GitOps | GitHub Actions, ArgoCD, Helm, Kustomize |
| Networking and TLS | Traefik, AWS Load Balancer Controller, ExternalDNS, cert-manager |
| Monitoring | Prometheus, Grafana |
| Scanning | Trivy, Checkov |

## Architecture

Everything runs in `eu-west-2` across two availability zones. The nodes sit in private subnets, and the load balancer and NAT gateways sit in public ones.

### User flow

1. The user looks up the app's domain. Cloudflare delegates it to a Route 53 hosted zone, which returns the load balancer's address.
2. The HTTPS request enters the VPC through the internet gateway.
3. The Network Load Balancer (NLB) forwards it straight to the Traefik pod's IP.
4. Traefik terminates TLS with a Let's Encrypt certificate and routes by hostname to the podinfo frontend, Grafana or ArgoCD.
5. The podinfo frontend calls the backend, which uses Redis as its cache. Redis stores its data on an encrypted gp3 EBS volume.

### Dev flow

**App changes**

1. A push to `main` that touches `app/` starts the image pipeline.
2. The pipeline builds the image and scans it with Trivy. A critical vulnerability with a fix available fails the build.
3. The image is pushed to ECR, tagged with the commit SHA.
4. The image tag is updated by hand in the podinfo manifests under `argocd/base/`. ArgoCD picks up the commit and syncs it.

**Infrastructure changes**

1. The provision workflow is started manually for dev or prod.
2. The Terraform format check, script syntax check and Checkov scan run first. Checkov only reports; it doesn't block the run.
3. Prod waits at the approval gate.
4. Terragrunt runs validate, plan and apply.
5. The post-deploy script installs ArgoCD and applies the root app, and ArgoCD deploys the rest.

The pipeline logic lives in a separate repo of reusable workflows, [Fah7m/github-workflows](https://github.com/Fah7m/github-workflows). The workflows here only call them.

## Components

| Component | What it does | Why it's here |
| --- | --- | --- |
| AWS Load Balancer Controller | Creates the NLB for Traefik's service | The load balancer is managed from Kubernetes |
| Traefik | Routes traffic by hostname and terminates TLS | One load balancer serves the app, Grafana and ArgoCD |
| cert-manager | Gets Let's Encrypt certificates using DNS-01 | Certificates are issued and renewed automatically |
| ExternalDNS | Creates and removes Route 53 records from ingresses | No manual DNS changes when a cluster is rebuilt |
| EBS CSI driver | Provisions gp3 volumes | Redis, Prometheus and Grafana need persistent storage |
| ArgoCD | Syncs the cluster with this repo, using an app-of-apps setup | Git is the source of truth, and drift is corrected |
| Prometheus and Grafana | Collect metrics and show them on dashboards | Visibility of the cluster and its workloads |
| `post-deploy.sh` | Sets the VPC ID for the load balancer controller, creates the Grafana secret, installs ArgoCD and applies the root app | Covers the steps between a new cluster and ArgoCD taking over |
| `pre-destroy.sh` | Removes the apps, DNS records, volumes and load balancers in order | Terraform doesn't track these, and leftovers can block the VPC from being deleted |

ArgoCD sync waves control the install order: cert-manager first, then the other controllers, then the apps.

## Repo structure

```text
.
├── .github/workflows/   # Provision, destroy and image push workflows
├── app/                 # Podinfo source and Dockerfile
├── argocd/
│   ├── roots/           # Root app for each environment
│   ├── apps/            # Chart that defines the ArgoCD applications
│   ├── base/            # Shared Kubernetes manifests
│   ├── overlays/        # Dev and prod changes to the base
│   └── values/          # Helm values: common, dev and prod
├── images/              # Diagram and screenshots
└── infra/
    ├── env/             # Terragrunt config for dev and prod
    ├── modules/         # vpc, eks, irsa and addons modules
    └── scripts/         # Post-deploy and pre-destroy scripts
```

## Deploy and destroy

### Prerequisites

These need to exist before the first run:

- S3 buckets for the Terraform state
- An ECR repository
- A Route 53 hosted zone for each environment, delegated from the domain's DNS provider
- IAM roles that GitHub Actions can assume through OIDC. The infrastructure role must also be listed as a cluster admin so the scripts can use `kubectl`.
- GitHub environments named `dev` and `prod`, with a required reviewer on `prod`
- The secrets and parameters below

| GitHub secret | Used for |
| --- | --- |
| `AWS_REGION` | Region for all workflows |
| `AWS_INFRA_ROLE` | Role for provisioning and destroying, set as an environment secret in both `dev` and `prod` |
| `AWS_ROLE_ARN` | Role for pushing images |
| `ECR_REPOSITORY` | Name of the image repository |

| SSM parameter | Used for |
| --- | --- |
| `/eks/dev/route53_zone_arn` | Dev hosted zone |
| `/eks/prod/route53_zone_arn` | Prod hosted zone |
| `/eks/prod/cluster_admins` | Comma-separated IAM ARNs with cluster admin access, used by both environments |
| `/eks/prod/grafana/admin-password` | Grafana admin password, used by both environments |
| `/eks/prod/argocd/admin-password` | ArgoCD admin password, used by both environments |

If you fork this, also replace the account ID, domains, hosted zone IDs, repo URL and Let's Encrypt email in `argocd/`, the bucket name in `infra/terragrunt.hcl`, and the zone IDs in `pre-destroy.sh`.

### Deploy

1. Go to **Actions > Provision cluster > Run workflow**.
2. Choose `dev` or `prod` for `env` ([screenshot](#deploy-input)).
3. For prod, approve the run when it pauses at the gate.

| | Dev | Prod |
| --- | --- | --- |
| App | `dev.fahim-dev.com` | `app.fahim-dev.com` |
| ArgoCD | `argocd.dev.fahim-dev.com` | `argocd.app.fahim-dev.com` |
| Grafana | `grafana.dev.fahim-dev.com` | `grafana.app.fahim-dev.com` |
| Podinfo replicas | 1 frontend, 1 backend | 2 frontend, 2 backend |
| Certificates | Let's Encrypt staging | Let's Encrypt production |

The URLs only work while that environment is up. Dev uses staging certificates, so browsers show a warning.

### Destroy

1. Go to **Actions > Destroy cluster > Run workflow**.
2. Type the environment name in `destroy` to confirm ([screenshot](#destroy-confirmation)).
3. Choose the same environment for `env`. The run fails if the two don't match.
4. For prod, approve the run at the gate.

The pre-destroy script cleans up what Kubernetes created in AWS, then Terragrunt destroys the infrastructure.

## Security decisions

- **OIDC instead of access keys:** GitHub Actions assumes IAM roles with short-lived credentials, so no AWS keys are stored in GitHub.
- **A separate IAM role for each controller:** each role can only be assumed by its own service account (IRSA). The cert-manager and ExternalDNS roles can only change records in their environment's hosted zone.
- **SSM and KMS for secrets:** the admin passwords are read from SSM Parameter Store at deploy time and never committed. A KMS key with rotation enabled encrypts Kubernetes secrets in etcd.
- **Approval gate:** prod runs need a reviewer's approval, for both deploy and destroy, and can only run from `main` ([screenshot](#prod-approval-gate)).
- **Pinned actions:** the Terragrunt and Trivy actions are pinned to a commit SHA. The other actions use version tags, and the reusable workflows are called by release tag.
- **Locked-down pods:** podinfo runs as non-root with a read-only filesystem on a distroless image. A network policy only lets the backend reach Redis.
- **Private networking:** nodes have no public IPs, and they reach ECR, S3, STS and CloudWatch Logs through VPC endpoints.

## Screenshots

### Podinfo

![Podinfo frontend](images/podinfo-frontend.png)

### ArgoCD

![Healthy ArgoCD applications](images/argocd-healthy-apps.png)

### Grafana

![Grafana cluster dashboard](images/grafana-dashboard.png)

### GitHub environments

Dev and prod each have their own protection rules and infrastructure role secret.

![Dev and prod environments in GitHub](images/environments.png)

### Prod approval gate

Prod needs a reviewer's approval and only accepts runs from `main`.

![Prod environment protection rules](images/approval%20gate.png)

### Deploy input

The provision workflow asks which environment to deploy.

![Provision workflow with the environment dropdown](images/apply-gate.png)

### Destroy confirmation

The destroy workflow only continues if the typed name matches the selected environment.

![Destroy workflow with the confirmation field](images/destroy-gate.png)

### Pipeline runs

Runs are listed in the [Actions tab](https://github.com/Fah7m/PodInfo-EKS-deployment/actions).

## Known limits and next steps

- **Alertmanager isn't working yet.** In the Helm values, `receivers` is nested under `route` when it should sit beside it, so the config is invalid. The next step is to fix that and add a real receiver, as the current one discards alerts.
- **CI commits the VPC ID to `main`.** Each new cluster gets a new VPC ID, and the post-deploy script pushes it to the load balancer controller's values so ArgoCD can read it. This means the pipeline needs write access to the repo. I plan to move this out of CI so that access can be removed.
- **Image tags are updated by hand.** The next step is to automate this after a successful push to ECR.

## Credits

The app is [podinfo](https://github.com/stefanprodan/podinfo) by Stefan Prodan, under the [Apache 2.0 licence](app/LICENSE).
