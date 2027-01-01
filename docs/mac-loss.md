# Lost or stolen Mac

What to lock, and which keys to replace in which order, when the admin Mac is gone. Steps 1 and 2 work from a phone. Everything after that needs a computer.

## Prepare (check once a year)

- The Mac shows up at [icloud.com/find](https://www.icloud.com/find) and "Activation Lock Status" is `Enabled` (`system_profiler SPHardwareDataType`).
- A second device can approve Apple Account and 1Password sign-ins without the Mac.
- The 1Password Emergency Kit (Secret Key) can be reached without the Mac and without the cluster.
- The age key of this repository is in 1Password. Without it, neither this repository nor the encrypted config backups can be read.

## How bad is it?

The disk is encrypted (FileVault).

| Situation | Do |
| --- | --- |
| Mac was off, or locked and nobody saw the password | Steps 1 to 3 today, step 4 within a week as a precaution |
| Mac was unlocked, or the password may be known | All steps, at once and in order |

## 1. Lock the Mac (minutes)

1. icloud.com/find: mark the Mac as lost. That locks it with a code as soon as it is online.
2. Erase it there if it will not come back. This cannot be undone. Do not remove the Mac from the account: that would lift the Activation Lock.
3. Report the theft. The serial number is in the Apple Account and on the invoice.

## 2. Close the doors (first hour)

1. **1Password:** remove the Mac under My Profile, sign out all devices. If the Mac was unlocked, change the account password and create a new Secret Key. It holds the SSH keys, so this comes before everything else.
2. **Authentik:** change the password of both own accounts, delete all sessions and the Mac's passkeys. This ends access to all apps and to `kubectl` over OIDC.
3. **VPN:** disable the Mac's WireGuard peer on OPNsense.
4. **GitHub and GitLab:** end all sessions, revoke tokens and app authorizations, and check the last commits and the list of deploy keys. Flux applies what is on `main`, so write access to GitHub is access to the cluster.
5. **Cloudflare, Hetzner, netcup, the S3 provider:** end all sessions.
6. **Mail and Nextcloud:** delete the Mac's app passwords.

## 3. Replace what works without a login (same day)

These are files. They work for whoever has a copy, and signing out does not touch them.

1. **SSH keys:** create new ones in 1Password, replace the public keys on the Proxmox host, dnssrv, the sandbox VM, GitHub and GitLab. Remove the old ones everywhere.
2. **API keys of the firewall:** delete all keys created for work on the Mac.
3. **1Password Connect:** create a new access token and credentials file for the cluster, then delete the old ones. Until the new ones are in place the cluster keeps its present secrets but fetches no changes.
4. **S3 keys:** new keys in the items `intercolo` and `intercolo-copy`, then delete the old ones. Without them the backups cannot be read or deleted.

## 4. Replace the key material of the cluster

The talosconfig and the age key are on the Mac. The admin kubeconfig is only in 1Password, but older Time Machine backups can still hold a copy. Both configs are certificates and cannot be revoked one by one.

**A new age key alone does not help.** This repository is public and keeps its history, so the old key opens every old version forever. The values have to change too.

1. **Talos and Kubernetes CA.** Take an etcd snapshot first. Look at the plan, then run it:

   ```bash
   talosctl rotate-ca --control-plane-nodes <ips> --worker-nodes <ips>
   ```

   ```bash
   talosctl rotate-ca --control-plane-nodes <ips> --worker-nodes <ips> --dry-run=false -o talosconfig.new
   ```

   Pods with a ServiceAccount token may need a restart afterwards. Write the new CAs into `talos/talsecret.sops.yaml` before the next `just talos apply-node`: `talosctl gen secrets --from-controlplane-config` reads them from the machine config of a control plane node. This procedure has not been rehearsed.
2. **age key.** Flux needs both keys for a moment, or it cannot decrypt anything:
   1. Create the new key, store it in 1Password.
   2. Add it as a second line to `age.agekey` in the Secret `sops-age` (namespace `flux-system`).
   3. Put the new public key into `.sops.yaml`, run `sops updatekeys` on every `*.sops.yaml`, and replace the content of `bootstrap/sops-age.sops.yaml`.
   4. Merge, wait until all Kustomizations are ready, then remove the old line.
   5. Put the new public key into the config backup as well.
3. **Values in the SOPS files:**

   | File | Replace |
   | --- | --- |
   | `kubernetes/apps/security/onepassword-connect/app/secret.sops.yaml` | done in step 3 |
   | `kubernetes/apps/cert-manager/cert-manager/app/secret.sops.yaml`, `kubernetes/apps/network/cloudflare-dns/app/secret.sops.yaml` | Cloudflare API tokens |
   | `kubernetes/apps/network/cloudflare-tunnel/app/secret.sops.yaml` | tunnel token |
   | `kubernetes/apps/flux-system/flux-instance/app/secret.sops.yaml` | webhook token, also at GitHub |
   | `bootstrap/github-deploy-key.sops.yaml` | deploy key, also at GitHub |
   | `talos/patches/control-plane/31-etcd-encryption.sops.yaml` | add the new key in front, apply, rewrite all Secrets, remove the old one |
   | `talos/talsecret.sops.yaml` | CAs from step 1, the bootstrap and cluster tokens |
   | `kubernetes/components/sops/cluster-secrets.sops.yaml` | nothing: names and addresses, no credentials |

4. **If 1Password was open on the Mac:** every item of the vault `Kubernetes`. Begin with those that reach outside: mail, S3, Hetzner, Proxmox, Fritzbox, API keys.

## 5. Afterwards

- Wazuh: look at logins, new accounts and changes since the time of the loss. Remove the Mac's agent.
- Kubernetes audit log: requests by the admin certificate.
- Set up the new Mac with `mac-bootstrap`, enroll it in Wazuh and VPN, and correct this page where it was wrong.
