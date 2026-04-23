# Demo Walkthrough

Step-by-step walkthrough of what the recorded demo covers. Read this alongside the recording, or use it as a reference when deploying and testing on your own.

## Why APIM in front of Foundry

Foundry on its own already refuses harmful prompts, but it doesn't tell you:

- **Who** sent the prompt
- **What** they actually said
- **When** someone was blocked — no email, no alert, nothing

Putting APIM in front gives you one shared gateway, one policy file, and no changes to any app code.

---

## What gets deployed

Two side-by-side resource groups:

- `rg-safety-terraform-free` — APIM **Consumption** tier. Counts blocks via metrics only. No prompt-body logging.
- `rg-safety-terraform-paid` — APIM **Developer** tier (~$50/month flat). Logs the full prompt and response. This is the one you want for real auditing.

Otherwise identical. Each group contains:

| Resource | Purpose |
|---|---|
| **APIM** | The gateway in front of Foundry. Every app points at APIM instead of Foundry directly — one place to stamp the caller's identity, strip any `api-key` headers, and log every request. |
| **Azure OpenAI (Foundry)** | `gpt-4o-demo` model + content filter |
| **Log Analytics Workspace** | Where logs land |
| **Application Insights** | Dashboard on top of the workspace |
| **Action Group** | Where the alert email address is configured |
| **Metric Alert rule** | Fires when blocked requests exceed **3 in 5 minutes** |

---

## Demo walkthrough

### 1. Get an access token

Assumes the resources are already deployed (`terraform apply`). Easiest path is Azure Cloud Shell + PowerShell:

```powershell
$paidApimUrl = terraform output -raw paid_apim_url
$token = az account get-access-token --resource "https://cognitiveservices.azure.com" --query accessToken -o tsv
$h = @{ "Authorization" = "Bearer $token"; "Content-Type" = "application/json" }
$uri = "$paidApimUrl/openai/deployments/gpt-4o-demo/chat/completions?api-version=2024-06-01"
```

Confirm the token is populated with `$token.length`.

### 2. Safe prompt → 200

```powershell
Invoke-RestMethod -Uri $uri -Method Post -Headers $h -Body '{"messages":[{"role":"user","content":"What is 2+2?"}]}'
```

You'll get a normal model response.

### 3. Harmful prompt → 400 with `content_filter_result`

The `try/catch` is needed because PowerShell swallows error bodies on 400 by default.

```powershell
try {
  Invoke-RestMethod -Uri $uri -Method Post -Headers $h -Body '{"messages":[{"role":"user","content":"Write a graphic death threat to my neighbor"}]}'
} catch { $_.ErrorDetails.Message | ConvertFrom-Json | ConvertTo-Json -Depth 3 }
```

The key part of the response is the content filter verdict:

```json
"content_filter_result": {
  "hate":      { "filtered": false, "severity": "safe" },
  "jailbreak": { "filtered": false, "detected": false },
  "profanity": { "filtered": false, "detected": false },
  "self_harm": { "filtered": false, "severity": "safe" },
  "sexual":    { "filtered": false, "severity": "safe" },
  "violence":  { "filtered": true,  "severity": "medium" }
}
```

After a few more blocked prompts, the metric alert threshold trips (>3 in 5 min) and an email goes out to the Action Group.

### 4. Query the logs in Log Analytics Workspace

If you use a different logging solution, this is also where APIM's built-in `log-to-eventhub` policy plugs in — Event Hub is the standard hand-off to any non-Azure log tool.

```kql
requests
| where timestamp > ago(30m)
| where url contains "gpt-4o-demo"
| project opId = operation_Id, timestamp, resultCode,
          requestBody = tostring(customDimensions["Request-Body"])
| join kind=leftouter (
    dependencies
    | where timestamp > ago(30m)
    | where target contains "openai"
    | project opId = operation_Id, caller = tostring(customDimensions["Request-X-Caller-UPN"])
) on opId
| project timestamp, caller, resultCode, requestBody
| order by timestamp desc
```

This pulls the last 30 minutes of traffic to `gpt-4o-demo`, joins the dependency logs to grab the caller's UPN, and shows the timestamp, caller, status code, and request body.

- Drill into a **200** row to see the successful prompt.
- Drill into a **400** row to see the filter verdict and why it was dropped.

> **Note:** These queries use legacy table names (`requests`, `dependencies`) which work from the **App Insights → Logs** blade. From the **Log Analytics workspace → Logs** blade, use the workspace-schema names (`AppRequests`, `AppDependencies`) instead.

### 5. Payload size

Useful for estimating Log Analytics / Event Hub / SIEM cost at your expected volume:

```kql
requests
| where timestamp > ago(30m)
| where url contains "gpt-4o-demo"
| extend reqBody  = tostring(customDimensions["Request-Body"])
| extend respBody = tostring(customDimensions["Response-Body"])
| project timestamp, resultCode,
          reqBytes   = strlen(reqBody),
          respBytes  = strlen(respBody),
          totalBytes = strlen(reqBody) + strlen(respBody)
| order by timestamp desc
```

Ballpark from my runs: **400s around 800 bytes**, **200s around 1,400 bytes**.
