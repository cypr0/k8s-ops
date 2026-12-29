# Web Key Directory (PGP keys)

> **Namespace**  `mail`
> **Source**     plain manifests (`kubernetes/apps/mail/wkd/`), image `nginxinc/nginx-unprivileged`
> **Hostname**   `openpgpkey.${SECRET_DOMAIN}`, `openpgpkey.${SECRET_SECOND_DOMAIN}` — public, via `envoy-external`

## What it does here
Publishes the public PGP keys of `security@${SECRET_DOMAIN}` and `mail@${SECRET_SECOND_DOMAIN}`. Mail clients that support the Web Key Directory find the right key from the address alone.

## Architecture at a glance
- **Depends on:** ExternalSecret → 1Password item `wkd` (fields `SECURITY_KEY` and `MAIL_KEY`, binary public keys in Base64), `envoy-external`, `cloudflare-tunnel`, `cloudflare-dns`.
- **Depended on by:** nothing in-cluster; external senders.
- Uses the draft's "advanced method" with its own `openpgpkey` host, so it needs no website on the domain itself.
- The private keys, their passphrases and the revocation certificates are in the 1Password vault `Private`, which the cluster cannot read. For reading mail, a private key is also imported into Roundcube (Enigma plugin, `/data/gpg/<mailbox>` on the `mailu-storage` volume), protected by its passphrase.

## Repo layout
| File | Purpose |
| --- | --- |
| `kubernetes/apps/mail/wkd/ks.yaml` | Flux Kustomization |
| `kubernetes/apps/mail/wkd/app/externalsecret.yaml` | Public keys from 1Password |
| `kubernetes/apps/mail/wkd/app/deployment.yaml` | nginx Deployment + Service; maps each key to its hashed file name |
| `kubernetes/apps/mail/wkd/app/nginx.conf` | Server configuration |
| `kubernetes/apps/mail/wkd/app/httproute.yaml` | Both `openpgpkey` hosts |
| `kubernetes/apps/mail/wkd/app/ciliumnetworkpolicy.yaml` | Ingress from Envoy only, no egress |

## Known quirks
- The keys use `brainpoolP384r1`. Their parameters meet GnuPG's `de-vs` rules, but they were generated with a stock GnuPG, which is not approved software. That does not make them suitable for VS-NfD material.
- Some OpenPGP programs do not support Brainpool curves and cannot encrypt to these keys.
- Keys expire on 2028-12-28.

## Common operations
- Check what the world sees: `gpg --auto-key-locate clear,nodefault,wkd --locate-external-keys security@<domain>`
- Renew a key: extend its expiry with the private key, then replace the field in the 1Password item `wkd`. The pods pick up the new file without a restart.
- Add an address: add a field to the item, an entry in `externalsecret.yaml` and a path in `deployment.yaml`. `gpg-wks-client --print-wkd-hash <address>` prints the file name.
