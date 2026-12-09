# HS-Fulda NetLab OpenStack RKE2 Full Application Stack Example

This example deploys a **complete application stack** on an RKE2 Kubernetes cluster on OpenStack: a GitOps-controlled demo application (calendar-app) plus observability (metrics and logs), suitable as a "cloud service" reference for the studies.

Compared to the minimal [`examples/hs-fulda`](../hs-fulda) cluster, this example uses **3 workers** and **larger volumes** (see [Sizing](#sizing)), and auto-deploys the application stack via RKE2's [manifest auto-deployment](https://docs.rke2.io/advanced#auto-deploying-manifests).

## What gets deployed

- RKE2 cluster: 1 server + 3 agents, flavor `m1.medium`, Ubuntu 26.04
- Deployed automatically by the module from its own templates: OpenStack cloud controller manager, Cinder CSI driver (storage classes `csi-cinder-retain` / `csi-cinder-delete`), Velero with etcd backups
- Deployed from this example's `manifests/` folder:
  - **Argo CD** (`argocd.yaml`): chart `argo-cd` 10.20.6, `LoadBalancer` service, plus `argocd-apps` deploying the **calendar-app** (app-of-apps from [hsfulda-gitops-demo](https://github.com/srieger1/hsfulda-gitops-demo), incl. MariaDB with an 8Gi Cinder PVC)
  - **kube-prometheus-stack** (`monitoring.yaml`): Prometheus with `retention: 2d`, Grafana with `LoadBalancer` service and Loki as second data source
  - **Loki + Grafana Alloy** (`logging.yaml`): log storage (48h retention) and log shipping
  - **VolumeSnapshotClass** (`csi-cinder-snapclass.yaml`)

## Usage

### Requirements

Same as [`examples/hs-fulda`](../hs-fulda): kubectl, OpenTofu, `yq`, SSH key under `~/.ssh`.

### Step 1: Configure OpenTofu Variables

Create a `tofu.tfvars` file with your OpenStack credentials (do not commit it):

```hcl
project  = "CloudServ<nr>"
username = "CloudServ<nr>"
password = "<your-password>"
```

### Step 2: Initialize and Apply

```sh
tofu init
tofu apply
```

### Step 3: Access

The kubeconfig is written to `<cluster-name>.rke2.yaml` in this folder and set to mode `0644`.

```sh
# Argo CD admin password (username: admin)
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath="{.data.password}" | base64 -d
# remember to change the admin password and delete the initial secret after login

# Grafana admin password (username: admin)
kubectl -n monitoring get secret kube-prometheus-stack-grafana -o jsonpath="{.data.admin-password}" | base64 -d

# LoadBalancer services: Argo CD server, Grafana, and the calendar-app itself
kubectl get svc -A | grep LoadBalancer
```

## Backups

Two backup mechanisms are configured out of the box:

- **RKE2 etcd snapshots** (`backup_schedule = "0 6 1 * *"`, `backup_retention = 20`): automatic etcd snapshot on the control plane node, monthly at 6:00, 20 snapshots retained (see `/var/lib/rancher/rke2/server/db/snapshots`).
- **Velero** (deployed automatically by the module, `ff_native_backup = true` creates the object store buckets): ad-hoc backups of cluster resources and persistent volumes to the project's object store.

## Sizing

This example deliberately uses bigger volumes than the minimal example, based on measured disk usage of the full stack:

| Volume | Size | Rationale |
|--------|------|-----------|
| Boot volume | 10 GB | Ubuntu 26.04 plus apt cache needs ~3.1 GB; 6 GB ran at ~80% and is too tight for unattended-upgrades |
| RKE2 volume | 16 GB | Container images of the full stack alone take ~5 GB; kubelet evicts pods at ~85% disk usage (DiskPressure) |
| Prometheus PVC | 8 Gi | TSDB grows ~30 MB/h with 2d retention |

The Prometheus TSDB uses a dedicated Cinder PVC (`storageSpec` in `manifests/monitoring.yaml`). It previously ran on an `emptyDir` on the node disk, which filled the RKE2 volume within days and repeatedly caused `DiskPressure` evictions. Loki still uses an `emptyDir` by design (48h retention, lab data is ephemeral).

> [!NOTE]
> Both this example and [`examples/hs-fulda`](../hs-fulda) name the cluster `<project>-k8s`. They **cannot run in parallel with the same project credentials**. To switch examples, tear down the current cluster first:
>
> ```sh
> python3 cleanup.py   # lists and deletes all OpenStack resources of the cluster
> rm tofu.tfstate tofu.tfstate.backup
> ```

## Cleanup

```sh
python3 cleanup.py     # list, confirm, delete (--dry-run / --yes available)
rm tofu.tfstate tofu.tfstate.backup
```

Note that the storage class `csi-cinder-retain` keeps Cinder volumes behind after PVC deletion (etcd backups, Prometheus TSDB, MariaDB data). `cleanup.py` deletes them explicitly as part of the teardown.
