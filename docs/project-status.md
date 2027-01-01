# Project status


## Managed workspace AI routing — 2027-01-01

Implemented runtime changes for scoped workspace gateway access, administrator model policy, credential-free onboarding notifications, and retained development internet access. See [protocol and staged rollout](workspace-ai-gateway-routing.md). Local checks are recorded in the PR; source is not merged or deployed. Companion repositories: ProdHub, prodhub-ai-gateway, prodhub-ai-workspace, cloudedge-deployer and base-helm-charts. No live migration, flag, template or Vault changes performed. Sensitive-content policy implementation and live provider smoke testing remain outstanding.

Validation: all six entrypoint tests and shell syntax checks passed; git diff --check passed. Managed startup and outage tests use a local catalog fixture and stub CLI; a real OpenCode/upstream provider smoke test remains a rollout prerequisite.
