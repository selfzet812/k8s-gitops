# Kubernetes GitOps & Helm Charts (`k8s-gitops`)

Multi-application GitOps infrastructure repository managing custom **Helm charts** for Kubernetes workloads (starting with **[FlowBoard](https://github.com/selfzet812/flowboard)** — Django 5 + Gunicorn + PostgreSQL 18) using **Argo CD**, **Argo CD Image Updater**, **External Secrets Operator (AWS SSM)**, and **Traefik**.

Designed around the **Pull-GitOps model**: application source code and CI live in a separate repository, zero plaintext secrets are stored in Git, and new immutable container builds (`sha-*`) are automatically written back to `charts/flowboard/values.yaml` and rolled out via ordered Argo CD Sync Waves.

---

## Architecture

```mermaid
flowchart LR
    subgraph CI["Application CI (selfzet812/flowboard)"]
        PUSH["git push main"] --> GHA["GitHub Actions<br/>ruff · unit · PG18 integration · pip-audit · buildx"]
        GHA --> GHCR[("GHCR<br/>ghcr.io/selfzet812/flowboard:sha-*")]
    end

    subgraph K8S["Kubernetes Cluster (AWS EC2)"]
        IU["Argo CD Image Updater"] -- "1. Polls newest sha-* build" --> GHCR
        IU -- "2. Commits app.image.tag to values.yaml" --> REPO[("GitOps Repo<br/>charts/flowboard")]
        ARGO["Argo CD Controller"] -- "3. Renders Helm & applies Sync Waves" --> REPO
        ESO["External Secrets Operator"] -- "Syncs KMS SecureStrings" --> SSM[("AWS SSM Parameter Store<br/>eu-central-1")]
        TRAEFIK["Traefik Ingress"] --> SVC["Service: service-app (:80)"]
        SVC --> APP["Deployment: my-app<br/>2x Gunicorn Pods (:8000)"]
        JOB["Job: migration-jb<br/>Sync Wave 1"] --> PG[("StatefulSet: postgres:18<br/>Headless Service (:5432)")]
        APP --> PG
    end
```

### Core Stack

- **Packaging:** Custom Helm v3 chart (`charts/flowboard`) with conditional sub-components (`postgres.enabled`, `migrations.enabled`, `externalSecret.enabled`, `ingress.enabled`) and `checksum/config` pod rollover annotations.
- **GitOps & Continuous Delivery:** **Argo CD** (`automated` sync, `prune`, `selfHeal`) + **Argo CD Image Updater** (`newest-build` strategy writing back directly to `helmvalues:values.yaml`).
- **Secrets Management:** **External Secrets Operator (ESO)** backed by **AWS Systems Manager (SSM) Parameter Store** (`SecureString` / KMS).
- **Ingress:** **Traefik** (`networking.k8s.io/v1`).
- **Stateful Storage:** **PostgreSQL 18** `StatefulSet` running as non-root (`999:999`), pinned to a dedicated storage node via `requiredDuringSchedulingIgnoredDuringExecution` `nodeAffinity`.

---

## Repository Structure

```text
.
├── README.md
└── charts/
    └── flowboard/
        ├── Chart.yaml
        ├── values.yaml
        └── templates/
            ├── _helpers.tpl                 # Shared application and database selector labels
            ├── external-secret.yaml         # Wave -1: AWS SSM -> Kubernetes Secret (devops-secret-01)
            ├── configmap.yaml               # Wave  0: Non-sensitive environment configuration
            ├── postgres-pv.yaml             # Wave  0: PersistentVolume (Retain policy)
            ├── postgres-pvc.yaml            # Wave  0: PersistentVolumeClaim bound via label selector
            ├── postgres-service.yaml        # Wave  0: Headless Service (clusterIP: None) for stable DNS
            ├── postgres-statefulset.yaml    # Wave  0: PostgreSQL 18 StatefulSet with nodeAffinity
            ├── service.yaml                 # Wave  0: ClusterIP Service (80 -> 8000)
            ├── ingress.yaml                 # Wave  0: Traefik Ingress route
            ├── migration-job.yaml           # Wave  1: Pre-rollout Django DB migration Job hook
            └── deployment.yaml              # Wave  2: Gunicorn Deployment (maxUnavailable: 0, maxSurge: 1)
```

---

## Rollout Ordering (Argo CD Sync Waves)

To prevent race conditions where application pods or schema migrations start before secrets or database storage are ready, resources are sequenced across four waves:

| Wave | Template | Kind | Purpose |
| :---: | :--- | :--- | :--- |
| **`-1`** | `external-secret.yaml` | `ExternalSecret` | Pulls `/flowboard/db_password` and `/flowboard/django_secret_key` from AWS SSM and materializes `Secret/devops-secret-01` first. |
| **`0`** | `configmap.yaml`, `postgres-*.yaml`, `service.yaml`, `ingress.yaml` | `ConfigMap`, `PV`, `PVC`, `Service`, `StatefulSet`, `Ingress` | Provisions runtime configuration, persistent database storage, PostgreSQL 18 instance, and internal/external networking. |
| **`1`** | `migration-job.yaml` | `Job` (`Sync` hook) | Executes `python manage.py migrate --noinput` against the new image tag (`BeforeHookCreation` cleanup policy). |
| **`2`** | `deployment.yaml` | `Deployment` | Performs a zero-downtime `RollingUpdate` (`maxUnavailable: 0`, `maxSurge: 1`) of Gunicorn pods only after migrations succeed. |

---

## Key `values.yaml` Parameters

| Parameter | Default | Description |
| :--- | :--- | :--- |
| `app.replicaCount` | `2` | Number of Gunicorn application replicas |
| `app.image.repository` | `ghcr.io/selfzet812/flowboard` | Container image repository in GHCR |
| `app.image.tag` | `"sha-99f72b4"` | Immutable Git SHA image tag (managed by Argo CD Image Updater) |
| `app.imagePullSecret` | `ghcr-login-secret` | Kubernetes `docker-registry` secret for private GHCR pulls |
| `ingress.enabled` | `true` | Enables `Ingress` manifest rendering |
| `ingress.className` | `traefik` | Target Ingress controller class |
| `externalSecret.enabled` | `true` | Enables AWS SSM `ExternalSecret` sync |
| `externalSecret.clusterSecretStoreName` | `aws-ssm-store` | Name of the ESO `ClusterSecretStore` |
| `migrations.enabled` | `true` | Runs Django schema migration `Job` on Wave `1` |
| `postgres.enabled` | `true` | Deploys in-cluster PostgreSQL `StatefulSet` (set `false` when using AWS RDS) |

---

## Cluster Prerequisites

### 1. Storage Node Labeling (`nodeAffinity` + `hostPath`)

Because the local volume uses `ReadWriteOnce` host storage, `postgres-0` is strictly pinned to a designated worker node:

```bash
# 1. Label the target database worker node:
kubectl label nodes <WORKER_NODE_NAME> topology.kubernetes.io/forAffinity=postgres

# 2. On that worker node, prepare the data directory for UID/GID 999 (postgres):
sudo mkdir -p /mnt/data
sudo chown -R 999:999 /mnt/data
sudo chmod 700 /mnt/data
```

### 2. AWS SSM Parameter Store & External Secrets Operator

1. Create `SecureString` parameters in **AWS SSM Parameter Store** (`eu-central-1`):
   - `/flowboard/db_password`
   - `/flowboard/django_secret_key`
2. Attach an IAM Instance Profile with `AmazonSSMReadOnlyAccess` to worker nodes (with IMDSv2 hop limit set to `2`) and configure `ClusterSecretStore/aws-ssm-store`.
3. Create the GHCR pull secret in the target namespace:
   ```bash
   kubectl create namespace devops-project
   kubectl create secret docker-registry ghcr-login-secret \
     --namespace=devops-project \
     --docker-server=ghcr.io \
     --docker-username=selfzet812 \
     --docker-password=<GITHUB_PAT_READ_PACKAGES>
   ```

### 3. Argo CD `Application` & `ImageUpdater`

Point Argo CD at `charts/flowboard` and configure `Argo CD Image Updater` (`v1alpha1`) to write new `sha-*` tags back to `values.yaml`:

```yaml
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: flowboard
  namespace: argocd
spec:
  project: default
  source:
    repoURL: https://github.com/selfzet812/k8s-gitops.git
    targetRevision: main
    path: charts/flowboard
    helm:
      releaseName: flowboard
      valueFiles:
        - values.yaml
  destination:
    server: https://kubernetes.default.svc
    namespace: devops-project
  syncPolicy:
    automated:
      prune: true
      selfHeal: true
    syncOptions:
      - CreateNamespace=true
```

```yaml
apiVersion: argocd-image-updater.argoproj.io/v1alpha1
kind: ImageUpdater
metadata:
  name: flowboard-updater
  namespace: argocd
spec:
  applicationRefs:
    - namePattern: "flowboard"
      writeBackConfig:
        method: "git"
        gitConfig:
          branch: "main"
          writeBackTarget: "helmvalues:values.yaml"
      images:
        - alias: "app"
          imageName: "ghcr.io/selfzet812/flowboard"
          commonUpdateSettings:
            updateStrategy: "newest-build"
            allowTags: "regexp:^sha-[0-9a-f]+$"
          manifestTargets:
            helm:
              name: "app.image.repository"
              tag: "app.image.tag"
```

---

## Local Validation & Verification

```bash
# 1. Lint Helm chart syntax and templates:
helm lint ./charts/flowboard

# 2. Render full Kubernetes manifests locally prior to commit:
helm template flowboard ./charts/flowboard --namespace devops-project

# 3. Verify image tag override rendering across Deployment and Migration Job:
helm template flowboard ./charts/flowboard --namespace devops-project \
  --set app.image.tag=sha-test123 | grep "image:"

# 4. Inspect live resources in the cluster:
kubectl get externalsecret,secret,pods,pvc,svc,ingress -n devops-project -o wide
```
