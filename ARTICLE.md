---
id: aigw-private-hosts
title: Which private custom hosts a hybrid AI Gateway saves and calls (SCM allowlist vs TRUSTED_CUSTOM_HOSTS)
area: aigw
type: behavior            # guide | behavior | capability | limitation | workaround | position
status: verified          # verified | reported | stale | superseded | retracted
visibility: public        # internal | public
verified: 2026-12-17      # YYYY-MM-DD: date of the newest private evidence folder; empty if never tested
versions:                 # component: version, as confirmed by that evidence
  aigw-image: 2.27.0
  aigw-image-vault-addr: 2.35.0   # the secret reference Vault address finding only
  aigw-image-open-cells: 2.36.0   # the 2026-12-17 private MCP host, open cells and webhook URL findings only
  scm-admin-api: 2026-12-17       # the MCP auth URL (oauth_client_credentials token_endpoint) allowlist finding only
  airs-cli: 9.5.0
source:                   # required when status is reported: where the claim came from
related: [aigw-hybrid-egress]             # other article IDs
supersedes: []
superseded_by:
tags: [ssrf, custom-hosts, hybrid, eks, scm, egress-allowlist]
---
Metadata for this article, read by `kb`, Obsidian Dataview and agents. The content is in [README.md](README.md).
