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

> [!WARNING]
> This creates paid AWS resources, including an EKS cluster, four `m7i-flex.large` nodes, two NAT gateways and a load balancer for each environment. Destroy the environment when you're done, and check in AWS that the cluster has gone.

You'll need an AWS account, a domain you control, a GitHub account and the AWS CLI. You can set up only dev or only prod, but the SSM parameters under `/eks/prod/` marked "both" are needed either way.

### 1. Fork the repo

1. Fork this repo and enable Actions on the fork. Keep it public, or give ArgoCD credentials to read it.
2. Optionally, fork [Fah7m/github-workflows](https://github.com/Fah7m/github-workflows) too. If you do, update the `uses:` lines in `.github/workflows/`.
3. If you protect `main`, allow GitHub Actions to push to it. The post-deploy script commits the new VPC ID there.

### 2. Create the AWS resources

Terraform doesn't create these, so they need to exist first:

- **State buckets:** one private S3 bucket for each environment, with versioning on. Bucket names are globally unique, so you'll need your own.
- **ECR repository:** a private repository, such as `podinfo/app`.
- **Route 53 hosted zones:** one for each environment, such as `dev.example.com` and `app.example.com`. Add each zone's NS records at your DNS provider. Use these zones only for this project, because the destroy script waits until all their A, CNAME and TXT records are gone.

### 3. Create the IAM roles for GitHub Actions

Add GitHub as an OIDC identity provider in IAM, with the URL `https://token.actions.githubusercontent.com` and the audience `sts.amazonaws.com`. Then create these roles:

| Role | Needs access to | Trusted subject |
| --- | --- | --- |
| Infrastructure role, one for each environment | VPC and EC2, EKS, IAM, KMS, load balancers, Route 53, the SSM parameters and the state bucket | `repo:<owner>/<repo>:environment:<dev or prod>` |
| Image push role | Pushing to the ECR repository | `repo:<owner>/<repo>:ref:refs/heads/main` |

Set the maximum session duration on the infrastructure roles to at least two hours, as the workflows ask for that. If AWS rejects the login, check the subject format in [GitHub's OIDC docs](https://docs.github.com/en/actions/concepts/security/openid-connect).

You don't need to create the roles used by the controllers. Terraform does that.

### 4. Add the SSM parameters

| Parameter | Type | Value | Used by |
| --- | --- | --- | --- |
| `/eks/dev/route53_zone_arn` | String | `arn:aws:route53:::hostedzone/<dev zone ID>` | Dev |
| `/eks/prod/route53_zone_arn` | String | `arn:aws:route53:::hostedzone/<prod zone ID>` | Prod |
| `/eks/prod/cluster_admins` | String | Comma-separated IAM ARNs, with no spaces. Include the infrastructure roles and your own IAM user or role. | Both |
| `/eks/prod/grafana/admin-password` | SecureString | A password for Grafana | Both |
| `/eks/prod/argocd/admin-password` | SecureString | A password for ArgoCD | Both |

### 5. Set up GitHub environments and secrets

Create two environments named `dev` and `prod`. On `prod`, add a required reviewer and only allow the `main` branch.

| Secret | Where | Value |
| --- | --- | --- |
| `AWS_INFRA_ROLE` | Each environment | ARN of that environment's infrastructure role |
| `AWS_ROLE_ARN` | Repository | ARN of the image push role |
| `AWS_REGION` | Repository | Your AWS region |
| `ECR_REPOSITORY` | Repository | ECR repository name, such as `podinfo/app` |

### 6. Replace the hardcoded values

| Value | Where to change it |
| --- | --- |
| AWS account ID | The image in `argocd/base/podinfo-backend/backend.yaml` and `argocd/base/podinfo-frontend/frontend.yaml`, and the role ARNs in `aws-load-balancer-controller.yaml`, `cert-manager.yaml` and `external-dns.yaml` under `argocd/values/dev` and `argocd/values/prod` |
| Repo URL | `argocd/apps/values.yaml`, `argocd/roots/dev.yaml` and `argocd/roots/prod.yaml` |
| Domains | `argocd/base/podinfo-frontend/ingress.yaml`, `argocd/overlays/dev/podinfo-frontend/kustomization.yaml`, and `argocd.yaml`, `external-dns.yaml` and `kube-prometheus-stack.yaml` under `argocd/values/dev` and `argocd/values/prod` |
| Hosted zone IDs | `argocd/base/cert-manager-configs/clusterissuer.yaml` (prod), `argocd/overlays/dev/cert-manager-configs/kustomization.yaml` (dev) and `infra/scripts/pre-destroy.sh` (both) |
| Let's Encrypt email | `argocd/base/cert-manager-configs/clusterissuer.yaml` |
| State bucket names | `bucket` in `infra/terragrunt.hcl`. It ends with the `env` value from each `env.hcl`, which is `devv` for dev. |

- **VPC IDs:** leave these alone. The post-deploy script updates them.
- **Region:** if you don't use `eu-west-2`, search for it in `argocd/` and `infra/` and replace it everywhere, including the availability zones in each `env.hcl`.
- **Project name:** keep `project_name` as `eks` if you can. The cluster and role names are built from it, and the scripts and Helm values expect those names.
- **EKS version:** check that `eks_version` in each `env.hcl` is still in standard support, as older versions cost more. The add-on versions there need to match it.

To check that you haven't missed anything, run this from the repo root. It should only return the `uses:` lines, if you kept my workflows repo:

```bash
git grep -niE "317990169619|fahim|fah7m|Z02290411JA35JCBMQUUJ|Z02493523BQMHQ5HFY4SM" -- argocd infra .github
```

### 7. Build the image

1. Push your changes to `main`.
2. Run the **ECR Push** workflow from the Actions tab.
3. Copy the new image tag, which is the full commit SHA, into `backend.yaml` and `frontend.yaml`, then push again.

### 8. Deploy

1. Run **Provision cluster** as described in [Deploy](#deploy), starting with dev.
2. Connect to the cluster and check that the applications are synced and healthy:

   ```bash
   aws eks update-kubeconfig --name eks-dev-eks-cluster --region eu-west-2
   kubectl get applications -n argocd
   ```

3. Open the app, ArgoCD and Grafana on your own domains. The username for both ArgoCD and Grafana is `admin`, and the passwords are the ones you stored in SSM.

Alertmanager needs a fix before it will work: in `argocd/values/common/kube-prometheus-stack.yaml`, move `receivers` out of `route` so that they sit at the same level.

When you're finished, follow [Destroy](#destroy).
