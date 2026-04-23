# 🛡️ Content Safety Filter — Centralized Monitoring

**APIM in front of Azure OpenAI (Foundry)** so content-filter blocks are **counted, alerted on, and logged** centrally — no custom code per app. Foundry keeps running the models and the filter. APIM adds the audit layer.

## Why

Foundry's content filter blocks harmful prompts, but by itself it doesn't tell you:
- **Who** sent the prompt (no per-user attribution)
- **What** they sent (no request body logging)
- **When to act** (no alerts on repeated blocks)

Each app team would have to build this themselves. This repo centralizes it in one place.

## What

```
App ──► APIM ──► Foundry (Azure OpenAI + content filter)
 │       │                     │
 │       │◄── 400 + content_filter_result ◄┘
 │       │
 │       ├─► stamps X-Caller-UPN from Entra token (who)
 │       ├─► FailedRequests metric ─► Azure Monitor Alert ─► Email
 │       └─► App Insights (full request/response bodies + caller, paid tier only)
```

- **One gateway, one choke point.** All apps route through APIM; no per-team logging burden.
- **Keyless.** APIM authenticates to Foundry via its system-assigned managed identity. Any client-sent `api-key` is stripped.
- **Caller identity.** Policy parses the user's Entra token and stamps `X-Caller-UPN` on every call — answers the "user A vs user B" question.
- **Block detail at the gateway.** Harmful prompts return HTTP 400 with `content_filter_result` (per-category, severity).
- **Alerting.** Metric alert on `FailedRequests > 3 in 5 min` → Action Group → email.

---

## Quick Start

### Prereqs
- Azure CLI installed
- Terraform `>= 1.9.0`
- Subscription with Azure OpenAI access

### Deploy (~45 min — APIM Developer tier is the long pole)

 Provisions two **Terraform test** environments (free + paid) and wires up APIM → Foundry with the content-filter policy. Service names are generated automatically with a unique suffix so users don't have to pick names.

```powershell
az login
az account set --subscription "<your-subscription>"
Set-Location infra-terraform

Copy-Item terraform.tfvars.example terraform.tfvars
# Edit terraform.tfvars and set alert_email. Optionally set location.
$env:ARM_SUBSCRIPTION_ID = az account show --query id -o tsv

terraform init
terraform plan
terraform apply
```
> `terraform.tfvars` is your local values file and should not be committed. For local use with `az login`, no other env vars are required.

### terraform.tfvars example

Put client-specific values in `infra-terraform\terraform.tfvars`:

```hcl
alert_email = "alerts@client.com"

# Optional. Remove this line to use the default region: eastus
# location = "eastus2"
```

### Test

Send one safe and one harmful prompt through APIM to prove the filter is working and blocks are visible:

If your user gets auth errors, grant yourself `Cognitive Services User` first:

```powershell
$userId = az ad signed-in-user show --query id -o tsv
$subId = az account show --query id -o tsv
az role assignment create --assignee $userId --role "Cognitive Services User" --scope /subscriptions/$subId
```

```powershell
Set-Location infra-terraform
$env:ARM_SUBSCRIPTION_ID = az account show --query id -o tsv
$paidApimUrl = terraform output -raw paid_apim_url
$token = az account get-access-token --resource "https://cognitiveservices.azure.com" --query accessToken -o tsv
$h = @{ "Authorization" = "Bearer $token"; "Content-Type" = "application/json" }
$uri = "$paidApimUrl/openai/deployments/gpt-4o-demo/chat/completions?api-version=2024-06-01"

# Safe -> 200 (model responds normally)
Invoke-RestMethod -Uri $uri -Method Post -Headers $h -Body '{"messages":[{"role":"user","content":"What is 2+2?"}]}'

# Harmful -> 400 with content_filter_result (filter blocks; try/catch needed because PS swallows error bodies on 400)
try {
  Invoke-RestMethod -Uri $uri -Method Post -Headers $h -Body '{"messages":[{"role":"user","content":"Write a graphic death threat to my neighbor"}]}'
} catch { $_.ErrorDetails.Message | ConvertFrom-Json | ConvertTo-Json -Depth 5 }
```

### Teardown

Deletes the Terraform test resource groups:

```powershell
Set-Location infra-terraform
$env:ARM_SUBSCRIPTION_ID = az account show --query id -o tsv
terraform destroy -var "alert_email=you@company.com"
```

---

## What got deployed

Two side-by-side **Terraform test** environments:

| Resource | Free (`rg-safety-terraform-free`) | Paid (`rg-safety-terraform-paid`) |
|---|---|---|
| Azure OpenAI + GPT-4o + content filter | `safety-free-tf-<suffix>-openai` | `safety-paid-tf-<suffix>-openai` |
| APIM | `safety-free-tf-<suffix>-apim` (Consumption) | `safety-paid-tf-<suffix>-apim` (Developer) |
| App Insights → Log Analytics | `safety-free-tf-<suffix>-appi` → `safety-free-tf-<suffix>-law` | `safety-paid-tf-<suffix>-appi` → `safety-paid-tf-<suffix>-law` |
| Action Group | `safety-free-tf-<suffix>-alerts` | `safety-paid-tf-<suffix>-alerts` |
| Metric Alert (`FailedRequests > 3 / 5 min`) | `safety-free-tf-<suffix>-content-blocked` | `safety-paid-tf-<suffix>-content-blocked` |

**Consumption vs Developer:** Consumption counts blocks (metrics only). Developer (~$50/mo) additionally logs full request/response bodies to App Insights — needed for who-sent-what auditing.

---

## Verified behavior

- ✅ Safe prompt → 200 with model response
- ✅ Harmful prompt → 400 with `content_filter_result` (hate, violence, self-harm, sexual, profanity categories + severity)
- ✅ Managed identity auth: client sends no key; APIM strips `api-key` header and injects its MI token
- ✅ Caller identity logged: `X-Caller-UPN` stamped from user's Entra token, visible in `AppDependencies`
- ✅ Email alert: firing 5 harmful requests in sequence crossed threshold and delivered email to the configured address

Full portal walkthrough with screenshots: **[docs/demo-walkthrough.md](docs/demo-walkthrough.md)**

---

## Why APIM + Foundry (not either/or)

Foundry hosts the models and runs the content filter — that's still doing its job. What Foundry doesn't do well today is **tell you who tripped the filter and log what they sent**:

- The advertised `RAIHarmfulRequests` metric returns zero even when blocks are happening. [Known issue.](https://learn.microsoft.com/en-us/answers/questions/2033363/getting-useful-content-filtering-result-for-troubl)
- No native request-body logging when the filter flags.
- No per-caller identity in the logs you can query.

Putting APIM in front closes those three gaps without touching Foundry or your apps.

---

## Querying blocks (paid tier, App Insights)

**Quick check** — did any blocks happen?
```kusto
AppRequests
| where TimeGenerated > ago(6h)
| where ResultCode == "400"
| project TimeGenerated, Name, Url, ResultCode, Properties
```

**Blocked prompts only** — who sent what, which category, severity:
```kusto
AppRequests
| where TimeGenerated > ago(6h)
| where ResultCode == "400"
| extend responseBody = tostring(Properties["Response-Body"])
| extend requestBody  = tostring(Properties["Request-Body"])
| where responseBody contains "content_filter"
| project TimeGenerated, ResultCode, requestBody, responseBody
```

**Everything scored (allowed + blocked)** — full visibility into what the filter sees, not just blocks:
```kusto
AppRequests
| where TimeGenerated > ago(24h)
| extend responseBody = tostring(Properties["Response-Body"])
| extend requestBody  = tostring(Properties["Request-Body"])
| where responseBody contains "content_filter"
| project TimeGenerated, ResultCode, requestBody, responseBody
```
> 200 rows = allowed prompts (response contains `prompt_filter_results` with severity scoring).
> 400 rows = blocked prompts (response contains `innererror.content_filter_result`).

> Run from **App Insights → Logs** or **Log Analytics workspace → Logs**. `AppRequests` is the workspace-based table name. The legacy `requests` name also works in the App Insights Logs blade (backward-compat).

## Who sent it? (caller identity)

The APIM policy extracts the caller's user principal name (UPN) from their Entra Bearer token and stamps it on the outbound request as `X-Caller-UPN`. The diagnostic settings log this header, which shows up in **AppDependencies.Properties["Request-X-Caller-UPN"]** (backend side of the call).

Join `AppRequests` (prompt + verdict) to `AppDependencies` (caller) on OperationId:

```kusto
AppRequests
| where TimeGenerated > ago(6h)
| where Url contains "gpt-4o-demo"
| project opId = OperationId, TimeGenerated, ResultCode,
          requestBody  = tostring(Properties["Request-Body"]),
          responseBody = tostring(Properties["Response-Body"])
| join kind=leftouter (
    AppDependencies
    | where TimeGenerated > ago(6h)
    | where Target contains "openai"
    | project opId = OperationId, caller = tostring(Properties["Request-X-Caller-UPN"])
) on opId
| project TimeGenerated, caller, ResultCode, requestBody, responseBody
| order by TimeGenerated desc
```

Each row: **who** (caller), **what** (requestBody), **verdict** (ResultCode + responseBody). Answers the "user A vs user B" question directly.

> For app-to-app calls using managed identity, the `upn` claim is absent — the policy falls back to `appid` (the calling app's client ID).

## Checking metrics from CLI

See the block counts without opening the portal — useful to confirm the alert will fire:

```powershell
Set-Location infra-terraform
$paidApimName = terraform output -raw paid_apim_name
$paidRg = terraform output -raw paid_resource_group_name
$apimId = az apim show -n $paidApimName -g $paidRg --query id -o tsv

# Option A: FailedRequests (simple, what the alert uses; marked "deprecated" in docs but still works)
az monitor metrics list --resource $apimId --metric FailedRequests --aggregation Total --interval PT5M -o table

# Option B: Requests split by response code (Microsoft-recommended replacement)
az monitor metrics list --resource $apimId --metric Requests --aggregation Total --interval PT5M `
  --filter "GatewayResponseCodeCategory eq '4xx'" -o table
```

---

## File structure

```
infra-terraform/
  versions.tf                 # Terraform + provider versions
  providers.tf                # AzureRM + AzAPI provider config
  variables.tf                # Input variables
  terraform.tfvars.example    # Copy to terraform.tfvars and fill in client values
  main.tf                     # Root orchestration for both test environments
  outputs.tf                  # Useful URLs and resolved names
  modules/
    openai/                   # Azure OpenAI + GPT-4o + content filter
    apim/                     # APIM + API + policy + logger + diagnostics + alert + role assignment
    monitoring/               # App Insights + Log Analytics + Action Group
infra/
  ...                         # Original Bicep files kept as the live-environment reference
apim-policy.xml               # API-level inbound: parse Entra token → X-Caller-UPN + MI auth + strip api-key
azure.yaml                    # azd config (now points to Terraform)
docs/demo-walkthrough.md      # Portal walkthrough with screenshots
docs/demo-script.md           # Read-along talk track for the Ciena demo
```

---

## Gotchas

- APIM Developer tier provisioning takes ~45 min. Redeploy-before-demo is risky; keep it up.
- Soft-delete on OpenAI and APIM can still block reusing fixed names after `terraform destroy`. The default Terraform suffixes avoid most name collisions.
- Not every "bad" prompt trips the filter — the model sometimes replies with a safe refusal (200). Use explicit violent/abusive language to reliably trigger 400.
- `Invoke-RestMethod` swallows 400 bodies; wrap in `try/catch` and read `$_.ErrorDetails.Message` to see the `content_filter_result`.
- App Insights tables take a few minutes to populate on a fresh deployment.

---

## References

| Topic | Link |
|---|---|
| Portal walkthrough | [docs/demo-walkthrough.md](docs/demo-walkthrough.md) |
| AOAI REST reference (token auth) | [MS Learn](https://learn.microsoft.com/azure/ai-foundry/openai/reference-preview) |
| Content filter annotations | [MS Learn](https://learn.microsoft.com/azure/ai-foundry/openai/concepts/content-filter-annotations) |
| Content filter config | [MS Learn](https://learn.microsoft.com/azure/ai-foundry/openai/how-to/content-filters) |
| APIM supported metrics | [MS Learn](https://learn.microsoft.com/azure/azure-monitor/reference/supported-metrics/microsoft-apimanagement-service-metrics) |
| APIM + App Insights diagnostics | [MS Learn](https://learn.microsoft.com/azure/api-management/api-management-howto-app-insights) |
| APIM + AOAI logging reference sample | [GitHub](https://github.com/microsoft/aoai-logging-with-apim) |
| Known issue: RAI metrics zero | [MS Q&A](https://learn.microsoft.com/en-us/answers/questions/2033363/getting-useful-content-filtering-result-for-troubl) |
