# AKS App Routing Gateway API: DNS, TLS and certificate rotation

*Expose a sample application with the AKS App Routing Gateway API implementation, publish its hostname to Azure DNS and prove that a Key Vault certificate rotation reaches the client.*

> **Outcome:** An AKS Standard cluster with a public Gateway, an `HTTPRoute`, namespace-scoped DNS automation and a Key Vault-backed HTTPS listener. You'll compare the certificate served before and after rotation, check the route and DNS, and find the request in the gateway access logs.

**Time:** Allow two hours plus cluster provisioning and Azure RBAC propagation. **Cost:** Two AKS nodes, a Standard load balancer/public IP, Azure DNS, Key Vault operations and outbound traffic. Logging to Azure Monitor is optional and charged separately. Use the [Azure pricing calculator](https://azure.microsoft.com/pricing/calculator/) for your region and delete the lab when finished.

**Status:** Tested on a disposable AKS 1.36.5 cluster; see the [live run results](results-2026-12-06.md) and [Validation](#validation) for observations and limitations.

## Why this lab

Your Gateway can be `Programmed` while DNS, certificate synchronization or the route is still wrong. Checking each layer separately shortens the investigation. Certificate rotation deserves its own test: a new Key Vault version does not prove that the gateway has started serving it.

This lab uses `approuting-istio`, the App Routing implementation of Gateway API. It is separate from Application Gateway for Containers (AGC), which is the subject of [the ingress-nginx to AGC lab](../02-Ingress-nginx-to-agc-gatewayapi/). The managed Gateway API installation supplies CRDs; it does not provide a gateway implementation by itself.

## Architecture

```text
Client --> authoritative Azure DNS --> public Gateway IP
  |                                     |
  +--> HTTPS /hostname --> Envoy --> HTTPRoute --> echo Service --> Pods
                           ^
                           | synced TLS Secret
Key Vault certificate --> Secrets Store CSI --> App Routing operator

ExternalDNS --> Azure DNS zone
    |                              TLS sync |
    +-- DNS workload identity      TLS workload identity --> Key Vault
```

The operator creates the `SecretProviderClass`, TLS Secret and the listener's `certificateRefs`. ExternalDNS writes records for routes attached to matching Gateways. The two integrations use separate service accounts and managed identities, with DNS Zone Contributor limited to the lab zone and Key Vault Secrets User limited to the vault.

| Boundary | Lab choice | Production decision |
| --- | --- | --- |
| Gateway | Public load balancer, one namespace | Decide public vs internal, firewall/WAF and exposure first |
| TLS | Self-signed certificate for a disposable lab | Use a trusted CA and an appropriate certificate lifecycle |
| Key material | Exportable certificate; synchronized into a Kubernetes Secret | Restrict Secret access and protect etcd; the private key is available to authorized Kubernetes users |
| Identity | Separate DNS and TLS service accounts | Restrict who can create Pods using those accounts and who can modify the Gateway |
| DNS | New, isolated zone, with no delegation required for this exercise | Delegate a zone you control and establish record ownership |
| Sample backend | `agnhost` debug image, with only `/hostname` routed externally | Replace it; its other debug endpoints are unsuitable for production |

The App Routing Gateway implementation isn't the Istio service mesh add-on. Microsoft documents them as mutually exclusive on one cluster. It also documents limitations including no `EnvoyFilter`, service mesh traffic management or built-in local/global rate limiting through this implementation. Check the [current limitations](https://learn.microsoft.com/azure/aks/app-routing-gateway-api#limitations) before choosing it.

## Files and prerequisites

```text
04-App-Routing-Gateway-API/
├── LAB.md
├── terraform/              # disposable AKS, Key Vault, DNS and identities
├── manifests/app.yaml      # sample Deployment and Service
├── manifests/routing.yaml  # Gateway, HTTPRoute, identities and ExternalDNS
├── scripts/verify.py       # DNS, status, certificate and HTTPS checks
└── tests/test_verify.py    # offline tests for the verification logic
```

You need:

- An Azure subscription with regional quota for two `Standard_D4s_v5` nodes, and permission to create resource groups, AKS, DNS, Key Vault, managed identities and Azure role assignments. Use a disposable subscription or resource group.
- Azure CLI 2.86.0 or later, Terraform 1.9+, `kubectl`, Python 3, `dig`, `curl`, `openssl` and `envsubst` (GNU gettext). On macOS, gettext installed via Homebrew may require adding its `bin` directory to `PATH`.
- A globally unique Key Vault name. The lab creates its own DNS zone. Use an isolated subdomain you control, such as `lab.example.com`; don't point it at an existing production zone or delegate it unless you intend to use public recursive DNS.
- Your signed-in Entra principal's object ID for certificate management. An administrator may need to supply this. Role assignment changes and Key Vault access can take time to propagate.

The Terraform configuration creates a public AKS API endpoint, a public Key Vault endpoint and a public load balancer. Run it only in an environment where those exposures are acceptable. The cluster and Key Vault contain lab resources only. Do not reuse the existing `aks-lab` cluster for this walkthrough: this configuration creates and owns a new cluster.

## 1. Create the infrastructure

From this lab's directory, review the configuration and select the subscription explicitly:

```bash
az login
az account set --subscription "<subscription-id>"
az account show --query '{subscription:id,tenant:tenantId}' -o table

cd terraform
cp terraform.tfvars.example terraform.tfvars
# Edit every placeholder, including certificate_operator_object_id.
terraform init
terraform plan -out=lab.tfplan
terraform apply lab.tfplan
```

The certificate operator object ID is the Entra **object ID**, not a client/application ID. For an interactive user, `az ad signed-in-user show --query id -o tsv` may help; verify it with your administrator. The Terraform identity needs permission to create role assignments. The lab creates a separate role assignment so the certificate operator can create certificates in the new vault.

### Example deployment: 6 December 2026

The following screenshots show one user's deployment, not values to copy into your own configuration. Subscription and identity identifiers are masked in the copies; resource names and the example domain remain visible.

The Terraform plan proposed an AKS cluster in West Europe with two `Standard_D4s_v5` nodes, OIDC and Workload Identity enabled, Azure CNI Overlay, and a two-minute Key Vault CSI rotation interval:

![Terraform plan showing AKS cluster and node pool settings](images/terraform-plan-aks.png)

The next part of the plan shows the App Routing settings, resource group, separate DNS and TLS managed identities, and role assignments for the certificate operator and the two identities. A plan describes intended changes; it is not evidence that they completed.

![Terraform plan showing the resource group, roles and managed identities](images/terraform-plan-identities.png)

Terraform then reported a plan of 12 additions and displayed creation progress. This example used `terraform apply --auto-approve`; the commands above instead save and apply a reviewed plan.

![Terraform plan summary and resource creation in progress](images/terraform-apply-progress.png)

The user's final screenshot reports `Apply complete! Resources: 12 added, 0 changed, 0 destroyed`. The `3m14s` shown on the Gateway API update is that resource's duration, not the total apply time.

![Terraform apply complete with 12 resources added](images/terraform-apply-complete.png)

The Azure Portal resource-group view shows the cluster, two managed identities, DNS zone and Key Vault. Role assignments and federated credentials need not appear as separate entries in this resource list.

![Azure resource group showing the AKS cluster, identities, DNS zone and Key Vault](images/azure-resource-group.png)

The AKS overview shows `aks-gateway-lab` running with a succeeded cluster operation in West Europe.

![Azure AKS overview showing the cluster running in West Europe](images/aks-overview.png)

Use an isolated kubeconfig instead of overwriting your usual context:

```bash
export RESOURCE_GROUP="$(terraform output -raw resource_group)"
export CLUSTER="$(terraform output -raw cluster)"
export VAULT="$(terraform output -raw vault_name)"
export ZONE="$(terraform output -raw zone_name)"
export ZONE_ID="$(terraform output -raw zone_id)"
export DNS_CLIENT_ID="$(terraform output -raw dns_client_id)"
export TLS_CLIENT_ID="$(terraform output -raw tls_client_id)"
export HOSTNAME_FQDN="app.${ZONE}"
export LAB_TMP="$(mktemp -d)"
export KUBECONFIG="${LAB_TMP}/kubeconfig"
az aks get-credentials -g "$RESOURCE_GROUP" -n "$CLUSTER" -f "$KUBECONFIG"
cd ..
```

`terraform.tfstate` can contain sensitive infrastructure data. Keep it out of Git and use a secured remote backend for shared or production deployments. The generated plan and local `terraform.tfvars` are also ignored by Git.

Check the control plane and prerequisites:

```bash
kubectl get gatewayclass approuting-istio
kubectl get pods -n aks-istio-system
kubectl get crd gateways.gateway.networking.k8s.io externaldnses.approuting.kubernetes.azure.com
az aks show -g "$RESOURCE_GROUP" -n "$CLUSTER" \
  --query 'addonProfiles.azureKeyvaultSecretsProvider' -o json
```

The GatewayClass should be accepted, the Istio control-plane Pods should be ready, and the Key Vault add-on should have secret rotation enabled. If the class or CRD is missing, check the [AKS release tracker](https://releases.aks.azure.com/AKSRelease) and the [App Routing Gateway API prerequisites](https://learn.microsoft.com/azure/aks/app-routing-gateway-api).

## 2. Create the first certificate

Create a self-signed certificate with the exact lab hostname as its subject alternative name. The policy is stored in the temporary directory and contains no private key. Key Vault generates the key. `exportable: true` is required for syncing the PFX to the gateway.

```bash
cat > "${LAB_TMP}/cert-policy.json" <<EOF
{
  "issuerParameters": {"name": "Self"},
  "keyProperties": {"exportable": true, "keyType": "RSA", "keySize": 2048, "reuseKey": false},
  "secretProperties": {"contentType": "application/x-pkcs12"},
  "x509CertificateProperties": {
    "subject": "CN=${HOSTNAME_FQDN}",
    "subjectAlternativeNames": {"dnsNames": ["${HOSTNAME_FQDN}"]},
    "validityInMonths": 12,
    "keyUsage": ["digitalSignature", "keyEncipherment"]
  }
}
EOF
az keyvault certificate create --vault-name "$VAULT" --name gateway-lab \
  --policy @"${LAB_TMP}/cert-policy.json"
az keyvault certificate pending show --vault-name "$VAULT" --name gateway-lab \
  --query '{status:status,statusDetails:statusDetails}' -o json
```

Wait until the operation reports `completed`. If access is denied just after Terraform finishes, check the certificate operator role assignment and allow for propagation. Once complete:

```bash
export CERT_ID="$(az keyvault certificate show --vault-name "$VAULT" \
  --name gateway-lab --query id -o tsv)"
export CERT_URI="${CERT_ID%/*}"
az keyvault certificate download --vault-name "$VAULT" --name gateway-lab \
  --encoding PEM --file "${LAB_TMP}/cert-before.pem"
openssl x509 -in "${LAB_TMP}/cert-before.pem" -noout -text -fingerprint -sha256
```

The `CERT_URI` deliberately omits the version, allowing CSI rotation to pick up newer versions. The downloaded PEM contains only the public certificate, not the private key. This lab trusts that self-signed certificate explicitly; do not use `curl -k` as a production TLS check.

## 3. Deploy the application and Gateway

```bash
kubectl apply -f manifests/app.yaml
kubectl rollout status deployment/echo -n gateway-lab --timeout=300s
envsubst '${DNS_CLIENT_ID} ${TLS_CLIENT_ID} ${HOSTNAME_FQDN} ${CERT_URI} ${ZONE_ID}' \
  < manifests/routing.yaml | kubectl apply -f -
kubectl wait -n gateway-lab --for=condition=Programmed gateway/lab --timeout=600s
kubectl get gateway lab -n gateway-lab -o yaml
kubectl get httproute echo -n gateway-lab -o yaml
kubectl get secretproviderclass,secret -n gateway-lab
kubectl get externaldns gateway-lab -n gateway-lab -o yaml
```

Inspect the Gateway's `Programmed` condition and the HTTPRoute's `Accepted` and `ResolvedRefs` conditions. The operator should create a `SecretProviderClass` and a TLS Secret named `kv-gw-cert-lab-https` and patch the Gateway listener with a certificate reference. Do not print the Secret's contents. Inspect controller events if reconciliation hasn't finished:

```bash
kubectl get events -n gateway-lab --sort-by=.lastTimestamp
kubectl get pods -n gateway-lab
kubectl describe gateway lab -n gateway-lab
```

The `ExternalDNS` object watches this namespace and limits Gateways using `lab.example.com/gateway=true`. It creates a controller that uses `gateway-dns`; the listener uses `gateway-tls`. The `--attach-kv` and `--attach-zones` commands for the legacy NGINX integration are not used here.

## 4. Verify DNS, HTTPS and logs

The new DNS zone does not need to be delegated for this test. Query its Azure nameserver directly; recursive resolvers won't resolve your zone until it is delegated.

```bash
export NS="$(az network dns zone show -g "$RESOURCE_GROUP" -n "$ZONE" \
  --query 'nameServers[0]' -o tsv)"
dig @"$NS" "$HOSTNAME_FQDN" A +norecurse
python3 scripts/verify.py --hostname "$HOSTNAME_FQDN" --nameserver "$NS" \
  --certificate "${LAB_TMP}/cert-before.pem" --timeout 600
```

The verifier requires a current `Programmed` Gateway and an accepted, resolved route, checks the authoritative A record against the Gateway IP, compares the gateway's leaf certificate SHA-256 with the Key Vault public certificate, then runs HTTPS with hostname and certificate validation. It exits nonzero if those checks don't converge within the timeout. The `--resolve` check uses the authoritative answer without relying on DNS delegation; it does not prove public recursive DNS works.

Find the request in the gateway's access logs:

```bash
kubectl logs -n gateway-lab deployment/lab-approuting-istio \
  --all-pods=true --all-containers=true --tail=100 | grep '/hostname'
```

The log format is structured JSON. Container stdout is enough for the lab. For retention, enable Container Insights separately and query `ContainerLogV2`; review log ingestion charges and avoid recording sensitive query strings. Absence of a log line is a separate failure to investigate, not proof that the HTTPS check failed.

## 5. Rotate and compare

Record the old version and fingerprint. Create another version of the same certificate using the same policy:

```bash
export OLD_CERT_ID="$CERT_ID"
openssl x509 -in "${LAB_TMP}/cert-before.pem" -noout -fingerprint -sha256
az keyvault certificate create --vault-name "$VAULT" --name gateway-lab \
  --policy @"${LAB_TMP}/cert-policy.json"
az keyvault certificate pending show --vault-name "$VAULT" --name gateway-lab \
  --query '{status:status,statusDetails:statusDetails}' -o json
```

Wait until the new operation is `completed`, then confirm the current version has changed before downloading it:

```bash
export NEW_CERT_ID="$(az keyvault certificate show --vault-name "$VAULT" \
  --name gateway-lab --query id -o tsv)"
test -n "$NEW_CERT_ID" && test "$NEW_CERT_ID" != "$OLD_CERT_ID" || {
  echo "The new certificate version is not ready; stop and investigate." >&2
  false
}
az keyvault certificate download --vault-name "$VAULT" --name gateway-lab \
  --version "${NEW_CERT_ID##*/}" --encoding PEM --file "${LAB_TMP}/cert-after.pem"
openssl x509 -in "${LAB_TMP}/cert-after.pem" -noout -fingerprint -sha256
```

Confirm the two fingerprints differ. Then wait for the gateway to serve the new certificate:

```bash
python3 scripts/verify.py --hostname "$HOSTNAME_FQDN" --nameserver "$NS" \
  --certificate "${LAB_TMP}/cert-after.pem" --timeout 600
```

Run the download and verifier only after the version check succeeds. A successful verification means the observed leaf certificate matches the new version and the client validates both trust and hostname. The CSI rotation interval is configured to two minutes, but controller reconciliation can take longer. If the verifier times out, inspect the CSI and operator logs; don't claim rotation succeeded.

For production, verify the CA chain, expiry, SAN, renewal timing, rollback and alerting. This exercise doesn't measure zero-downtime rotation: a single successful request after convergence does not prove there was no interruption during the change.

## 6. Failure scenarios

Run these only on the disposable lab. Restore each change before the next test.

| Scenario | Action | What to inspect |
| --- | --- | --- |
| Wrong hostname | Run the verifier with a different hostname | The DNS or TLS hostname check fails; the valid hostname still works |
| TLS identity mismatch | Temporarily change `gateway-tls`'s client ID annotation to the DNS identity, restart the operator-managed TLS sync workload only if necessary, then restore it | Events and provider logs; verify the TLS identity has only vault access. Existing synced Secrets may continue working, so this is not an immediate-failure guarantee |
| Route mismatch | Change the HTTPRoute `parentRefs` to a nonexistent Gateway, then restore the manifest | Route conditions and `verify.py` should fail; don't infer DNS health from HTTP alone |
| New certificate not yet propagated | Run the verifier against the new public certificate immediately after creation | Fingerprint mismatch until the gateway serves the new version; record elapsed time yourself |
| DNS zone not delegated | Query the Azure nameserver and then a public recursive resolver | Authoritative lookup can succeed while recursive lookup fails |

Identity and DNS changes can take time to propagate. Never perform fault injection against a shared or production Gateway. In the live run, restarting the TLS sync workload during the identity test was followed by the TLS Secret disappearing and HTTPS connection failures; restoring the identity and restarting the sync workload again restored the Secret and listener. The cause was not established. Inspect listener conditions and actual HTTPS, not just the Gateway's top-level `Programmed` condition.

## Troubleshooting

| Symptom | Check |
| --- | --- |
| `approuting-istio` missing | Both managed Gateway API CRDs and App Routing Gateway implementation enabled; check region rollout |
| Gateway not programmed | `kubectl describe gateway`, controller Pods, events, public IP quota |
| TLS Secret missing | Listener options, same-namespace service account, federated credential subject, vault RBAC, CSI provider and operator events |
| No DNS A record | ExternalDNS resource, label filter, DNS identity, zone ID and Azure DNS RBAC |
| TLS fingerprint still old | Unversioned URI, CSI rotation enabled, current Key Vault version and sync workload logs |
| HTTPS trust error | SAN matches hostname, correct public PEM supplied, certificate is valid and fully propagated |
| Logs missing | Generate a fresh request and inspect all proxy Pods; collection into Azure Monitor requires separate onboarding |

## Validation

```bash
terraform -chdir=terraform fmt -check
terraform -chdir=terraform init -backend=false
terraform -chdir=terraform validate
python3 -m unittest discover -s tests -v
```

Offline checks do not prove Azure provisioning, DNS reconciliation, TLS rotation or access logs. Use [results-template.md](results-template.md) to record cluster version, Azure region, AKS release, timing, certificate fingerprints and actual output after running the live lab. Do not publish an expected result as a measured result.

The draft passed `terraform validate` with AzureRM 5.11.0 and AzAPI 2.14.0, five verifier unit tests, and strict kubeconform checks for the sample workload, Gateway and HTTPRoute. The ExternalDNS manifest was checked against the upstream App Routing operator's CRD schema; the CRD installed on a particular AKS release may differ. The [6 December 2026 run](results-2026-12-06.md) verified DNS, HTTPS, rotation, logs and fault recovery on AKS. The user's screenshot records a successful Terraform apply; the assistant did not independently rerun provisioning or cleanup.

## Cleanup

From the lab directory, delete Kubernetes resources first so the controllers can remove their own resources. ExternalDNS record deletion depends on its policy; the disposable DNS zone itself is removed by Terraform.

```bash
kubectl delete externaldns gateway-lab -n gateway-lab --ignore-not-found
kubectl delete namespace gateway-lab --wait=true
cd terraform
terraform destroy
cd ..
```

Review the destroy plan before confirming. It deletes the resource group, AKS cluster, vault, zone and identities created by this configuration. Key Vault soft-delete can retain the vault name after deletion; don't purge unless you understand and explicitly accept permanent deletion. Verify the resource group and AKS-managed node resource group are gone. Delete the specific temporary directory printed by `echo "$LAB_TMP"` after inspecting it; it contains the isolated kubeconfig and public certificates.

## References

- [App Routing Gateway API](https://learn.microsoft.com/azure/aks/app-routing-gateway-api)
- [Azure DNS and TLS integration](https://learn.microsoft.com/azure/aks/app-routing-gateway-api-dns-tls)
- [AKS managed Gateway API CRDs](https://learn.microsoft.com/azure/aks/managed-gateway-api)
- [CSI provider rotation](https://learn.microsoft.com/azure/aks/csi-secrets-store-configuration-options)
- [Microsoft's App Routing Gateway API demo](https://blog.aks.azure.com/2026/06/10/app-routing-gateway-api-ga)
