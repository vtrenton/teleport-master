# Deploying

## Terraform Base
OpenTofu (`tofu`; the lock file is OpenTofu's). The commands are the same
with `terraform`.
```bash
cd terraform/
tofu init
tofu plan
tofu apply
```

This also renders `teleport-cluster-values.yaml` (repo root) from
`terraform/templates/teleport-cluster-values.yaml.tpl`, filling in the region,
DynamoDB/S3 backend names, and IRSA role ARN for `chartMode: aws`. The file is
generated, not tracked in git - re-run `tofu apply` after changing the
relevant variables to regenerate it.

**Subnets** already exist in the shared VPC; this repo never creates or
changes them, their routes, or the NAT gateway:

- `subnet_ids`: public subnets (default route to an internet gateway) in at
  least 2 AZs, for the EKS control plane's network interfaces.
- `node_subnet_ids`: private subnets for the worker nodes. Nodes have no
  public IPs and reach the internet (image pulls, Let's Encrypt, AWS APIs)
  only through the NAT gateway. Without that route they never join the cluster.

The internet-facing NLB needs a public subnet in every AZ the nodes use. The
Load Balancer Controller picks those subnets itself.

Check each node subnet before applying. `0.0.0.0/0` should show a `nat-...` ID:
```bash
aws ec2 describe-route-tables --region <region> \
  --filters Name=association.subnet-id,Values=<subnet> \
  --query 'RouteTables[].Routes[].[DestinationCidrBlock,NatGatewayId,GatewayId]' --output table
```
An empty result means the subnet uses the VPC's main route table; check that
one instead (`--filters Name=vpc-id,Values=<vpc> Name=association.main,Values=true`).

Changing `node_subnet_ids` replaces the node group: the old nodes are deleted
before the new ones are created, so Teleport is down in between.

## Kubeconfig
```bash
$(tofu -chdir=terraform output -raw kubeconfig_command)
```
Runs `aws eks update-kubeconfig` with the cluster's region and name from
`terraform.tfvars`. Everything below this point (`kubectl`, `helm`) needs
this run first.

## DNS delegation (one-time, out of band - do this before the first `tofu apply`)
This stack gets `tofu destroy`'d and rebuilt often, so the Route 53
hosted zone is deliberately **not** managed by this Terraform project - a
Terraform-owned zone gets brand new name servers every time it's recreated,
which would mean re-delegating at the external DNS provider on every
destroy/apply cycle. Instead, create the zone once, by hand, outside this
project's state:
```bash
aws route53 create-hosted-zone \
  --name aws.trentonvanderwert.com \
  --caller-reference "$(date +%s)"
```
Take the 4 name servers from that command's output (`DelegationSet.NameServers`)
and, at whatever DNS provider currently hosts `trentonvanderwert.com`, add an
NS record for `aws` pointing to them. This zone and its delegation now
live independently of this stack - `tofu apply`/`tofu destroy` here
only look it up (via a data source) and never create, modify, or delete it.

Note the Teleport hostname (`teleport.aws.trentonvanderwert.com`) lives *one
level under* this zone's apex, not at it - delegating the zone exactly at the
record name breaks ExternalDNS's TXT ownership tracking (its ownership
records are named by rewriting the record's own first label, which only
stays inside the zone if the record isn't the zone's apex).

If you ever change `domain_name` or `dns_subdomain`, repeat the above for
the new zone name first. (Migrating from an old zone: remove its NS
delegation record and, once the new setup is confirmed working, delete the
old hosted zone.)

## Argo CD: Load Balancer Controller, ExternalDNS, cert-manager
```bash
./bootstrap/install-argocd.sh
kubectl -n argocd get applications     # wait for all three: Synced, Healthy
```
The script installs Argo CD (Helm), then the `addons` root Application, which
deploys the three add-ons from `argo/addons/` in this repo on GitHub (the
branch checked out here, or `ARGO_REVISION`; push before running it). Chart
versions and settings live in `argo/addons/`. The values specific to the AWS
account (role ARNs, VPC ID, `resource_tags`) come from the Terraform outputs
and are set on the root Application, so they never go into git. Re-run the
script after a `tofu apply` that changes them, e.g. `resource_tags`.

The controller gets `resource_tags` as `defaultTags`, so the NLB, target
groups, and security groups it creates carry the same tags as everything
Terraform creates.

It also syncs the Teleport resources in [`teleport-resources/`](teleport-resources/README.md)
(roles, join tokens, bots, ... for the labs) into the `teleport-cluster`
namespace, where the chart's operator (`operator.enabled`) reconciles them
(`argo/addons/templates/teleport-resources.yaml`). The `teleport-resources`
AppProject limits that path to the Teleport kinds listed there, in that
namespace only: the operator's own role allows nearly every kind. Removing a
file there deletes the resource in Teleport. Never delete the
`teleport-cluster` release's CRDs or these CRs while the operator runs: that
deletes the real Teleport resources.

Argo CD UI: `kubectl -n argocd port-forward svc/argocd-server 8080:443`, user
`admin`, password from the `argocd-initial-admin-secret` Secret (the script
prints the command).

ExternalDNS watches the Teleport proxy's `Service` (annotated with
`external-dns.kubernetes.io/hostname` in the generated Helm values) and keeps
its DNS records pointed at the AWS Load Balancer Controller's NLB, including if
the NLB is destroyed and recreated. Both records are aliases to the NLB:

- `teleport.<dns_subdomain>.<domain_name>`: the proxy.
- `*.teleport.<dns_subdomain>.<domain_name>`: Teleport application access
  (`<app>.teleport...`). The cert-manager certificate already covers it
  (`templates/teleport-certificate.yaml.tpl`).

Notes:

- **Annotation prefix.** Since ExternalDNS v0.22.0 the default prefix is
  `external-dns.kubernetes.io/`; the old `external-dns.alpha.kubernetes.io/`
  is ignored unless `--enable-legacy-annotation-prefix` is set. With the old
  key the debug log only says `No endpoints could be generated from
  'service/teleport-cluster/teleport-cluster'`, and no record changes.
- **`policy=upsert-only`** never deletes records: after `tofu destroy` they
  stay, pointing at a deleted NLB (harmless: NLB names are never reissued), and
  the next apply updates them. `policy=sync` would remove them instead.
- If Route 53 ever rejects the wildcard's ownership TXT record
  (`cname-*.teleport...`), add `--txt-wildcard-replacement=wildcard` to
  ExternalDNS's `extraArgs` in `argo/addons/templates/external-dns.yaml`.

## Teleport certificate (Route 53 DNS-01)
```bash
./scripts/apply-teleport-cert.sh
```
Requires `jq` and `openssl` locally. Run this *before* `helm install` -
the proxy pod mounts the `teleport-tls` Secret and won't start without it.

The TLS cert is managed by cert-manager **out of band from the
teleport-cluster Helm release**. Terraform renders the `Certificate` to
`teleport-certificate.yaml` (repo root, gitignored), this script applies it,
and the generated Helm values just point Teleport at the resulting Secret
via `tls.existingSecretName`. So `helm upgrade`/`helm uninstall` never
touch the cert, and cert-manager only orders a new cert from Let's Encrypt
when the Secret is missing, invalid, or within 30 days of expiry.

Why not the alternatives:
- Teleport's built-in ACME (`acme: true`) caches its cert on the proxy
  pod's local disk, so every pod restart (including every `helm upgrade`)
  requested a brand new cert and quickly hit Let's Encrypt's
  duplicate-certificate limit (5/week for the same set of hostnames).
- The chart's own cert-manager integration (`highAvailability.certManager`)
  makes the `Certificate` part of the Helm release, so chart/values changes
  on `helm upgrade` can change its spec (and trigger a reissue), and
  `helm uninstall` deletes it.

DNS-01 via Route 53 is required because the cert includes
`*.<clusterName>` (for app access), and Let's Encrypt only issues wildcards
via DNS-01.

cert-manager itself comes from Argo CD (IRSA-scoped to
`ChangeResourceRecordSets`/`ListResourceRecordSets` on just the delegated
zone). The script waits for it, applies the `letsencrypt-route53`
`ClusterIssuer`, restores a cached
cert if `backup-tls-cert.sh` saved one on a previous rebuild (checking
`terraform/out/` first, then Secrets Manager), and then applies the
`Certificate` and waits for it to be Ready. It's safe to re-run.

## Enterprise license (skip if `teleport_enterprise = false`)
When `teleport_enterprise = true`, the generated values file sets
`enterprise: true` and `licenseSecretName: license`, but the license file
itself is never handled by Terraform or checked into this repo. Provision it
by hand, once, before `helm install` (the namespace must already exist -
`--create-namespace` on the Helm install below is too late for this):
```bash
kubectl create namespace teleport-cluster
kubectl create secret generic license \
  --from-file=license.pem=/path/to/license.pem \
  -n teleport-cluster
```

## Helm Install
```bash
helm install teleport-cluster teleport/teleport-cluster --version 19.0.2 --namespace teleport-cluster --create-namespace --values teleport-cluster-values.yaml
```
Always pass `--version`: without it Helm installs the newest chart, which can
be newer than the version the backend (DynamoDB) last ran. Use that version
on a rebuild, and upgrade as a separate step, one major version at a time.
Keep it in step with the Managed Updates target
(`teleport-resources/autoupdate.yaml`): agents are never newer than the
cluster.

## First admin user
The chart doesn't create any users. Bootstrap one via `tctl` inside the auth
pod once the deployment is up:
```bash
kubectl get pods -n teleport-cluster   # find the auth pod, e.g. teleport-cluster-auth-xxxxx
kubectl exec -it deploy/teleport-cluster-auth -n teleport-cluster -- \
  tctl users add trent --roles=editor,access --logins=root
```
This prints a one-time invite URL (default TTL 1h) - open it in a browser to
set a password and enroll MFA (required by default), then log in at
`https://teleport.aws.trentonvanderwert.com` or via `tsh login --proxy=teleport.aws.trentonvanderwert.com`.

## Tearing down
First, back up the current TLS cert so the next rebuild doesn't have to
request a new one from Let's Encrypt. The cert isn't part of the Helm
release, so `helm uninstall` won't remove it. Destroying the cluster will.
```bash
./scripts/backup-tls-cert.sh
```
This writes both a local copy (`terraform/out/<cluster_name>-teleport-tls.json`,
gitignored) and an AWS
Secrets Manager copy that survives even if this machine doesn't. The next
`apply-teleport-cert.sh` run picks it back up automatically.

Then uninstall the Helm release *before* `tofu destroy`:
```bash
helm uninstall teleport-cluster --namespace teleport-cluster
```
The Teleport proxy `Service` is a `LoadBalancer` type, so the AWS Load
Balancer Controller manages an NLB plus two security groups for it (an
auto-created frontend SG and a cluster-wide shared backend SG,
`k8s-traffic-<cluster_name>-<hash>`) entirely outside Terraform's state - LBC
creates and deletes these itself via a finalizer on the Service, which only
gets to run if the Service is deleted while the cluster (and the LBC pod
running in it) is still up. If the cluster or VPC is torn down first, this
finalizer never runs and the NLB plus both security groups are orphaned -
find and delete them by hand in the AWS console/CLI (tagged
`elbv2.k8s.aws/cluster: <cluster_name>`) before subnets/VPC deletion will
succeed.

