# Student-App: CI/CD Pipeline to AWS EKS

A Flask + PostgreSQL student management app, deployed automatically to Amazon EKS via
GitHub Actions, ECR, and Helm — with CloudWatch Container Insights monitoring.

This README doubles as a **learning log**. Beyond "how to run it," it documents the real
issues hit while building this pipeline and how each was diagnosed and fixed — useful if
you're learning AWS/Kubernetes/CI-CD and want to see what actually goes wrong in practice,
not just the happy path.

---

## Architecture

```
Developer pushes to main
        │
        ▼
GitHub Actions (OIDC auth, no stored AWS keys)
        │
        ├─► Build Docker image
        ├─► Push to Amazon ECR
        ├─► aws eks update-kubeconfig
        └─► helm upgrade --install
                │
                ▼
        Amazon EKS Cluster
        ├── student-app pods (Flask)
        ├── student-app-postgres pod (PostgreSQL 16)
        └── CloudWatch Container Insights (cloudwatch-agent daemonset)
                │
                ▼
        Amazon CloudWatch (metrics dashboard)
```

## Repo structure

```
Student-App/
├── .github/workflows/build-deploy.yml   # CI/CD pipeline definition
├── helm/student-app/
│   ├── Chart.yaml
│   ├── values.yaml                      # port, probes, replicas, DB config
│   └── templates/
│       ├── deployment.yaml              # Flask app
│       ├── service.yaml
│       ├── hpa.yaml                     # autoscaling
│       ├── postgres-deployment.yaml     # in-cluster Postgres
│       ├── postgres-service.yaml
│       └── postgres-secret.yaml
├── templates/index.html                 # Flask's own HTML templates (unrelated to Helm's)
├── app.py
├── Dockerfile
├── docker-compose.yml                   # local dev only
└── requirements.txt
```

---

## One-time AWS setup

### 1. Create the ECR repository
```bash
aws ecr create-repository --repository-name student-app --region ap-south-1
```

### 2. Create the EKS cluster

⚠️ **Free Tier accounts:** use `t3.micro`, not `t3.medium`. Non-free-tier instance types
get rejected outright on restricted accounts (see Troubleshooting #1 below).

```bash
eksctl create cluster \
  --name student-app \
  --region ap-south-1 \
  --nodegroup-name standard-workers \
  --node-type t3.micro \
  --nodes 5 \
  --nodes-min 1 \
  --nodes-max 5 \
  --managed
```

Takes 15-20 minutes. `t3.micro` nodes cap at ~4 pods each (ENI-limited), so this pipeline
needs **at least 5 nodes** to fit the app, database, and CloudWatch monitoring together —
see Troubleshooting #2 for the math.

### 3. Set up GitHub OIDC (no static AWS keys in CI)

Create the OIDC provider:
```bash
aws iam create-open-id-connect-provider \
  --url https://token.actions.githubusercontent.com \
  --client-id-list sts.amazonaws.com \
  --thumbprint-list 6938fd4d98bab03faadb97b34396831e3780aea1
```

Create an IAM role (`github-actions-deploy-role`) with a **custom trust policy**:
```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": {
        "Federated": "arn:aws:iam::<ACCOUNT_ID>:oidc-provider/token.actions.githubusercontent.com"
      },
      "Action": "sts:AssumeRoleWithWebIdentity",
      "Condition": {
        "StringEquals": {
          "token.actions.githubusercontent.com:aud": "sts.amazonaws.com"
        },
        "StringLike": {
          "token.actions.githubusercontent.com:sub": "repo:<GH_OWNER>/<REPO>:ref:refs/heads/main"
        }
      }
    }
  ]
}
```

⚠️ Check the **actual** `sub` claim your account sends before assuming this format is
right — see Troubleshooting #4. Renamed GitHub accounts/repos get suffixed IDs.

Attach permissions:
- `AmazonEC2ContainerRegistryPowerUser` (ECR push/pull)
- An inline policy for `eks:DescribeCluster` and `eks:ListClusters` (the AWS-managed
  `AmazonEKSClusterPolicy` does **not** grant this — see Troubleshooting #5)

### 4. Map the IAM role into cluster RBAC
```bash
eksctl create iamidentitymapping \
  --cluster student-app \
  --region ap-south-1 \
  --arn arn:aws:iam::<ACCOUNT_ID>:role/github-actions-deploy-role \
  --group system:masters \
  --username github-actions
```

### 5. Add the GitHub secret
Repo → **Settings → Secrets and variables → Actions** → new secret `AWS_ROLE_ARN`,
value = the role's ARN.

### 6. Enable CloudWatch Container Insights
```bash
aws eks create-addon \
  --cluster-name student-app \
  --region ap-south-1 \
  --addon-name amazon-cloudwatch-observability
```

### 7. Trim default replica counts to fit tiny nodes
```bash
kubectl scale deployment coredns -n kube-system --replicas=1
kubectl scale deployment metrics-server -n kube-system --replicas=1
```

Push to `main` — the pipeline builds, pushes, and deploys automatically from here.

---

## Troubleshooting journal

Real issues hit while building this, in the order they came up.

### 1. `InvalidParameterCombination: instance type not eligible for Free Tier`
New/restricted AWS accounts are locked to `t2.micro`/`t3.micro` only. Confirmed via the
Auto Scaling Group's **Activity History** tab (EC2 console → Auto Scaling Groups →
your ASG → Activity) — this showed the real rejection reason, which never appeared in
`eksctl`'s own output or CloudFormation events.
**Fix:** use `t3.micro`, or open an AWS Support case to lift the restriction.

### 2. Pods stuck `Pending` — "Too many pods"
`t3.micro` allows only ~4 pods per node (IP-address/ENI limited, not CPU/memory). System
daemonsets (`aws-node`, `kube-proxy`, `cloudwatch-agent`) already claim 3 of those 4 slots
on *every* node, leaving almost no room for actual workloads.
**Fix:** scale out (more small nodes) rather than trying to shrink further. Rough formula:
`usable slots = 4×N − 3×N − (coredns + metrics-server + cloudwatch-controller)`. Solve for
`N` based on how many app/db pods you need to fit.
**Diagnosis tool:** `kubectl describe pod <name>` → Events section shows the scheduler's
exact reason.

### 3. `FailedCreatePodSandBox` — aws-cni couldn't assign an IP
Transient, tied to the same IP/ENI exhaustion as #2. Resolved itself once nodes had free
IP capacity after scaling out.

### 4. OIDC `AssumeRoleWithWebIdentity: Not authorized`
Trust policy, secret, and OIDC provider all *looked* correct individually. The real cause
only showed up in **CloudTrail** (Event history → filter `AssumeRoleWithWebIdentity` →
open the denied event → check `requestParameters`): GitHub was sending a `sub` claim like
`repo:owner@103107589/Repo@1304736781:ref:refs/heads/main` — with numeric ID suffixes —
because the account/repo had been renamed at some point. The trust policy needed the
*exact* suffixed string, not the plain `owner/repo` format most examples show.
**Lesson:** if IAM-side config all checks out, check CloudTrail for the actual request
GitHub sent, rather than re-checking the same policy repeatedly.

### 5. `eks:DescribeCluster` AccessDenied (after OIDC succeeded)
`AmazonEKSClusterPolicy` sounds like it should grant this, but it's meant for the
**cluster's own service role**, not for external callers like CI. Needed an explicit
inline policy granting `eks:DescribeCluster` (scoped to the cluster ARN) and
`eks:ListClusters` (needs `Resource: "*"`, since it's account-level).

### 6. Helm deploy timeout — `context deadline exceeded`
Two separate root causes stacked here:
- **No database in the cluster.** `docker-compose.yml` created a `db` service locally,
  but nothing deployed Postgres to EKS. The app's own retry/fail-fast logic
  (`wait_for_db()`) was working correctly — it just had nothing to connect to.
- **Port mismatch.** The app runs on port `5000`; the Helm chart's `values.yaml` had
  `containerPort: 8080`. Probes also pointed at `/healthz`/`/ready`, which don't exist —
  the app only exposes `/health`.
**Fix:** added `postgres-deployment.yaml` + `postgres-service.yaml` + `postgres-secret.yaml`
to the Helm chart, corrected `containerPort`/probe paths to match the actual app.
**Diagnosis path:** `kubectl get pods` → `kubectl describe pod` (Events) →
`kubectl logs <pod> --previous` (catches the crash traceback from the last failed attempt).

### 7. Same timeout again, after adding Postgres
Adding the Postgres pod meant 3 new pods needed scheduling (2 app + 1 db) — right back
into the "Too many pods" ceiling from #2, just with a higher pod count required.
**Fix:** scaled nodes further (eventually settled on 5 as the minimum that reliably fits
app + Postgres + full CloudWatch monitoring together).

---

## Local development

```bash
docker-compose up
```
Runs the app + Postgres locally without touching AWS at all — useful for iterating on
`app.py` before pushing.

## Cleanup (avoid ongoing AWS charges)

```bash
eksctl delete cluster --name student-app --region ap-south-1
aws ecr delete-repository --repository-name student-app --region ap-south-1 --force
```

`t3.micro` nodes are cheap but not free once Free Tier hours run out, and a running EKS
cluster's NAT gateway bills hourly regardless of usage. Delete when not actively testing.

⚠️ If you ever changed `service.type` to `LoadBalancer` to get a public URL, delete that
Service (`kubectl delete svc student-app -n default`) **before** deleting the cluster —
otherwise the AWS Load Balancer can be orphaned and keep billing separately.

## Notes on production-readiness

This setup is deliberately lightweight for learning/demo purposes. Before using anything
like this for real:
- Postgres uses `emptyDir` storage — **data is lost on pod restart.** Use a proper PVC
  (requires the EBS CSI driver addon) or a managed database (RDS) instead.
- `fluent-bit` (log shipping) was dropped to save pod capacity — only metrics are
  collected, not logs. Re-enable if log visibility matters, on larger nodes.
- The RBAC mapping uses `system:masters` (full admin) for simplicity — scope this down
  to a least-privilege role for anything beyond a personal project.
- DB password is a plain value in `values.yaml` — use a proper secrets manager
  (AWS Secrets Manager, Sealed Secrets, etc.) for anything real.
