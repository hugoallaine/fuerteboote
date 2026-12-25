# Security policy

This project was built with AI and has not had an independent security audit. Reviews
and attempts to break it are very welcome.

## Reporting a vulnerability

Please **do not open a public issue**. Use GitHub's private form instead:
[report a vulnerability](https://github.com/hugoallaine/fuerteboote/security/advisories/new).

Include what an attacker needs (disk access, root, another OS...), the steps to reproduce,
and the versions of fuerteboote, nixpkgs and GRUB.

You will get a first reply within 3 days. This is a personal project: there is no
guaranteed time for a fix.

## Supported versions

Fixes go to `main` and the next release. Older releases are not patched.

## Scope

Examples of vulnerabilities:

- With Secure Boot on, GRUB loads a file from `/boot` that was modified or not signed by
  this module (other than `grubenv`).
- The module signs content controlled by an attacker.
- A way to get a GRUB shell, edit an entry or turn signature checks off.
- The private signing keys are exposed to unprivileged users.

Not vulnerabilities: the cases already described in the README's
[Security](README.md#security) and [Limits](README.md#limits) sections, such as an
unencrypted root filesystem. If you think one of them is worse than described, please
report it.

Flaws in GRUB, sbctl or nixpkgs themselves should go to those projects; report them here
too if this module makes them exploitable.

Ordinary bugs go to the [public issues](https://github.com/hugoallaine/fuerteboote/issues).
