# aigw-private-hosts

Test which private hosts a hybrid Prisma AIRS AI Gateway will save and call, given its SSRF protection.

> **Not official. Not a product. No support. Use at your own risk.** A personal lab test tool, not affiliated with or
> endorsed by Palo Alto Networks or Portkey. MIT licensed; see [LICENSE](LICENSE).

## What is this?

A small test kit for the AI Gateway's SSRF protection. It shows which private (internal) LLM endpoints a hybrid
Prisma AIRS AI Gateway will actually connect to, and which of its two trust lists controls that:

- **The SCM org allowlist** ("private egress URLs"): set in Strata Cloud Manager, or through
  `GET/POST /ai_gw/admin/v2/egress-allowlist` and `DELETE …/{id}` on `api.apps.paloaltonetworks.com`.
- **The gateway env var `TRUSTED_CUSTOM_HOSTS`**: set on the hybrid gateway (data plane) deployment. Documented in
  [Custom hosts → Trusted custom hosts (allowlist)](https://portkey.ai/docs/product/ai-gateway/custom-hosts#trusted-custom-hosts-allowlist).

Background: [Custom hosts](https://portkey.ai/docs/product/ai-gateway/custom-hosts) covers how the gateway validates custom host URLs, what is blocked, and which
blocks can't be overridden. At the time of testing it doesn't mention the SCM org allowlist.

It deploys a mock LLM into the gateway's Kubernetes cluster, creates AI Gateway integrations that point at it by
every kind of private address (IP, cluster DNS, VPC DNS), and calls each one through the gateway. The mock's reply
names the address the gateway dialled, so every result is observed, not inferred.

Not covered here: the network egress the gateway itself needs (control plane, management plane, image registries, model pricing) through a firewall or proxy; see `aigw-hybrid-egress`. A custom host on both trust lists still has to be reachable through your network.

## Why?

SCM refuses to save an integration whose custom host is a private IP or internal name (AB01), and used to offer no way
around that. A new SCM setting, the org egress allowlist, now allows them. It is lightly documented, and the gateway
still has its own trust list. It isn't obvious which one does what, so this kit tests every combination:

- Which custom hosts can be **saved** in an integration, with and without an SCM entry?
- Which ones does the gateway **call**, with and without a `TRUSTED_CUSTOM_HOSTS` entry?
- Which private address forms never work, whatever you configure?

## Summary

Tested on gateway 2.26.0 (2026-10-06) and 2.27.0 (2026-10-09), in two lab tenants, and the open cells again on 2.36.0
(2026-12-17, AKS); behaviour may change in later releases. Details are in [Findings](#findings), which also covers
webhook guardrail URLs (2.27.0, 2026-10-13; 2.36.0, 2026-12-17). They follow the same call rules. In 2026-10 SCM saved
any webhook URL; by 2026-12-17 it checks them against the allowlist like any other custom host.

| | SCM org allowlist | `TRUSTED_CUSTOM_HOSTS` env var |
|---|---|---|
| **Where it's set** | SCM UI or the egress-allowlist API (per org) | Gateway deployment, e.g. Helm values (per gateway); needs a redeploy |
| **What it affects** | Whether an integration (or webhook guardrail) with a custom host can be **saved** (or its base URL edited); by 2026-12 this covers every host, public or private | Whether the gateway will **call** a private custom host |
| **When it's checked** | Save time, in the control plane | Every request, in the gateway |
| **Effect on calls** | None: adding or removing entries doesn't change what the gateway calls | Decides it, apart from a built-in denylist |
| **Entry format** | One host per entry: exact host, IP literal or `*.wildcard` (no CIDR, port or scheme) | Comma-separated: exact hosts, IPs and `*.wildcards` (matched by name suffix; a CIDR had no effect) |

In practice:

| To use a private… | SCM allowlist | `TRUSTED_CUSTOM_HOSTS` |
|---|---|---|
| IP address (pod, ClusterIP, VPC) | **required** (to save) | **required** (to call) |
| In-cluster service as `<svc>.<ns>.svc` | **required** (to save; 2026-10: not needed) | **required** (to call) |
| In-cluster service as `<svc>.<ns>` | 2026-12: fails SCM URL validation whatever the list says (2026-10: saved, no entry) | **required** |
| Private DNS name outside the gateway denylist (e.g. `.corp`, `.lan`) | **required** (to save) | **required** (to call)¹ |
| `*.svc.cluster.local`, `*.compute.internal`, `*.ec2.internal` | **required** (to save; 2026-10: `cluster.local` saved without one) | LLM hosts and webhook URLs: **never work**, the gateway refuses these even when trusted. MCP hosts: `.svc.cluster.local` **works** when trusted (2.26.0, 2.36.0) |
| Public host | **required** (to save; 2026-10: not needed) | not needed |

¹ With an env entry, the gateway passed its trust check for `.corp`, `.lan` and `.internal` names but stopped at DNS
lookup (the test names don't exist), so no request was actually delivered for this row.

## What you need

- A Kubernetes cluster running the hybrid gateway, and a kube context that can create a namespace in it. Tested on
  EKS; on other clusters the AWS-only `vpc-dns` form is skipped (see [Future work](#future-work)).
- Access to change the gateway's `TRUSTED_CUSTOM_HOSTS` and redeploy it (step 5).
- [`airs-cli`](https://github.com/cdot65/prisma-airs-cli) (`npm i -g @cdot65/prisma-airs-cli`) and a tenant config
  JSON for an SCM service account (`mgmtClientId`, `mgmtClientSecret`, `mgmtTsgId`) that can manage AI Gateway
  integrations and the egress allowlist.
- A workspace, and a gateway API key or JWT for that workspace.
- `bash`, `curl`, `jq`.

Script variables:

| Variable | Used by | Required | Meaning |
|---|---|---|---|
| `KCTX` | `deploy.sh`, `teardown.sh` | yes | kube context of the gateway's cluster |
| `NS` | `deploy.sh`, `teardown.sh` | no (`aigw-mock`) | namespace for the mock |
| `CELLS` | `deploy.sh` | no (`none scm env both`) | which cells to deploy |
| `MGMT_CREDS_FILE` | `matrix.sh` | yes | path to the airs-cli tenant config JSON |
| `WS_ID` | `matrix.sh save` | yes | workspace UUID to bind the test integrations to |
| `TAG` | `matrix.sh` | no (`aigw-private-hosts`) | description put on allowlist entries; `scm-del` deletes only these |
| `PUBLIC_URL` | `matrix.sh save` | no (`https://httpbin.org/anything`) | public control endpoint |
| `GW_URL` | `probe.sh` | yes | gateway base URL, e.g. `https://<gateway>` |
| `GW_KEY` | `probe.sh` | yes, for integration rows | gateway API key or JWT for `WS_ID`'s workspace (`matrix.sh probe-key` makes one) |
| `CIDR_BITS` | `matrix.sh env` | no (`32`) | prefix length of the `wcidr` cell's env entries |

## Design

Four cells, each a one-pod Deployment plus a Service, in their own namespace (`aigw-mock`). The namespace must not be
covered by an existing env-var wildcard, such as one for the gateway's own namespace
(`*.<gateway-namespace>.svc.cluster.local`).

| Cell | SCM list | Env var |
|---|---|---|
| `none` | – | – |
| `scm` | ✓ | – |
| `env` | – | ✓ |
| `both` | ✓ | ✓ |

Every cell can be reached six ways, giving six host forms:

| Form | URL |
|---|---|
| `svc-ip` | `http://<ClusterIP>/v1` |
| `svc-fqdn` | `http://mock-<cell>.aigw-mock.svc.cluster.local/v1` |
| `svc-short` | `http://mock-<cell>.aigw-mock.svc/v1` |
| `svc-ns` | `http://mock-<cell>.aigw-mock/v1` (resolved through the gateway pod's DNS search path) |
| `pod-ip` | `http://<pod IP>:8080/v1` |
| `vpc-dns` | `http://ip-a-b-c-d.<region>.compute.internal:8080/v1` (AWS private DNS; `ip-a-b-c-d.ec2.internal` in us-east-1; AWS only) |

The mock listens on 8080 (Service port 80). Both ports are outside the gateway's
[blocked ports](https://portkey.ai/docs/product/ai-gateway/custom-hosts#blocked-ports), which apply even to trusted hosts.

Because each cell has its own addresses, a single gateway env-var state covers all four trust states. A public control
(`tth-public`, `https://httpbin.org/anything` by default) shows that the check only applies to private targets.

Each test target is a saved integration (`tth-<cell>-<form>`) bound to a workspace as a default provider. The probe calls
it as model `@<slug>/gpt-4o`. Saved integrations are used rather than the `x-portkey-custom-host` header because orgs
can block inline config, and because saving is where the SCM list is checked.

The mock (`server.py`, stdlib only) answers OpenAI `…/chat/completions` and Anthropic `…/messages`. Its reply text is
`mock cell=<cell> host=<Host>`, so the gateway's response shows which address it dialled. It logs one JSON line per
request, with header values masked; read them with `kubectl logs -n aigw-mock -l app=aigw-private-hosts-mock`.

**Webhook guardrail URLs** use the same cells and host forms, with `/webhook` in place of `/v1`. `matrix.sh wh-save`
creates, per row, a webhook guardrail (`tth-wh-<cell>-<form>`, `failOnError: true`), a config that runs it as an input
guardrail, and a service key for that config. The mock answers the webhook with `verdict: false` and its usual text, so
a reached webhook shows up as a 446 that names the address. A refused URL also gives a 446, with the gateway's reason
instead. Either way the config's upstream is never called. `tth-wh-public` (`PUBLIC_WEBHOOK_URL`, default `PUBLIC_URL`)
is the public control.

**Wildcard cells** test whether one `TRUSTED_CUSTOM_HOSTS` entry can cover a whole namespace or address range. Each
runs in its own namespace, so its wildcard covers nothing else:

| Cell | Namespace (suggested) | Env entry from `matrix.sh env` | SCM list |
|---|---|---|---|
| `wsvc` | `aigw-mock-wsvc` | `*.aigw-mock-wsvc.svc` | – |
| `wns` | `aigw-mock-wns` | `*.aigw-mock-wns` | – |
| `wcidr` | `aigw-mock-wcidr` | `<ClusterIP>/<bits>` and `<pod IP>/<bits>` (`CIDR_BITS`, default 32) | its two IPs, so its integrations save |

Every wildcard cell still gets all six host forms, so the forms an entry shouldn't match act as controls. For example,
`*.<ns>.svc` against `<svc>.<ns>`, or a CIDR against the cell's DNS names (which would show whether the gateway checks
the name or the address it resolves to). `matrix.sh env` warns if a `wcidr` range also covers another cell's IP.

## Run

| Step | Where | Command |
|---|---|---|
| 1. Deploy the mock | kubectl host | `KCTX=<ctx> bash deploy.sh > hosts.tsv`. Optional wildcard cells: `for c in wsvc wns wcidr; do KCTX=<ctx> NS=aigw-mock-$c CELLS=$c bash deploy.sh; done >> hosts.tsv` |
| 2. Add the SCM entries | airs-cli host | `MGMT_CREDS_FILE=<tenant json> bash matrix.sh scm-add hosts.tsv` |
| 3. Save the integrations | airs-cli host | `MGMT_CREDS_FILE=… WS_ID=<workspace uuid> bash matrix.sh save hosts.tsv > results/saved.tsv` |
| 3b. Optional: save the webhook guardrails | airs-cli host | `MGMT_CREDS_FILE=… WS_ID=… bash matrix.sh wh-save hosts.tsv > results/wh-saved.tsv` |
| 4. Probe, env var unchanged | gateway client | `GW_URL=https://<gateway> GW_KEY=<key or JWT> bash probe.sh results/saved.tsv before-env >> results/probe.tsv` (and `probe.sh results/wh-saved.tsv before-env >> results/wh-probe.tsv`, same host as 3b: it reads the keys from `$STATE`) |
| 5. Add the env-var hosts | gateway deploy | `bash matrix.sh env hosts.tsv \| tee results/env.txt`, append that to `TRUSTED_CUSTOM_HOSTS` and redeploy the gateway. If you change the env var again later, save each value the same way (`results/env2.txt`, …) |
| 6. Probe again | gateway client | `… bash probe.sh results/saved.tsv after-env >> results/probe.tsv` (and the same for `results/wh-saved.tsv`) |
| 7. Optional: remove the SCM entries, probe and edit again | both | `matrix.sh scm-del`, then `probe.sh … after-scm-del` and `matrix.sh edit > results/edit.tsv` |
| 8. Clean up | all | revert the env var and redeploy; `matrix.sh scm-del`; `matrix.sh cleanup`; `KCTX=<ctx> bash teardown.sh` (and `NS=aigw-mock-<cell>` for each wildcard cell) |

**Blocked-port and IP-literal re-test (gateway 2.36.0 and later).** These scenarios check the 2.36.0 changes: a private target on a blocked non-HTTP port needs an exact `host:port` entry, requests sent straight to an IP are checked at connection time, and custom hosts must be on the SCM egress allowlist.

- Blocked port: `CELLS="port portx" KCTX=<ctx> bash deploy.sh >> hosts.tsv` adds two cells whose addresses are also served on port 9000 (`*-9000` forms). `matrix.sh env` puts the bare hosts in the env output for both, plus exact `host:9000` entries for `portx` only. Then run steps 2 to 6 as usual: `port` shows a trusted host on a blocked port without a port entry, `portx` shows it with one.
- IP literal: `GW_URL=… GW_KEY=… bash retest.sh ip-literal hosts.tsv before-env` (and `after-env`) sends the `none` and `env` cells' IPs as an inline `x-portkey-custom-host`, with no saved integration.
- Public host off the SCM allowlist: `MGMT_CREDS_FILE=… bash retest.sh egress-public` saves a public custom host with and without an allowlist entry. It names its objects `kbp-<run id>-<n>` and removes them on exit.

The `matrix.sh save` output records whether SCM accepted each custom host, and the reason when it refused. In `probe.sh`
output, each row is `reached` (the mock answered), `refused` (the gateway returned "Invalid custom host", or for a
webhook "rejected by SSRF policy") or `error` (for example the gateway's DNS-rebinding block, a name that doesn't
resolve, or a webhook `fetch failed`). `matrix.sh edit` output has one row
per integration and edit kind (`description`, or `base-url` re-set to the same URL): `ok`, or `refused` with the reason.

`matrix.sh` tags everything it creates: allowlist entries get the description `aigw-private-hosts` and integrations get
the `tth-` slug prefix. Webhook guardrails, configs and keys are named `tth-wh-*`, and their ids are kept in `$STATE`
(default `~/.local/state/aigw-private-hosts`, with the key secrets). `scm-del` and `cleanup` delete only tagged objects
(`cleanup` deletes the `tth-wh-*` objects recorded in `$STATE`). Every probe request carries a readable
`x-portkey-trace-id` (`aigw-private-hosts-<label>-<slug>`).

Pod IPs change if a pod restarts, so keep the mock pods up between steps 1 and 8. The mock costs almost nothing to run:
four pods at 10m CPU / 32Mi each.

`hosts*.tsv` and `results/` hold tenant addresses and are gitignored.

The allowlist `GET` returns 20 entries per page by default. Pass `?page_size=100` (the largest value it accepts) to see
them all.

## Findings

Tested 2026-10-06 against gateway 2.26.0 and 2026-10-09 against 2.27.0, on EKS in two lab tenants, with the same
results. Namespace wildcards, CIDRs and webhook URLs were added 2026-10-13 (2.27.0), secret reference Vault addresses
2026-12-04 (2.35.0). Everything below was observed through the API and the probe, except where marked *(image inspection)* or
*(2.26.0 only)*.

The control plane checks the SCM list when an integration is saved. The gateway checks only `TRUSTED_CUSTOM_HOSTS`,
when it is called. *(image inspection)* The bundled code in the 2.26.0 and 2.27.0 gateway images has no reference to
the egress allowlist; `TRUSTED_CUSTOM_HOSTS` is its only custom-host trust setting.

**Saving an integration (SCM control plane)**

| Custom host | Without an SCM entry | With an SCM entry |
|---|---|---|
| Public hostname or public IP | saved (2026-10; since then refused, see [Changes since 2.35.0](#changes-since-2350-release-notes-and-docs-not-yet-tested)) | – |
| Private IP (ClusterIP, pod IP), `127.0.0.1` | refused (AB01) | saved (exact IP only; a neighbouring IP is still refused) |
| `*.svc`, `*.svc.cluster.local`, `<svc>.<ns>` | saved (2026-10; by 2026-12-17 `.svc` and `.svc.cluster.local` are refused and `<svc>.<ns>` fails URL validation, see below) | – |
| `*.compute.internal`, `*.ec2.internal`, other `.internal`, `.corp`, `.lan`, `localhost` | refused (AB01) | saved (exact or `*.` wildcard; `*.example.corp` also matched `example.corp`) |
| Edit the base URL of a saved private-IP integration (even unchanged) after its SCM entry is removed | refused (AB01) | – |
| Edit only the description of that integration | allowed | – |

What the SCM list itself accepts:
- Accepted: exact hosts, IP literals and `*.` wildcards, including very broad ones like `*.com` and `*.internal`.
- Refused: comma lists, CIDRs, a port (`host:port`), a scheme or URL, a bare `*`, `169.254.169.254`, `metadata.google.internal` and a `nip.io` name.

**Calling the integration (gateway)**

| Custom host | Not in env | In env |
|---|---|---|
| Public host | reached | – |
| Private IP | refused, "Invalid custom host" | **reached**, but only if SCM let it be saved first. Removing the SCM entry later doesn't affect calls. |
| `<svc>.<ns>.svc`, `<svc>.<ns>` | refused (DNS-rebinding block) | **reached**, with an exact entry or a wildcard of the same form: `*.<ns>.svc` covers `<svc>.<ns>.svc` and `*.<ns>` covers `<svc>.<ns>`, but neither covers the other form |
| Private IP or in-cluster name, env has only a CIDR covering its address (`/24` tested) | – | **still refused**: the CIDR had no effect, for IP URLs or for names resolving into it |
| `*.svc.cluster.local`, `*.compute.internal` | refused | **still refused**, with exact or wildcard entries |
| `*.ec2.internal` | refused | **still refused**, with a wildcard entry |
| Other private names (`.corp`, `.lan`, other `.internal`) | refused | passes the gateway check (the env wildcard works; the test names don't resolve) |
| `localhost`, `127.0.0.1` | refused | passes the gateway check, and the gateway connects to **its own** loopback (inside the gateway pod) |
| SCM entry only, any form | refused | – |

The "still refused" rows match the documented [blocked hostname suffixes](https://portkey.ai/docs/product/ai-gateway/custom-hosts#blocked-hostname-suffixes), which
include `cluster.local`, `compute.internal` and `ec2.internal` and "run **before** the trusted-host allowlist and cannot
be overridden". *(image inspection)* 2.27.0 has the same list. The other results also match the
[custom hosts docs](https://portkey.ai/docs/product/ai-gateway/custom-hosts):
- private IPs and internal TLDs (`.internal`, `.corp`, `.lan`) are blocked unless trusted;
- nip.io-style names and IMDS are always blocked.

The docs don't cover the SCM allowlist or the save-time check.

What this means:
- **Private IPs need both lists:** the SCM list so the integration can be saved, and `TRUSTED_CUSTOM_HOSTS` so the gateway will call it.
- **Use a name the gateway can trust.** In-cluster LLM upstreams should be addressed as `<svc>.<ns>.svc` or `<svc>.<ns>`, not `.svc.cluster.local`. Both save without an SCM entry and need only an env entry.
- **One entry per namespace and form.** `*.<ns>.svc` trusts every Service in that namespace as `<svc>.<ns>.svc`, so new Services need no gateway change. Wildcards match the name as written: `<svc>.<ns>` needs `*.<ns>` as well, and a trusted name passes although it resolves to a private ClusterIP. There's no range form: IPs need exact entries.
- **SCM accepts integrations that can never work.** It saves `.svc.cluster.local` hosts with no list entry, and `*.compute.internal` hosts once listed, but the gateway always refuses them.
- **Don't trust loopback.** `127.0.0.1` or `localhost` in `TRUSTED_CUSTOM_HOSTS` (plus an SCM entry) lets an integration reach whatever listens on the gateway pod's own loopback.
- **Secret reference Vault addresses are different too** (2.35.0): trusted `.svc.cluster.local` names work there; see
  below.
- **MCP is different.** In the same deployment (2.26.0), MCP servers on `*.<gateway-namespace>.svc.cluster.local` work through the gateway's MCP endpoint with an env wildcard, so this denylist doesn't apply to the MCP path. Confirmed on 2.36.0 (2026-12-17) for a `.svc.cluster.local` MCP host in another namespace; see below.

**Webhook guardrail URLs (gateway)**

Tested 2026-10-13 against 2.27.0 on EKS, with a webhook guardrail (`default.webhook`, `failOnError: true`) per cell
and host form (step 3b), and separately with a real webhook in the gateway's own namespace.

| Webhook URL | Not in env | In env |
|---|---|---|
| Public host | reached | – |
| Private IP (ClusterIP, pod IP) | refused, "rejected by SSRF policy" | **reached** (no SCM entry needed) |
| `<svc>.<ns>.svc`, `<svc>.<ns>` | error, "fetch failed" | **reached**, with an exact entry or a wildcard of the same form (as for integrations) |
| Private IP or in-cluster name, env has only a CIDR covering its address | – | **still refused** |
| `*.svc.cluster.local`, `*.compute.internal` | refused, "rejected by SSRF policy" | **still refused**, with exact or wildcard entries |
| SCM entry only, any form | as "not in env" | – |

- **SCM didn't check webhook URLs** (2026-10; no longer true by 2026-12-17, see below). It saved every one of them, including private IPs and `*.compute.internal` names
  with no allowlist entry.
- The gateway reports the reason as `Webhook error: <reason>` in the guardrail result. A refused or failed webhook
  gives 446 with `failOnError: true`, and 200 with no webhook rule applied with `failOnError: false`. The mock received
  a request only for the "reached" rows.
- `fetch failed` is also what a trusted webhook URL gives when nothing answers (a Service with no endpoints), so on its
  own it doesn't tell an untrusted `.svc` name from a webhook that's down.

So webhook URLs follow the same call rules as integration custom hosts: `TRUSTED_CUSTOM_HOSTS` decides, and the
`cluster.local` block applies (unlike MCP, an env wildcard doesn't get past it). Address an in-cluster webhook as
`<svc>.<ns>.svc` or `<svc>.<ns>` with an exact env entry, or `*.<ns>.svc` / `*.<ns>` for the whole namespace. The difference is that SCM has no save-time check, so a
private-IP webhook needs only the env entry.

**Secret reference Vault address (gateway)**

Tested 2026-12-04 against 2.35.0 on EKS: a `hashicorp_vault` secret reference (`vault_auth_type: kubernetes`) whose
`vault_addr` points at a Vault-compatible Service in the cluster, mapped into an MCP integration. Not run with this
kit's mock; one run, one entry per form.

| `vault_addr` host | In env (exact entry) | Result |
|---|---|---|
| `<svc>.<ns>.svc` | yes | resolved |
| `<svc>.<ns>.svc.cluster.local` | yes | **resolved** |
| `<svc>.<ns>` | no | refused: `SSRF block: DNS resolution rejected`, then `HashiCorp Vault Kubernetes auth error: fetch failed` |

- `TRUSTED_CUSTOM_HOSTS` decides here too, but the `cluster.local` block **doesn't apply**: a trusted
  `.svc.cluster.local` Vault address works, unlike integration custom hosts and webhook URLs. *(image inspection)* The
  Vault fetch uses the gateway's SSRF-checking DNS lookup but not the suffix denylist.
- A refused Vault address isn't an error to the client: the gateway logs it and skips the mapping, and the request goes
  upstream without the mapped value.
- Not tested: wildcard entries, private IP literals, Azure Key Vault URLs.

**MCP auth URL on a public host, management plane (tested 2026-12-17, SCM admin API; lab gateway 2.36.0).** Creating an MCP integration with `auth_type: oauth_client_credentials` and `token_endpoint` `https://login.microsoftonline.com/<tenant id>/oauth2/v2.0/token` was refused (HTTP 400) with `Invalid or unsafe custom host: <token endpoint URL> is not in your organisation's allowed hosts`. After `login.microsoftonline.com` was added to the org egress allowlist, the same request succeeded. So the rule in the next section ("public hosts included") also covers this MCP auth URL, and it's checked when the integration is saved, before any gateway sees it. Two traps on the way: `airs-cli gateway egress-allowlist create` prints a status line before its JSON, so piping it to `jq` makes a successful create look like an error; and a second create of the same domain is refused with HTTP 400 `AB01`. `airs-cli gateway egress-allowlist list` returns at most 20 entries ("the API offers no continuation"); `GET /ai_gw/admin/v2/egress-allowlist?page_size=100` returns them all, so check there before concluding a domain is missing. Not checked: `external_auth_config` endpoints and `jwt_validation.jwksUri` (the same check is likely; add the IdP host before saving either).

**Private MCP host: the SCM list doesn't replace `TRUSTED_CUSTOM_HOSTS` (tested 2026-12-17, gateway 2.36.0 on AKS).** The gateway had `TRUSTED_CUSTOM_HOSTS=*.mcp-echo.svc`, and the org list already had `echo.mcp-echo.svc`. Two MCP integrations (auth none) pointed at the same in-cluster Service:

| Upstream URL | Save, no SCM entry | Save, with SCM entry | MCP `initialize` through the gateway |
|---|---|---|---|
| `http://echo.mcp-echo.svc:8080/mcp` (in env) | – (already listed) | saved | **200** from the server |
| `http://echo.mcp-echo.svc.cluster.local:8080/mcp` (not in env) | refused, `not in your organisation's allowed hosts` | saved | **500** `Failed to restore session`; gateway log `SSRF block: DNS resolution rejected` |
| `http://echo.mcp-echo:8080/mcp` (`<svc>.<ns>`) | refused, `Validation failed … Invalid value` (`url`) | still refused | – |

- **On 2.36.0 a private host needs both lists**: the org egress allowlist so the integration can be saved, and `TRUSTED_CUSTOM_HOSTS` so the gateway will call it. The SCM list alone gives an integration that saves and then fails at the first call. *(image inspection)* The 2.36.0 bundle still has no reference to the egress allowlist; its DNS lookup drops private addresses unless the host is trusted through `TRUSTED_CUSTOM_HOSTS` (or the built-in provider list).
- **Public hosts need only the SCM list.** Nothing on the gateway side changes for them.
- **Save-time changes since 2026-10:** `.svc.cluster.local` hosts are now refused without a list entry (2026-10: saved), and a `<svc>.<ns>` host fails URL validation whatever the list says. `<svc>.<ns>.svc` also needs an entry now (next paragraph).
- The MCP path got as far as DNS for a `.svc.cluster.local` name, so the blocked-suffix list didn't stop it there, as on 2.26.0. With an env entry covering that name it works (next paragraph).
- `airs-cli gateway egress-allowlist delete` refuses to run non-interactively without `--force`.

**Open cells on 2.36.0 (tested 2026-12-17, gateway 2.36.0 on AKS).** One variable per cell; the gateway started with `TRUSTED_CUSTOM_HOSTS=*.mcp-echo.svc,<one other host>`, and the env entries below were added for one rollout and then removed. MCP integrations used auth none and were called with `initialize` and `tools/call`. Allowlist entries were added only for the run.

| Cell | Save without an SCM entry | Save with an SCM entry | Call, host not in env | Call, host in env |
|---|---|---|---|---|
| MCP host `<svc>.<ns>.svc`, namespace with no entry and none seeded | **refused**, `not in your organisation's allowed hosts` | saved | **500** `Failed to restore session`; gateway log `SSRF block: DNS resolution rejected` | **200**, tool call answered (`*.<ns>.svc`) |
| MCP host `<svc>.<ns>.svc.cluster.local` | refused | saved | 500, same SSRF block | **200**, tool call answered (`*.<ns>.svc.cluster.local`) |
| Webhook guardrail URL `http://<svc>.<ns>.svc:8080/` (workspace guardrail, `target: mcp_tools`, mapped onto an MCP integration) | **refused**, HTTP 400 `AB01` `not in your organisation's allowed hosts` | saved | – | **reached**: the webhook got the before and after hooks of each `tools/call` |
| Public MCP server, public HTTPS URL, not on the list | **refused**, same message | – (control: a listed public MCP host saved) | – | – |

- **SCM now checks every custom host at save**, including `<svc>.<ns>.svc` names (2026-10: saved without an entry) and webhook guardrail URLs (2026-10: never checked). So on 2.36.0 an in-cluster MCP server or webhook needs both lists, like a private IP.
- **The call is still decided by `TRUSTED_CUSTOM_HOSTS` alone.** After the webhook's allowlist entry was deleted, with the guardrail still saved, the next tool call still reached the webhook.
- **A trusted `.svc.cluster.local` MCP host works on 2.36.0**, as on 2.26.0: the blocked-suffix list doesn't apply on the MCP path. For LLM integration hosts and webhook URLs the 2.27.0 result ("never works") stands; not re-tested on 2.36.0.
- `airs-cli gateway guardrails create` reports this refusal only as `API error 400 (errorCode: AB01)`; the API response body carries the reason.
- A save straight after adding an allowlist entry was sometimes still refused; it went through 6 to 17 s later. Retry before concluding the entry doesn't match.
- Not tested: a webhook URL the env doesn't cover, on 2.36.0; org-level (admin API) guardrails; webhooks on the LLM path.

### Changes since 2.35.0 (release notes and docs, not yet tested)

From the gateway release notes for 2.35.0 (2026-12-03) and 2.36.0 (2026-12-10) and the [custom hosts docs](https://portkey.ai/docs/product/ai-gateway/custom-hosts) as updated on 2026-12-10. None of this has been re-tested with this kit yet; the scenarios for it are prepared (`retest.sh`, the `port`/`portx` cells).

- **Public hosts and the SCM list.** The docs now say a custom host saved on a provider, model or config must be on the org's egress allowlist, public hosts included. In one lab tenant on 2026-12-07 an MCP integration with a public URL was refused (AB01) until its host was added, while public hosts the allowlist had been seeded with (entries described "Seeded from existing configuration") saved. The 2026-10 result above ("public host: saved") predates this. Confirmed on 2026-12-17 for a public MCP server and a public HTTPS URL (see [Open cells on 2.36.0](#findings)).
- **IP literals are checked when the connection opens (2.36.0).** Requests sent straight to an IP address get the same private-network checks as hostnames at connection time; a private IP needs a `TRUSTED_CUSTOM_HOSTS` entry. This kit already saw private IPs refused without one (request-time check).
- **Blocked ports (2.36.0).** A private target on a blocked non-HTTP port (for example 9000, 9200, 5432, 6379) needs the exact `<host>:<port>` in `TRUSTED_CUSTOM_HOSTS`, even for a hostname that's already trusted; an exact `host:port` entry is a new entry format. HTTP ports (80, 443, 8000, 8080, 8443) are unaffected, which covers this kit's mock (8080).
- **Built-in provider endpoints.** `TRUSTED_CUSTOM_HOSTS` entries are merged with a built-in list of provider endpoints the gateway always trusts (Bedrock, Azure OpenAI, Vertex AI, the AIRS API and others), so a provider reached over PrivateLink or a private endpoint needs no entry. Hostnames you configure yourself (VPC endpoint URLs, FIPS or sovereign-cloud hosts) still do.
- **MCP auth URLs (2.35.0, 2.36.0).** The gateway checks the auth URLs configured on an MCP server (authorize, token, registration, revocation, JWT introspection, JWKS) and, from 2.36.0, OAuth URLs a server advertises on another origin: they must use `https` and pass the private-network checks, or they're ignored. An internal or `http` identity provider needs a `TRUSTED_CUSTOM_HOSTS` entry.
- Endpoints set in gateway environment variables (OpenTelemetry, a custom S3 log store and so on) need no change, per the 2.36.0 notes.

## Future work

**AKS and GKE.** The kit itself is plain Kubernetes, but it has only been run on EKS. To cover the other two:

- **Cloud private-DNS form.** On AKS and GKE, pods have no per-pod VPC DNS name. The private DNS names belong to nodes
  (VMs), so a node-DNS form would replace `vpc-dns`:
  - AKS: `<vm>.internal.cloudapp.net`. `internal.cloudapp.net` is a documented
    [blocked hostname suffix](https://portkey.ai/docs/product/ai-gateway/custom-hosts#blocked-hostname-suffixes), so this is expected to be refused even when trusted.
  - GKE: `<vm>.<zone>.c.<project>.internal`. Only GCP's metadata names are blocked suffixes. Other `.internal` names
    fall under the [blocked internal TLDs](https://portkey.ai/docs/product/ai-gateway/custom-hosts#blocked-internal-tlds), which a `TRUSTED_CUSTOM_HOSTS` entry overrides,
    so this is expected to work with an env entry.

  The node would need to run something listening on a test port, for example a `hostPort` on the mock pod.
- **Pod IPs.** AKS with kubenet or CNI overlay gives pods overlay addresses (e.g. 10.244.x), not VNet addresses. They
  are still private, so the IP rows should behave the same, but this is unverified.
- **Cluster defaults that can hide results:**
  - default-deny NetworkPolicy (Calico, Cilium or Azure NPM) between the gateway and `aigw-mock`;
  - no Docker Hub access for the mock image (use a mirror);
  - GKE Autopilot raising resource requests (harmless).
