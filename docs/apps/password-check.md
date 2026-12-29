# password-check

Replaces password expiry (owner's decision of 2026-12-29, following NIST SP 800-63B and the BSI): a password is changed when it is known to be leaked, not after a number of days.

- **What:** every Monday 06:30 the CronJob `password-check` (namespace `security`) reads all password fields of the 1Password vault `Kubernetes` through 1Password Connect and looks them up at Have I Been Pwned.
- **Privacy:** only the first 5 characters of the SHA-1 hash are sent, with padding. The log names the item and field of a hit, never the password.
- **Alert:** a hit or a failed check fails the Job, which raises `KubeJobFailed`. What to do on a hit: set a new password in the service, then in 1Password.
- **Not covered:** passwords outside this vault (personal logins). 1Password's Watchtower reports those.
- **By hand:** `kubectl -n security create job --from=cronjob/password-check password-check-manual`, then read its log.
