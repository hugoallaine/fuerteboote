# Contributing

Reviews, tests on real hardware and fixes are all welcome. For vulnerabilities, see
[SECURITY.md](SECURITY.md).

## Running the tests

They need x86_64 Linux with Nix and KVM (`/dev/kvm`):

```sh
nix build .#checks.x86_64-linux.self-heal -L   # one test
nix flake check -L --max-jobs 4                # everything, about 5 minutes
```

A test that already passed is not run again; add `--rebuild` to `nix build` to force it (its
disk image is still reused).

CI runs all of them on nixos-unstable and on the latest stable NixOS, for every pull request
that changes more than the documentation.

## Pull requests

- Keep them small, one topic each. For anything big, open an issue or a discussion first.
- Any change to what gets signed, or to what GRUB or the firmware trusts, needs a VM test
  in `nix/tests.nix` that fails without the change. Such changes are reviewed line by line.
- Do not add a way to turn signature checks off.
- AI-assisted changes are fine (this project is one): say so, and only submit code that
  you understand, have tested and can explain.
