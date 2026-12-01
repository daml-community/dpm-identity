# `dpm-identity`
The `dpm-identity` respository stores identities and audits as a part of [this](https://github.com/canton-foundation/canton-dev-fund/blob/a51bd2127e5b4157afa1d364b0217f2063bb344d/proposals/2026-07-Obsidian-Package-Distribution.md#milestone-1-keys-repository) proposal.

## Audits are signed with current keys

A pull request to `master` can only add or change an audit report under `audits/dars/<dar-hash>/` when the report is signed by its auditor's current key. The `audit keys` check enforces this rule, with [`ci/check-audit-keys.sh`](./ci/check-audit-keys.sh). The key is current when:

- `identities/<auditor>/<auditor-fingerprint>/key.asc` exists, without a `revoke.json`, both on `master` and in the pull request. A key has to be merged before it can sign reports.
- The key, and the subkey that made the signature, haven't expired when the check runs.

The signer chooses the date of a signature, so a report signed with an expired key and dated before the expiry is rejected too. Once a report is merged, it stays valid after its key expires.

An audit revocation (`<stem>.revoke.json`) must have the `audit-id` of its report, and be signed by the key of its report. It's accepted even when that key has expired or has been revoked, because a revocation only removes trust.

The check runs on `pull_request_target`, so it's always the workflow and the script from `master` that run, and a pull request can't change the check that runs on it. The script needs `git`, `gpg`, `gpgv` and `jq`.

## License

Copyright 2026 Obsidian Systems

Licensed under the [Apache License, Version 2.0](./LICENSE)
