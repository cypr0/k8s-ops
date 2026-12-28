# Security policy

Please do not report vulnerabilities in public issues.

Use [private vulnerability reporting](https://github.com/cypr0/k8s-ops/security/advisories/new)
instead. I aim to acknowledge a report within a week. This is a personal project, so there is no
bounty and no service level. Only the current `main` branch is maintained.

This repository describes a live cluster. It holds secrets only in encrypted form (SOPS) or as
references to 1Password. These reports are the most welcome:

- secrets or personal data in plain text, in this repository, its history or its workflow logs
- a service that is reachable from outside without the login or network rule it should have
- a network policy, role or admission policy that allows more than its comment or documentation says
- a workflow that runs code from others with access to this repository

For the restore from backup, see the
[policy of k8s-dr](https://github.com/cypr0/k8s-dr/security/policy). For flaws in the software that
is deployed, please go to that project. Please do not test against the running services; a
description is enough.
