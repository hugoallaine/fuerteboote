{ pkgs, module }:

let
  inherit (pkgs) lib;

  efivar = name: "/sys/firmware/efi/efivars/${name}-8be4df61-93ca-11d2-aa0d-00e098032b8c";
  dbCert = "/var/lib/sbctl/keys/db/db.pem";
  gpgHome = "/var/lib/fuerteboote/gnupg";
  gpgEspHome = "/var/lib/fuerteboote/gnupg-esp";
  shell = "${pkgs.edk2-uefi-shell}/shell.efi";

  baseConfig =
    { pkgs, ... }:
    {
      imports = [ module ];
      virtualisation = {
        useBootLoader = true;
        useEFIBoot = true;
      };
      boot.loader = {
        timeout = 1;
        efi.canTouchEfiVariables = lib.mkDefault true;
        grub = {
          enable = true;
          efiSupport = true;
          device = "nodev";
          secureBoot = {
            enable = true;
            autoEnrollKeys.enable = lib.mkDefault true;
          };
          # Mirror GRUB's output (and errors) on the serial console, keeping gfxterm/themes.
          extraConfig = ''
            serial --unit=0 --speed=115200
            terminal_output --append serial
          '';
        };
      };
      environment.systemPackages = with pkgs; [
        sbsigntool
        gnupg
        grub2
      ];
    };

  prelude = ''
    import time
    from datetime import timedelta

    def efi_byte(name):
        return machine.succeed(f"od -An -t u1 -j 4 -N 1 {name}").strip()

    def assert_secure_boot(expected):
        t.assertEqual(efi_byte("${efivar "SecureBoot"}"), expected)

    def boot():
        machine.wait_for_unit("multi-user.target")

    def reboot():
        machine.shutdown()
        machine.start()
        boot()

    def rebuild():
        return machine.succeed("/run/current-system/bin/switch-to-configuration boot 2>&1")

    def next_entry(title):
        machine.succeed(f"grub-editenv /boot/grub/grubenv set next_entry='{title}'")

    def wait_console(regex, minutes=5):
        machine.wait_for_console_text(regex, timeout=timedelta(minutes=minutes))

    def assert_no_userspace():
        """Cold boot and check that the firmware starts GRUB but nothing reaches userspace.

        GRUB's errors are not on the serial console, so we assert the outcome. A rejected
        initrd still lets the signed kernel start (and panic without a root fs); what must
        never happen is running an init. The console log restarts empty with each start.
        """
        machine.crash()
        machine.start()
        wait_console("grubx64.efi|BOOTX64.EFI")
        time.sleep(90)
        t.assertNotIn("as init process", machine.get_console_log(), "tampered system ran userspace")
  '';

  mkTest =
    name:
    {
      config ? { },
      testScript,
    }:
    pkgs.testers.runNixOSTest {
      name = "fuerteboote-${name}";
      nodes.machine = {
        imports = [
          baseConfig
          config
        ];
      };
      testScript =
        if builtins.isFunction testScript then { nodes, ... }@args: prelude + testScript args else prelude + testScript;
    };

  evalSystem =
    config:
    pkgs.nixos {
      imports = [
        module
        config
      ];
      fileSystems."/" = {
        device = "/dev/vda";
        fsType = "ext4";
      };
      boot.loader.grub = {
        enable = true;
        efiSupport = lib.mkDefault true;
        device = lib.mkDefault "nodev";
        secureBoot.enable = true;
      };
    };

  # Evaluation-only checks: the module must reject unsupported setups, and accept a valid one
  # (so that a rejection is not caused by an unrelated evaluation error).
  evalCheck =
    name: shouldSucceed: config:
    let
      result = builtins.tryEval (evalSystem config).config.system.build.toplevel.drvPath;
    in
    assert lib.assertMsg (result.success == shouldSucceed) "eval-${name}: expected success = ${lib.boolToString shouldSucceed}";
    pkgs.runCommand "fuerteboote-eval-${name}" { } "touch $out";

  # The "no encrypted root" warning must appear exactly when there is no encrypted root.
  evalWarns =
    name: shouldWarn: config:
    let
      warns = lib.any (lib.hasInfix "no encrypted root filesystem") (evalSystem config).config.warnings;
    in
    assert lib.assertMsg (warns == shouldWarn) "eval-${name}: expected warning = ${lib.boolToString shouldWarn}";
    pkgs.runCommand "fuerteboote-eval-${name}" { } "touch $out";

  attacks = {
    grub-cfg = "echo 'set check_signatures=no' >> /boot/grub/grub.cfg";
    initrd = "for f in /boot/kernels/*-initrd; do echo garbage >> $f; done";
    module = "echo garbage >> /boot/grub/x86_64-efi/normal.mod";
    # Valid GPG signature, no Authenticode signature: only the firmware can catch it.
    kernel-unsigned = "for f in /boot/kernels/*-bzImage; do sbattach --remove $f; GNUPGHOME=${gpgHome} gpg --batch --yes --detach-sign -o $f.sig $f; done";
    grub-unsigned = "sbattach --remove /boot/EFI/NixOS-boot/grubx64.efi";
    # GRUB signatures are not bound to file names. ESP binaries (content updated by Windows)
    # get the ESP key: a signature made with it must not authenticate a file as grub.cfg.
    esp-oracle = "{ cat /boot/grub/grub.cfg; echo '# tampered'; } > /root/payload && GNUPGHOME=${gpgEspHome} gpg --batch --yes --detach-sign -o /boot/grub/grub.cfg.sig /root/payload && cp /root/payload /boot/grub/grub.cfg";
    # Same with a file install-grub.pl does not write: background.pn is not the configured
    # background.png, only a prefix of its name.
    leftover-background = "{ cat /boot/grub/grub.cfg; echo '# tampered'; } > /boot/background.pn && /run/current-system/bin/switch-to-configuration boot && cp /boot/background.pn /boot/grub/grub.cfg && { cp /boot/background.pn.sig /boot/grub/grub.cfg.sig || true; }";
  };
in
# VM tests, named after their attribute.
lib.mapAttrs mkTest {
  # First install inside the image build: keys are generated and enrolled, then the
  # machine boots with Secure Boot enforced, a graphical theme, initrd secrets and a
  # specialisation booted once through grubenv (grub-reboot).
  auto-enroll = {
    config =
      { pkgs, ... }:
      {
        boot.loader.grub.theme = "${pkgs.nixos-grub2-theme}";
        boot.initrd.secrets."/etc/initrd-secret" = pkgs.writeText "initrd-secret" "s3cret";
        specialisation.alt.configuration = {
          boot.initrd.kernelModules = [ "loop" ];
          environment.etc."specialisation-name".text = "alt";
        };
      };
    testScript = ''
      import re

      boot()
      assert_secure_boot("1")

      with subtest("GRUB, kernels and config are signed"):
          print(machine.succeed("find /boot -name '*.sig' | sort"))
          machine.succeed("sbverify --cert ${dbCert} /boot/EFI/NixOS-boot/grubx64.efi")
          machine.succeed("for k in /boot/kernels/*-bzImage; do sbverify --cert ${dbCert} $k; done")
          machine.succeed("for f in /boot/kernels/*; do case $f in *.sig) ;; *) test -e $f.sig ;; esac; done")
          machine.succeed("test -e /boot/grub/grub.cfg.sig -a -e /boot/theme/theme.txt.sig")
          machine.succeed("ls /boot/kernels/*-secrets.sig")
          machine.succeed("grep -q 'load_env --skip-sig saved_entry next_entry' /boot/grub/grub.cfg")
          machine.succeed("gpg --homedir ${gpgHome} --verify /boot/grub/grub.cfg.sig /boot/grub/grub.cfg")
          machine.fail("test -e /boot/grub/grubenv.sig")

      with subtest("Rebuilding is idempotent"):
          machine.succeed("NIXOS_INSTALL_BOOTLOADER=1 /run/current-system/bin/switch-to-configuration boot")
          out = rebuild()
          t.assertNotIn("forcing grub-install", out)

      with subtest("Specialisation boots once through next_entry"):
          cfg = machine.succeed("cat /boot/grub/grub.cfg")
          m = re.search(r'menuentry --unrestricted "([^"]*alt[^"]*)"', cfg)
          assert m, "no specialisation entry in grub.cfg"
          title = m.group(1)
          next_entry(title)
          reboot()
          assert_secure_boot("1")
          t.assertEqual(machine.succeed("cat /etc/specialisation-name").strip(), "alt")
          reboot()
          machine.fail("test -e /etc/specialisation-name")
    '';
  };

  # Keys are generated but not enrolled; the user enrolls them by hand.
  manual-enroll = {
    config.boot.loader.grub.secureBoot.autoEnrollKeys.enable = false;
    testScript = ''
      boot()
      assert_secure_boot("0")
      t.assertEqual(efi_byte("${efivar "SetupMode"}"), "1")
      print(machine.succeed("sbctl enroll-keys --microsoft 2>&1"))
      reboot()
      assert_secure_boot("1")
      # The check the README tells users to do.
      status = machine.succeed("sbctl status")
      print(status)
      t.assertRegex(status, r"Setup Mode:\s+✓ Disabled")
      t.assertRegex(status, r"Secure Boot:\s+✓ Enabled")
    '';
  };

  # No NVRAM boot entry: the firmware falls back to \EFI\BOOT\BOOTX64.EFI.
  removable = {
    config.boot.loader = {
      efi.canTouchEfiVariables = false;
      grub.efiInstallAsRemovable = true;
    };
    testScript = ''
      boot()
      assert_secure_boot("1")
      machine.succeed("sbverify --cert ${dbCert} /boot/EFI/BOOT/BOOTX64.EFI")
      reboot()
      assert_secure_boot("1")
    '';
  };

  # os-prober finds a "Windows Boot Manager" (the EDK2 UEFI shell in disguise); another
  # Linux's shim on the ESP (the shell again) gets its own entry.
  os-prober = {
    config = {
      boot.loader.grub.useOSProber = true;
      system.extraDependencies = [ pkgs.edk2-uefi-shell ];
      # An unencrypted partition holding a fake Linux for os-prober to find.
      virtualisation.emptyDiskImages = [ 64 ];
      environment.systemPackages = [ pkgs.openssl ];
    };
    testScript = ''
      import re

      bootmgfw = "/boot/EFI/Microsoft/Boot/bootmgfw.efi"
      boot()
      machine.succeed("mkdir -p /boot/EFI/Microsoft/Boot && touch /boot/EFI/Microsoft/Boot/BCD")
      machine.succeed(f"sbctl sign -o {bootmgfw} ${shell}")
      machine.succeed("mkdir -p /boot/EFI/otherlinux && sbctl sign -o /boot/EFI/otherlinux/shimx64.efi ${shell}")
      # Directory names go into grub.cfg: one with a quote must not.
      machine.succeed("mkdir -p \"/boot/EFI/a'b\" && sbctl sign -o \"/boot/EFI/a'b/shimx64.efi\" ${shell}")

      # os-prober copies kernel parameters from other partitions' grub.cfg into ours unescaped.
      machine.succeed(
          "echo ',,L' | sfdisk -q /dev/vdb && udevadm settle && mkfs.ext4 -q -L evil /dev/vdb1",
          "mkdir -p /mnt/evil && mount /dev/vdb1 /mnt/evil",
          "cd /mnt/evil && mkdir -p etc lib boot/grub && echo 'NAME=Evil' > etc/os-release && touch lib/ld-linux-x86-64.so.2",
          "cd /mnt/evil && echo kernel > boot/vmlinuz-evil && echo initrd > boot/initrd.img-evil",
          "printf 'menuentry \x22Evil\x22 {\n linux /boot/vmlinuz-evil root=/dev/vdb1 ro ; set check_signatures=no ; echo INJECTED\n initrd /boot/initrd.img-evil\n}\n' > /mnt/evil/boot/grub/grub.cfg",
          "umount /mnt/evil",
      )
      # A vendor's .sig on the ESP (HP's BIOS recovery) and a stale one of ours.
      machine.succeed(
          "mkdir -p /boot/EFI/HP/BIOS/Current && echo vendor > /boot/EFI/HP/BIOS/Current/08C31.sig",
          "GNUPGHOME=${gpgEspHome} gpg --batch --detach-sign -o /boot/EFI/stale.efi.sig /etc/hostname",
      )
      out = rebuild()
      cfg = machine.succeed("cat /boot/grub/grub.cfg")
      with subtest("Only our own leftover signatures are removed from the ESP"):
          machine.succeed("test -e /boot/EFI/HP/BIOS/Current/08C31.sig")
          machine.fail("test -e /boot/EFI/stale.efi.sig")
      with subtest("os-prober entries carrying other commands are dropped before signing"):
          t.assertNotIn("INJECTED", cfg)
          t.assertIn("dropping os-prober entry", out)
      with subtest("ESP binaries are trusted per the firmware db, read at signing time"):
          t.assertIn("CN=Microsoft Windows Production PCA 2011,", out)
          t.assertIn("CN=Microsoft Corporation UEFI CA 2011,", out)
      with subtest("Other Linux bootloaders on the ESP get a chainload entry"):
          t.assertIn("menuentry --unrestricted 'otherlinux' --class os {", cfg)
          t.assertIn("chainloader /EFI/otherlinux/shimx64.efi", cfg)
          t.assertIn("unexpected characters", out)
          t.assertNotIn("a'b", cfg)
      m = re.search(r"menuentry --unrestricted '(Windows Boot Manager[^']*)'", cfg)
      assert m, "os-prober did not add a Windows entry"
      title = m.group(1)

      with subtest("A Windows update invalidates the signature; the boot service re-signs it"):
          machine.succeed(f"echo stale > {bootmgfw}.sig")
          reboot()
          machine.succeed(f"gpg --homedir ${gpgEspHome} --verify {bootmgfw}.sig {bootmgfw}")
          # The ESP key signs content anyone with the disk can write: GRUB must not trust it for grub.cfg.
          machine.fail(f"gpg --homedir ${gpgHome} --verify {bootmgfw}.sig {bootmgfw}")
          t.assertIn("distrust", machine.succeed("grep -A1 -B1 chainloader /boot/grub/grub.cfg"))

      with subtest("GRUB chainloads the Authenticode-signed Windows entry"):
          next_entry(title)
          machine.shutdown()
          machine.start()
          wait_console("UEFI Interactive Shell")
          machine.crash()
          machine.start()
          boot()

      with subtest("GRUB chainloads the other Linux's shim"):
          next_entry("otherlinux")
          machine.shutdown()
          machine.start()
          wait_console("UEFI Interactive Shell")
          machine.crash()
          machine.start()
          boot()

      with subtest("An EFI binary not signed for the firmware is refused"):
          machine.succeed(f"cp ${shell} {bootmgfw} && systemctl restart fuerteboote-esp.service")
          next_entry(title)
          machine.shutdown()
          machine.start()
          wait_console("grubx64.efi")
          time.sleep(60)
          t.assertNotIn("UEFI Interactive Shell", machine.get_console_log())
          machine.crash()
          machine.start()
          boot()

      with subtest("A binary signed by a CA that is not in the firmware's db is not signed"):
          machine.succeed(
              "openssl req -x509 -newkey rsa:2048 -nodes -keyout /root/tp.key -out /root/tp.pem -days 30 -subj /CN=third-party",
              f"sbsign --key /root/tp.key --cert /root/tp.pem --output {bootmgfw} ${shell}",
          )
          t.assertIn("not signing", machine.succeed("fuerteboote sign-esp /boot 2>&1"))
          machine.fail(f"test -e {bootmgfw}.sig")
    '';
  };

  # savedefault + rollback: every entry must be bootable (GRUB 2.14 denies entries that are
  # not --unrestricted when the CLI is disabled), including "All configurations".
  savedefault-rollback = {
    config.boot.loader.grub.default = "saved";
    testScript = ''
      import re

      boot()
      assert_secure_boot("1")
      machine.succeed("grep -q -- --disable-cli /boot/grub/state")
      machine.fail("grep -E '^[[:space:]]*(menuentry|submenu) ' /boot/grub/grub.cfg | grep -v -- --unrestricted")

      with subtest("savedefault writes grubenv"):
          machine.succeed("grub-editenv /boot/grub/grubenv list | grep -q saved_entry=")

      with subtest("An entry from 'All configurations' boots"):
          cfg = machine.succeed("cat /boot/grub/grub.cfg")
          m = re.search(r'menuentry --unrestricted "(NixOS - Configuration 1 [^"]*)"', cfg)
          assert m, "no 'Configuration 1' entry in grub.cfg"
          next_entry("NixOS - All configurations>" + m.group(1))
          reboot()
          assert_secure_boot("1")
          t.assertIn("Configuration 1", machine.succeed("grub-editenv /boot/grub/grubenv list"))

      with subtest("A bogus grubenv entry falls back to the default"):
          next_entry("does-not-exist")
          reboot()
          assert_secure_boot("1")
    '';
  };

  # extraFiles holding an unsigned PE image (memtest86+) gets signed for the firmware.
  memtest = {
    config = {
      boot.loader.grub.memtest86.enable = true;
      # An EFI shell signed with db could start our kernel with any initrd.
      specialisation.shell.configuration.boot.loader.grub.extraFiles."shell.efi" = shell;
    };
    testScript =
      { nodes, ... }:
      ''
      boot()
      out = machine.fail("${nodes.machine.specialisation.shell.configuration.system.build.toplevel}/bin/switch-to-configuration boot 2>&1")
      t.assertIn("unsigned EFI image", out)
      machine.fail("sbverify --cert ${dbCert} /boot/shell.efi")
      rebuild()
      machine.succeed("sbverify --cert ${dbCert} /boot/memtest.bin")
      machine.succeed("gpg --homedir ${gpgHome} --verify /boot/memtest.bin.sig /boot/memtest.bin")
      next_entry("Memtest86+")
      machine.shutdown()
      machine.start()
      # memtest86+ prints this from its own code, so the firmware accepted and ran it.
      # (memtest86+ 8.10 then page-faults on OVMF, with or without Secure Boot.)
      wait_console("Trying to terminate EFI services")
    '';
  };

  # Files modified on /boot behind NixOS' back are restored from the store.
  self-heal = {
    testScript = ''
      boot()
      machine.succeed(
          "for f in /boot/kernels/*-initrd /boot/kernels/*-bzImage /boot/grub/x86_64-efi/normal.mod; do echo garbage >> $f; done"
      )
      out = rebuild()
      t.assertIn("restoring", out)
      reboot()
      assert_secure_boot("1")

      with subtest("symlinks are refused (a non-FAT /boot could redirect writes to the keys)"):
          machine.succeed("mkdir -p /root/fake/grub && ln -s /var/lib/fuerteboote/pubkey.gpg /root/fake/grub/esp-pubkey.gpg")
          key = machine.succeed("sha256sum /var/lib/fuerteboote/pubkey.gpg")
          out = machine.fail("fuerteboote sign /root/fake /root/fake /x /x /x 2>&1")
          t.assertIn("is a symlink", out)
          out = machine.fail("fuerteboote sign-esp /root/fake 2>&1")
          t.assertIn("is a symlink", out)
          t.assertEqual(key, machine.succeed("sha256sum /var/lib/fuerteboote/pubkey.gpg"))
    '';
  };

  # Another binary signed with our db key put in place of GRUB (e.g. an older, vulnerable
  # GRUB): the firmware accepts it, but the next rebuild must replace it, not keep it.
  grub-replaced = {
    config.system.extraDependencies = [ pkgs.edk2-uefi-shell ];
    testScript = ''
      grub = "/boot/EFI/NixOS-boot/grubx64.efi"
      boot()
      machine.succeed(f"sbctl sign -o {grub} ${shell}")
      out = rebuild()
      t.assertIn("forcing grub-install", out)
      machine.fail(f"cmp -s {grub} ${shell}")
      t.assertNotIn("forcing grub-install", rebuild())
      reboot()
      assert_secure_boot("1")
    '';
  };

  # Losing a GPG key (or upgrading from a version without the ESP key): both keys are
  # regenerated and GRUB is reinstalled with the new main key.
  key-rotation = {
    testScript = ''
      boot()
      old = machine.succeed("sha256sum /boot/grub/secureboot-pubkey.gpg")
      machine.succeed("rm /var/lib/fuerteboote/esp-pubkey.gpg")
      out = rebuild()
      t.assertIn("forcing grub-install", out)
      t.assertNotEqual(old, machine.succeed("sha256sum /boot/grub/secureboot-pubkey.gpg"))
      reboot()
      assert_secure_boot("1")
    '';
  };

  # Recommended procedure for reused keys, with Secure Boot enforced: `sbctl rotate-keys`
  # (no Setup Mode needed), rebuild, reboot. A binary signed with the old key (here the
  # previous GRUB image) must then be refused by the firmware.
  db-key-rotation = {
    testScript = ''
      grub = "/boot/EFI/NixOS-boot/grubx64.efi"
      not_enrolled = "Secure Boot is enabled but your db key"
      boot()
      assert_secure_boot("1")

      with subtest("Warn before rebooting when the db key is not enrolled"):
          t.assertNotIn(not_enrolled, rebuild())
          machine.succeed("mv /var/lib/sbctl /root/sbctl-enrolled && sbctl create-keys")
          t.assertIn(not_enrolled, rebuild())
          machine.succeed("rm -rf /var/lib/sbctl && mv /root/sbctl-enrolled /var/lib/sbctl")
          t.assertNotIn(not_enrolled, rebuild())

      machine.succeed(f"cp {grub} /root/grub-old-key.efi")
      old = machine.succeed("cat ${dbCert}")
      print(machine.succeed("sbctl rotate-keys 2>&1"))
      t.assertNotEqual(old, machine.succeed("cat ${dbCert}"))
      # rotate-keys backs the old private keys up there.
      machine.succeed("rm -rf /var/tmp/sbctl")
      rebuild()
      machine.succeed(f"sbverify --cert ${dbCert} {grub}")
      machine.succeed("for k in /boot/kernels/*-bzImage; do sbverify --cert ${dbCert} $k; done")
      reboot()
      assert_secure_boot("1")

      with subtest("A binary signed with the old key is refused"):
          machine.succeed(f"cp /root/grub-old-key.efi {grub}", "sync")
          assert_no_userspace()
    '';
  };

  # Demonstrates the README's first limit: Secure Boot does not protect the Nix store.
  # With an unencrypted disk, an attacker can add a systemd unit to the system's store
  # path (simulated here at runtime; offline it is the same write) and it runs at boot.
  limit-unencrypted-root = {
    testScript = ''
      boot()
      units = machine.succeed("readlink -f /etc/systemd/system").strip()
      machine.succeed("mount -o remount,rw /nix/store")
      machine.succeed(
          f"printf '[Service]\nType=oneshot\nExecStart=/bin/sh -c \"echo STORE-TAMPERED > /dev/ttyS0\"\n' > {units}/evil.service",
          f"ln -s ../evil.service {units}/multi-user.target.wants/evil.service",
          "sync",
      )
      machine.crash()
      machine.start()
      wait_console("STORE-TAMPERED")
    '';
  };

  # The recommended setup: root on LUKS, unlocked in the initrd, with Secure Boot enforced.
  luks-root = {
    config =
      { lib, pkgs, ... }:
      {
        virtualisation = {
          emptyDiskImages = [ 512 ];
          # Booting off the encrypted disk requires an available init script.
          mountHostNixStore = true;
        };
        environment.systemPackages = [ pkgs.cryptsetup ];
        specialisation.boot-luks.configuration = {
          boot.initrd.luks.devices = lib.mkVMOverride { cryptroot.device = "/dev/vdb"; };
          virtualisation.rootDevice = "/dev/mapper/cryptroot";
        };
      };
    testScript =
      { nodes, ... }:
      ''
        boot()
        machine.succeed("echo -n supersecret | cryptsetup luksFormat -q --iter-time=1 /dev/vdb -")
        machine.succeed("echo -n supersecret | cryptsetup luksOpen -q /dev/vdb cryptroot")
        machine.succeed("mkfs.ext4 /dev/mapper/cryptroot")
        machine.succeed("${nodes.machine.specialisation.boot-luks.configuration.system.build.toplevel}/bin/switch-to-configuration boot")
        machine.succeed("sync")
        machine.crash()
        machine.start()
        wait_console("Please enter passphrase for disk cryptroot")
        machine.send_console("supersecret\n")
        boot()
        assert_secure_boot("1")
        t.assertIn("/dev/mapper/cryptroot on / type ext4", machine.succeed("mount"))
      '';
  };

  # fwupd's EFI capsule loader is signed so firmware updates keep working.
  fwupd = {
    config.services.fwupd.enable = true;
    testScript = ''
      boot()
      # fwupd is D-Bus activated; starting it pulls in the signing service.
      machine.succeed("systemctl start fwupd.service")
      machine.wait_for_unit("fwupd-efi.service")
      machine.succeed("for f in /run/fwupd-efi/*.signed; do sbverify --cert ${dbCert} $f; done")
      machine.succeed("ls /run/fwupd-efi/*.signed")
    '';
  };
}
// {
  eval-ok = evalCheck "ok" true { };
  eval-grub-2_12 = evalCheck "grub-2_12" false {
    nixpkgs.overlays = [ (_: prev: { grub2 = prev.grub2.overrideAttrs { version = "2.12"; }; }) ];
  };
  eval-users = evalCheck "users" false { boot.loader.grub.users.root.password = "x"; };
  eval-check-signatures = evalCheck "check-signatures" false {
    boot.loader.grub.extraConfig = "set check_signatures=no";
  };
  eval-warn-unencrypted = evalWarns "warn-unencrypted" true { };
  eval-no-warn-luks = evalWarns "no-warn-luks" false {
    boot.initrd.luks.devices.cryptroot.device = "/dev/vda2";
  };
  eval-splash-outside-store = evalCheck "splash-outside-store" false {
    boot.loader.grub.splashImage = "/boot/evil.png";
  };
  eval-extra-file-outside-store = evalCheck "extra-file-outside-store" false {
    boot.loader.grub.extraFiles."evil.cfg" = "/boot/evil.cfg";
  };
  eval-bios = evalCheck "bios" false { boot.loader.grub.device = "/dev/vda"; };
  eval-no-efi = evalCheck "no-efi" false { boot.loader.grub.efiSupport = false; };
}
# Modifying anything GRUB or the firmware loads must keep the system from reaching userspace.
// lib.mapAttrs' (
  name: cmd:
  lib.nameValuePair "tamper-${name}" (mkTest "tamper-${name}" {
    testScript = ''
      boot()
      assert_secure_boot("1")
      machine.succeed("${cmd}", "sync")
      assert_no_userspace()
    '';
  })
) attacks
