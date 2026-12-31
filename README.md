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
- [What I enjoyed](#what-i-enjoyed)
- [Issues I faced](#issues-i-faced)
- [How to replicate this project](#how-to-replicate-this-project)

## Overview

This project runs podinfo on Amazon EKS, with separate dev and prod environments. Terraform and Terragrunt build the infrastructure, GitHub Actions runs the pipelines, and ArgoCD deploys everything inside the cluster from this repo.

### What podinfo does

Podinfo is a small web app written in Go that shows good practices for running microservices on Kubernetes. It has a simple web page that shows the version and which pod served the request, and an API with health checks, Prometheus metrics and a Redis cache.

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

To run this in your own AWS account, follow [How to replicate this project](#how-to-replicate-this-project) first.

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

## What I enjoyed

- **Seeing it all come together.** After the initial setup, one workflow run builds a running cluster with DNS, certificates, monitoring and the app.
- **Working with GitOps.** Once ArgoCD was in place, I could change the cluster by committing to the repo and watching it sync.
- **Learning how the pieces connect.** Following a request from DNS to the load balancer, Traefik, the app and Redis helped me understand what each part does.
- **Building it like a production project.** Adding approval gates, reusable workflows and separate environments made it feel closer to how a real team works.

## Issues I faced

### Installing the controllers

I had to work out what the scripts should install and what ArgoCD should install. ArgoCD can't deploy anything until it exists, and some controllers need values that are only known once the cluster is up, such as the VPC ID.

**How I solved it:** `post-deploy.sh` only does what has to happen first. It sets the VPC ID, creates the Grafana secret, installs ArgoCD and applies the root app. ArgoCD then installs the controllers, using sync waves to get the order right.

### Understanding how the manifests wire together

It took time to see how the frontend, backend and Redis find each other, as the links are spread across several files.

**How I solved it:** I traced each connection. The ingress points to the frontend service, and services find their pods through matching labels. The frontend finds the backend through `PODINFO_BACKEND_URL`, and the backend finds Redis through `PODINFO_CACHE_SERVER`.

### Folder structure and a golden path

I wanted every app to follow the same pattern, so that adding a new one is predictable and nothing is copied between environments.

**How I solved it:** each app has an ArgoCD application in `argocd/apps`. My own manifests use a shared `base` with an overlay for each environment, and Helm charts use `common` values plus a small file for dev or prod.

### Running two environments

Dev and prod needed to share code but stay separate where it matters.

**How I solved it:** both use the same Terraform modules, but each has its own state bucket, VPC, cluster, IAM roles, hosted zone and GitHub environment. Dev also runs fewer replicas and uses Let's Encrypt staging certificates.

### Using Terragrunt for the first time

I had to learn how Terragrunt sits on top of Terraform, and how modules pass values to each other when each has its own state.

**How I solved it:** a root `terragrunt.hcl` generates the backend and provider for every module. `dependency` blocks pass outputs between them, such as subnet IDs from the VPC to EKS. Mock outputs let validate and plan run before the real resources exist.

### Knowing what an EKS cluster needs

A working cluster needs much more than the cluster resource itself.

**How I solved it:** I built the EKS module piece by piece: IAM roles for the cluster and nodes, a managed node group, a KMS key for secrets, access entries for admins, and an OIDC provider so that pods can assume IAM roles. The networking and storage add-ons have their own module, as they depend on those IAM roles.

### Working out where Helm fits in

Helm, Kustomize and ArgoCD overlap, so it wasn't obvious which should do what.

**How I solved it:** each has a clear job:

- The post-deploy script uses Helm once, to install ArgoCD.
- ArgoCD uses Helm charts for third-party tools such as Traefik and cert-manager.
- `argocd/apps` is a small Helm chart of its own, which sets the environment for every application.
- Kustomize handles the manifests I wrote myself.

### Making it production grade

I wanted to follow the practices a real team would use, not just get a cluster running.

**How I solved it:** I added an approval gate for prod, a typed confirmation for destroy, OIDC instead of stored AWS keys, image and Terraform scanning, and reusable workflows in a separate repo. Getting OIDC to work through the reusable workflows took several attempts.

## How to replicate this project

### Prerequisites

- An AWS account and a domain you own
- An S3 bucket for the Terraform state, one for each environment
- An ECR repository for the image
- A Route 53 hosted zone for each environment, with its NS records added at your domain provider. Only use these zones for this project.
- GitHub added as an OIDC provider in AWS IAM
- An IAM role for each environment that can create the infrastructure, with a maximum session of at least 2 hours
- An IAM role that can push images to ECR
- GitHub environments called `dev` and `prod`, with a required reviewer on `prod`

### GitHub secrets

| Secret | Value |
| --- | --- |
| `AWS_REGION` | Your AWS region |
| `AWS_ROLE_ARN` | ARN of the role that pushes images |
| `ECR_REPOSITORY` | Name of your ECR repository |
| `AWS_INFRA_ROLE` | ARN of the infrastructure role. Add this to each GitHub environment. |

### SSM parameters

Dev and prod share the last three.

| Parameter | Type | Value |
| --- | --- | --- |
| `/eks/dev/route53_zone_arn` | String | ARN of the dev hosted zone |
| `/eks/prod/route53_zone_arn` | String | ARN of the prod hosted zone |
| `/eks/prod/cluster_admins` | String | ARNs of the infrastructure roles and your own IAM user, separated by commas |
| `/eks/prod/grafana/admin-password` | SecureString | Grafana password |
| `/eks/prod/argocd/admin-password` | SecureString | ArgoCD password |

### Values to change

| Value | Where |
| --- | --- |
| AWS account ID | `backend.yaml` and `frontend.yaml` in `argocd/base`, and the role ARNs in `argocd/values/dev` and `argocd/values/prod` |
| Domain names | `argocd/base/podinfo-frontend/ingress.yaml`, `argocd/overlays/dev/podinfo-frontend`, `argocd/values/dev` and `argocd/values/prod` |
| Hosted zone IDs | `argocd/base/cert-manager-configs`, `argocd/overlays/dev/cert-manager-configs` and `infra/scripts/pre-destroy.sh` |
| Let's Encrypt email | `argocd/base/cert-manager-configs/clusterissuer.yaml` |
| Repo URL | `argocd/apps/values.yaml` and `argocd/roots` |
| State bucket name | `infra/terragrunt.hcl`, and `env` in each `env.hcl` |
| Region, if not `eu-west-2` | Everywhere it appears in `argocd` and `infra` |

The VPC ID doesn't need changing, as the post-deploy script updates it.

### Steps

1. Fork the repo and set up everything above.
2. Push your changes to `main`.
3. Run the **ECR Push** workflow to build the image.
4. Put the new image tag in `backend.yaml` and `frontend.yaml`, then push again.
5. Run the **Provision cluster** workflow and choose `dev`.
6. Log in to ArgoCD with the username `admin` and check the apps are healthy.
7. Run the **Destroy cluster** workflow when you're finished.
