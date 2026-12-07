# Kargo + AWS IoT: GitOps rollouts to an IoT device fleet

Progressive delivery for IoT device config on AWS. [Kargo](https://kargo.io) running on **Amazon EKS** promotes a gateway config from Git through `lab → pilot-model-a / pilot-model-b → prod`, and each promotion is delivered to devices as an **AWS IoT Jobs** rollout. Before a config moves to the next stage, a verifier simulates a store outage and checks in **Amazon DynamoDB** that no transaction was lost.

Everything is Terraform, and it costs about $3/day while it's up.

![Architecture: Kargo on Amazon EKS promotes fleet config through AWS IoT Jobs to 9 IoT things, with delivery verified in DynamoDB](images/architecture.svg)

1. A commit to `fleet-config/` on `main` becomes new Freight in the Kargo Warehouse.
2. The Stage's promotion calls `rollout-bridge` over HTTP.
3. The bridge creates an **IoT Job** targeting the Stage's **thing group**, authenticated with **EKS Pod Identity** (no access keys).
4. Each gateway receives the job over **MQTT** with its own **X.509 certificate**, applies it and reports the new revision to its **Device Shadow**. Transactions are published to `stores/<thing>/txn`.
5. An **IoT rule** writes each transaction to **DynamoDB**.
6. Kargo runs the `verify-delivery` AnalysisTemplate as a Kubernetes Job.
7. The verifier checks every shadow, takes a store offline through its shadow, sends 80 transactions and counts them in DynamoDB. If any are missing, the Freight stops there.

## AWS services used

| Service | What it does here | Why this choice |
|---|---|---|
| **Amazon EKS** | Runs Kargo, the bridge, the verifier and the 9 simulated gateways | Standard support only (`upgrade_policy = STANDARD`), so the cluster never bills extended support |
| **Amazon EC2** (Graviton, spot) | One `t4g.large` spot node | arm64 spot is about $0.02/h; images are built for arm64 |
| **EKS Pod Identity** | IAM roles for `rollout-bridge` and `verifier` | No access keys and no OIDC provider to manage, unlike IRSA |
| **AWS IoT Core**: Jobs, thing groups, thing types | Delivers config to devices, one thing group per Kargo Stage | Jobs have staged rollout rates and abort thresholds built in |
| **AWS IoT Core**: MQTT, certificates, policy | Device connectivity, an X.509 cert per thing | One policy for all devices, scoped with `${iot:Connection.Thing.ThingName}` so a device can only touch its own topics |
| **AWS IoT Device Shadow** | Reports `configRevision`, drives the simulated outage | Gives the verifier the state of every device without talking to it directly |
| **AWS IoT rules** | `stores/+/txn` → DynamoDB, errors → CloudWatch Logs | Serverless ingest, no consumer to run |
| **Amazon DynamoDB** | Record of every delivered transaction | On-demand, so it's $0 when idle; TTL cleans up test data |
| **Amazon ECR** | Images for the three services | Lifecycle policy keeps the last 5 |
| **Amazon VPC** | 2 public subnets across 2 AZs | No NAT gateway, which would cost more than the node |
| **AWS IAM** | Cluster, node and workload roles | Each workload role is least-privilege, scoped to IoT and DynamoDB ARNs (see [Contract for the workloads](#contract-for-the-workloads)) |
| **Amazon CloudWatch Logs** | IoT rule error action | Failed writes to DynamoDB don't disappear silently |

Repo layout: `infra/` (Terraform), `services/` (gateway-sim, rollout-bridge, verifier), `deploy/` (their manifests), `kargo/` (pipeline), `fleet-config/` (what gets promoted), `scripts/`.

## What `infra/` creates

| Area | Resources |
|---|---|
| Network | VPC with 2 public subnets and an internet gateway. **No NAT gateway.** |
| EKS | Cluster (standard support only), 1 Graviton spot node (`t4g.large`), add-ons: vpc-cni, kube-proxy, coredns, eks-pod-identity-agent |
| In-cluster | cert-manager, Argo Rollouts (for the AnalysisTemplate CRDs), Kargo. Namespaces `gateways` and `fleet-system` |
| ECR | `fleet-demo/gateway-sim`, `fleet-demo/rollout-bridge`, `fleet-demo/verifier` (keeps the last 5 images) |
| IoT Core | Thing types `gw-model-a`/`gw-model-b`. Thing groups `lab`, `pilot-model-a`, `pilot-model-b`, `prod-model-a`, `prod-model-b`. 9 things, each with its own X.509 cert. One device policy |
| Delivery record | DynamoDB `fleet-demo-transactions` (on-demand, `store_id` + `txn_id`). IoT rule `stores/+/txn` → DynamoDB, with failures logged to CloudWatch |
| IAM (Pod Identity) | `rollout-bridge` role for `fleet-system/rollout-bridge`. `verifier` role for `fleet-demo/verifier` |

### Cost

About **$0.13/hour** while it's up, roughly $3/day:

- EKS control plane: $0.10/h. You can't avoid this one.
- 1 × t4g.large spot node: about $0.02/h.
- 20 GB gp3 and one public IPv4 address: under $0.01/h.
- IoT Core, DynamoDB on-demand, ECR and the CloudWatch logs: cents for the whole demo.

Choices made to keep it cheap:

- No NAT gateway. It would cost more than the node.
- No load balancer. The Kargo UI is reached with port-forward.
- Spot instances on Graviton.
- Pay-per-request DynamoDB.
- `upgrade_policy = STANDARD`, so the cluster never moves into extended support, which bills at $0.60/h.

Run `scripts/down.sh` after every rehearsal.

## Usage

Prerequisites: `terraform >= 1.9`, `aws` CLI with the `labs-dev` profile, `kubectl`, `helm`, `jq`, `yq`, Docker (with buildx).

```bash
cp infra/terraform.tfvars.example infra/terraform.tfvars   # optional
```

```bash
./scripts/up.sh
```

`up.sh` takes about 20 minutes and does three things:

1. **Infra:** `terraform apply`, then writes your kubeconfig.
2. **Services:** `scripts/deploy-services.sh` builds the three images for arm64, pushes them to ECR, and deploys `rollout-bridge` plus one `gateway-sim` Deployment per IoT thing. The verifier image is pushed as `:latest`; Kargo runs it.
3. **Pipeline:** `scripts/kargo-apply.sh` applies `kargo/`, using `origin` as the repo URL. Set `SKIP_KARGO=1` to stop after step 2.

As soon as the pipeline is applied, the Warehouse picks up the newest `fleet-config/` commit and Kargo starts promoting it.

To redeploy the services after a code change, run `./scripts/deploy-services.sh` on its own.

Open the Kargo UI (log in as `admin` with the password `up.sh` prints):

```bash
kubectl -n kargo port-forward svc/kargo-api 8443:443
```

Then go to https://localhost:8443.

Tear down:

```bash
./scripts/down.sh
```

`down.sh` deletes the Kargo Projects first (they have finalizers), then destroys everything. Destroy waits about 5 extra minutes because IoT makes a thing type stay deprecated for that long before it can be deleted.

For the real talk, set `node_capacity_type = "ON_DEMAND"` so a spot interruption can't take the demo down.

## Contract for the workloads

The Terraform sets up the infrastructure and the wiring below. The gateway, bridge and verifier code has to match it.

**Gateways** (`gateways` namespace)

- Each gateway mounts Secret `gw-<thing>`, which has `cert.pem`, `key.pem` and `ca.pem`.
- They read ConfigMap `fleet-env`, which has `IOT_ENDPOINT`, `AWS_REGION`, `TRANSACTIONS_TABLE` and `fleet.json`.
- Each one connects with **MQTT client ID = thing name**. The policy rejects anything else.
- What a device may use:
  - `stores/<thing>/txn`: publish.
  - `stores/<thing>/cmd`: subscribe.
  - `$aws/things/<thing>/shadow/*` and `$aws/things/<thing>/jobs/*`: full access.
- Publish **one message per transaction** with a `txn_id` field. The rule adds `store_id` (taken from the topic) and `received_at`. An optional `expires_at` field (epoch seconds) makes DynamoDB's TTL delete the item.

**Bridge** (`fleet-system/rollout-bridge`)

- IAM: `iot:CreateJob`, `DescribeJob`, `ListJobExecutionsForJob` and `CancelJob`.
- Thing group ARNs are in ConfigMap `fleet-env` under the `thing-groups.json` key.

**Verifier** (`fleet-demo/verifier`, where `fleet-demo` is the Kargo Project namespace)

- `iot:GetThingShadow` and `UpdateThingShadow`.
- `iot:Publish` to `$aws/things/*/shadow/update` and `stores/*/cmd`.
- `iot:ListThingsInThingGroup`.
- `dynamodb:Query` on the transactions table.

Things the Terraform leaves out on purpose:

- The GitHub token. It goes in `kargo/secrets/git-credentials.yaml` (see below). The repo is public, so the token is optional.
- The Kargo pipeline. It lives in `kargo/`.
- The services. Their code is in `services/` and their manifests in `deploy/`.

## The services (`services/`)

**gateway-sim** runs one pod per thing, using the AWS IoT Device SDK over MQTT with its own certificate.
- **Jobs:** it takes queued IoT Jobs, applies `config`, reports `configRevision` to its shadow, and only then marks the job SUCCEEDED.
- **Buffer:** a ring buffer of `bufferLimit` transactions. When it's full, the oldest entry is dropped.
- **Outage:** shadow `desired.offline = true` makes it stop delivering and buffer instead. It stays connected for control messages.
- **Reconnect:** when `offline` goes back to false, it waits `retryIntervalSeconds`, then flushes the buffer one message per transaction.

**rollout-bridge** implements the API described below. It builds the job document from Git at the promoted commit.

**verifier** is the AnalysisTemplate Job. It checks every gateway's shadow revision, then runs the outage test on the sample and checks DynamoDB.

You can run the verifier from your laptop against live AWS:

```bash
AWS_PROFILE=labs-dev AWS_REGION=eu-west-2 EXPECTED_REVISION=<sha> THING_GROUPS=lab TXN_COUNT=80 \
IOT_ENDPOINT=$(terraform -chdir=infra output -raw iot_endpoint) TRANSACTIONS_TABLE=fleet-demo-transactions \
python services/verifier/verifier.py
```

## The Kargo pipeline (`kargo/`)

```
Warehouse fleet-config  (commits to fleet-config/ on main)
        │
       lab ──────────┬──► pilot-model-a ──┐
                     └──► pilot-model-b ──┴──► prod   (availabilityStrategy: All)
```

| File | What it is |
|---|---|
| `00-project.yaml` | The `fleet-demo` Project, plus a ProjectConfig that turns on auto-promotion for every Stage |
| `10-warehouse.yaml` | Watches `main`. Only commits that touch `fleet-config/` produce Freight |
| `20-promotion-task.yaml` | `iot-job-rollout`: `http` POST to the bridge to create the IoT Job, then `http` polling until the job finishes. `failureExpression` fails the promotion as soon as the job is FAILED or CANCELED |
| `30-stages.yaml` | The four Stages. Prod passes an IoT Jobs rollout rate (1/min, doubling, max 4/min) and abort config (cancel at a 20% failure rate) |
| `40-analysis-template.yaml` | `verify-delivery`: a Job metric. Checks the shadow revision, simulates the outage, sends 80 transactions and checks DynamoDB. Exits 1 if anything is missing |
| `50-verifier-sa.yaml` | The `verifier` ServiceAccount. Pod Identity maps it to the verifier IAM role |
| `secrets/git-credentials.example.yaml` | Read-only GitHub token for Kargo (`fleet-demo`) and the bridge (`fleet-system`) |

Apply it:

```bash
cp kargo/secrets/git-credentials.example.yaml kargo/secrets/git-credentials.yaml   # add your token
```

```bash
GIT_REPO_URL=https://github.com/<you>/<repo>.git ./scripts/kargo-apply.sh
```

The script fills in the placeholders (`__GIT_REPO_URL__`, `__VERIFIER_IMAGE__`, region, IoT endpoint, table) from Terraform outputs. It applies the Project first, waits for Kargo to create the namespace, then applies the rest. Set `VERIFIER_TAG` to pin a verifier image tag (the default is `latest`).

### Fleet config (`fleet-config/`)

- `gateway-buffer.json`: `bufferLimit`, `retryIntervalSeconds` and `recoveryMode`. The baseline is `bufferLimit: 100`.
- `job-template.json`: the IoT job document. The bridge fills in `{{revision}}` and `{{configPath}}`, and replaces the whole `"{{config}}"` string (quotes included) with the JSON object from `gateway-buffer.json` at that commit.

### rollout-bridge API (what the promotion task calls)

The bridge is reached at `http://rollout-bridge.fleet-system.svc.cluster.local:8080`.

`POST /jobs` takes this body:

```json
{
  "promotion": "<Promotion name>",
  "stage": "prod",
  "revision": "<sha>",
  "repoURL": "...",
  "configPath": "...",
  "jobTemplatePath": "...",
  "targetGroups": ["prod-model-a", "prod-model-b"],
  "rollout": {},
  "abort": {},
  "timeout": {}
}
```

- **Response:** `200` or `201` with `{"jobId", "jobArn"}`.
- **Idempotent:** the bridge derives the job ID from `promotion`, so the same promotion always returns the same job. IoT job IDs allow only `[a-zA-Z0-9_-]` up to 64 characters, so the bridge must sanitize the promotion name.
- **Errors:** `4xx` fails the promotion immediately. `5xx` is retried for up to 2 minutes.
- **Mapping to IoT:** `rollout` becomes `jobExecutionsRolloutConfig`, `abort` becomes `abortConfig` and `timeout` becomes `timeoutConfig`. `targetSelection` is `SNAPSHOT`.

`GET /jobs/{jobId}` returns `{"jobId", "status", "processDetails"}`. `status` is one of:

| Status | When |
|---|---|
| `IN_PROGRESS` | Executions are still running |
| `SUCCEEDED` | The job is COMPLETED and every execution SUCCEEDED |
| `FAILED` | Any execution FAILED, TIMED_OUT or REJECTED |
| `CANCELED` | The job was canceled |

Kargo polls every 15 seconds for up to 20 minutes.

The bridge has to compute `status` itself. In IoT, a job is `COMPLETED` once every execution has reached a terminal state, even when some of them failed.

### How the demo plays out

1. **Commit `bufferLimit: 50`.** Kargo promotes it to `lab`. The IoT Job reaches SUCCEEDED and the shadow reports the new revision. Everything looks green.
2. **Verification fails.** The test sends 80 transactions during the outage, but the buffer holds 50, so the oldest 30 are dropped. The verifier prints `lab-a-01: 30/80 missing` and exits 1. The AnalysisRun fails.
3. **Prod is blocked.** The Freight was never verified in `lab`, so neither pilot can take it. Prod, which needs both pilots (`All`), has nothing promotable.
4. **Commit `bufferLimit: 200`.** That's new Freight. It goes through lab, then both pilots in parallel, then prod, where IoT Jobs rolls it out at 1, 2, then 4 devices per minute.

**Rollback:** promote the older Freight to the Stage again. That creates a *new* IoT Job with the old revision. You don't use `git revert`.

**Half-applied job:** if the prod job is canceled partway through, some stores have the new `configRevision` in their shadow and others still have the old one. The verifier's shadow check shows exactly which.

Note: the IoT certificate private keys are generated by AWS, so they end up in Terraform state. That's fine for a throwaway demo. Use a CSR flow for anything real.
# kargo-platform-demo
# kargo-platform-demo
