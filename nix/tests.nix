{ pkgs, module }:

let
  inherit (pkgs) lib;

  # kmod >= 34 links zlib, which the initrd of nixpkgs' vmTools does not copy: no disk image
  # can be built. Only the image builder gets this kmod, not the tested system.
  # Drop this once vmTools copies libz.
  testPkgs = pkgs.extend (
    _: prev: {
      vmTools =
        if lib.versionAtLeast prev.kmod.version "34" then
          prev.vmTools.override {
            kmod = prev.kmod.overrideAttrs (old: {
              mesonFlags = old.mesonFlags ++ [ "-Dzlib=disabled" ];
            });
          }
        else
          prev.vmTools;
    }
  );

  efivar = name: "/sys/firmware/efi/efivars/${name}-8be4df61-93ca-11d2-aa0d-00e098032b8c";
  dbCert = "/var/lib/sbctl/keys/db/db.pem";
  gpgHome = "/var/lib/fuerteboote/gnupg";
  gpgEspHome = "/var/lib/fuerteboote/gnupg-esp";
  shell = "${pkgs.edk2-uefi-shell}/shell.efi";

  # A disk with the bootloader installed, but without the Nix store: the VM mounts the host's.
  # nixpkgs' own image holds a copy of the whole system, several GB written per image. Nothing
  # that GRUB or the firmware reads is in the store (copyKernels), so the tests lose nothing.
  bootImage =
    { config, pkgs, ... }:
    let
      inherit (config.virtualisation.efi) OVMF;
      inherit (config.system.build) toplevel;
    in
    pkgs.vmTools.runInLinuxVM (
      pkgs.runCommand "fuerteboote-disk-image"
        {
          nativeBuildInputs = with pkgs; [
            dosfstools
            e2fsprogs
            gptfdisk
            nixos-enter
            util-linux
          ];
          memSize = 1024;
          preVM = ''
            mkdir -p $out
            diskImage=$out/nixos.qcow2
            ${pkgs.qemu-utils}/bin/qemu-img create -f qcow2 $diskImage 4G
            efiVars=$out/efi-vars.fd
            install -m 644 ${OVMF.variables} $efiVars
          '';
          QEMU_OPTS = toString [
            "-smp 2"
            "-machine q35,smm=on"
            "-global driver=cfi.pflash01,property=secure,value=on"
            "-drive if=pflash,format=raw,unit=0,readonly=on,file=${OVMF.firmware}"
            "-drive if=pflash,format=raw,unit=1,file=$efiVars"
          ];
        }
        ''
          sgdisk --new=1:8M:256M --typecode=1:EF00 --new=2:0:0 --typecode=2:8300 /dev/vda
          partx --update /dev/vda
          mkfs.vfat -n ESP /dev/vda1
          mkfs.ext4 -q -L nixos /dev/vda2
          mkdir -p /mnt /dev/block
          # Lets the installer find the ESP without udev.
          ln -s /dev/vda1 /dev/block/254:1
          mount /dev/vda2 /mnt
          mkdir -p /mnt/{boot,etc,nix/store,nix/var/nix/profiles}
          mount /dev/vda1 /mnt/boot
          mount --bind /nix/store /mnt/nix/store
          mount -t efivarfs efivarfs /sys/firmware/efi/efivars
          touch /mnt/etc/NIXOS
          ln -s ${toplevel} /mnt/nix/var/nix/profiles/system-1-link
          ln -s system-1-link /mnt/nix/var/nix/profiles/system
          export HOME=$TMPDIR
          # See sharedDirectories below.
          mount -o remount,ro /tmp/xchg
          NIXOS_INSTALL_BOOTLOADER=1 nixos-enter --root /mnt -- ${toplevel}/bin/switch-to-configuration boot
          umount -R /mnt
          mount -o remount,rw /tmp/xchg
        ''
    );

  baseConfig =
    { config, pkgs, ... }@args:
    {
      imports = [ module ];
      # The disks are thrown away: do not wait for the host to write them out. A guest crash
      # still loses exactly what the guest had not written.
      options.virtualisation.qemu.drives = lib.mkOption {
        type = lib.types.listOf (lib.types.submodule { driveExtraOpts.cache = lib.mkForce "unsafe"; });
      };
      options.system.build.bootImage = lib.mkOption { type = lib.types.package; };
      config = {
        system.build.bootImage = bootImage args;
        virtualisation = {
          useBootLoader = true;
          useEFIBoot = true;
          cores = 2;
          # Boot our image (see the prelude) instead of nixpkgs'.
          useDefaultFilesystems = false;
          efi.keepVariables = false;
          efi.variables = "${config.system.build.bootImage}/efi-vars.fd";
          mountHostNixStore = true;
          # With a writable shared directory, every `sync` in the VM also flushes the host's
          # whole disk: up to 25 s when several tests run at once.
          sharedDirectories = {
            xchg.writable = lib.mkForce false;
            shared.writable = lib.mkForce false;
          };
          # On the disk, so that what a test writes to the store survives a reboot.
          writableStoreUseTmpfs = false;
          fileSystems."/" = {
            device = config.virtualisation.rootDevice;
            fsType = "ext4";
          };
        };
        # Off by default in VMs without nixpkgs' image.
        system.switch.enable = true;
        # Not needed here, and waiting for a lease doubles the boot time.
        networking.useDHCP = false;
        documentation.enable = false;
        # In every image, so that more tests share the same one.
        system.extraDependencies = [ pkgs.edk2-uefi-shell ];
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
    };

  prelude = node: ''
    import os
    import re
    import shutil
    import subprocess
    import time
    from datetime import timedelta

    def start_from(image, name):
        """The next start uses a new disk on top of this image, which is left untouched."""
        disk = machine.state_dir / f"{name}.qcow2"
        subprocess.run(
            ["${node.virtualisation.qemu.package}/bin/qemu-img", "create", "-q", "-f", "qcow2",
             "-F", "qcow2", "-b", str(image), str(disk)],
            check=True,
        )
        os.environ["NIX_DISK_IMAGE"] = str(disk)
        return disk

    disk = start_from("${node.system.build.bootImage}/nixos.qcow2", "machine")

    # The firmware's variables too: a kernel panic is logged there, and slows down the next
    # start by 20 s.
    efi_vars = machine.state_dir / f"{machine.name}-efi-vars.fd"

    snapshots = {}

    def snapshot(name):
        """Freeze the disk as it is; the VM goes on writing to a new layer on top of it."""
        global disk
        machine.succeed("sync")
        layer = machine.state_dir / f"after-{name}.qcow2"
        machine.send_monitor_command("stop")
        print(machine.send_monitor_command(f"snapshot_blkdev drive1 {layer} qcow2"))
        shutil.copy(efi_vars, efi_vars.with_suffix("." + name))
        machine.send_monitor_command("cont")
        assert layer.exists(), "no snapshot was taken"
        snapshots[name] = disk
        disk = layer

    def restore(name):
        crash()
        start_from(snapshots[name], f"boot-{name}")
        shutil.copy(efi_vars.with_suffix("." + name), efi_vars)

    def efi_byte(name):
        return machine.succeed(f"od -An -t u1 -j 4 -N 1 {name}").strip()

    def assert_secure_boot(expected):
        t.assertEqual(efi_byte("${efivar "SecureBoot"}"), expected)

    kernel_time = 0.0  # slowest start of the kernel, from the firmware starting GRUB

    def boot():
        machine.wait_for_unit("multi-user.target")

    def starts_kernel(limit=300.0):
        """Start the VM; tell whether a kernel runs within this time of GRUB's start."""
        global kernel_time
        machine.start()
        begin, grub = time.monotonic(), None
        while grub is None or time.monotonic() - grub < limit:
            # Look at the process first: what it printed before exiting must be seen.
            stopped = machine.process is None or machine.process.poll() is not None
            time.sleep(0.1)
            console = machine.get_console_log()
            if grub is None:
                assert time.monotonic() - begin < 300, "the firmware started nothing"
                if "BdsDxe: starting Boot" in console:
                    grub = time.monotonic()
            if grub and "Linux version" in console:
                kernel_time = max(kernel_time, time.monotonic() - grub)
                return True
            assert not stopped, "the VM stopped by itself"
        return False

    def reboot():
        machine.shutdown()
        assert starts_kernel(), "the system does not boot"
        boot()

    def rebuild():
        return machine.succeed("/run/current-system/bin/switch-to-configuration boot 2>&1")

    def signed(output):
        """How many files a rebuild signed, and out of how many."""
        m = re.search(r"signed ([0-9]+) of ([0-9]+) files", output)
        assert m, "no signing report"
        return int(m.group(1)), int(m.group(2))

    def assert_all_signed(output):
        count, total = signed(output)
        # Files with the same content share one signature.
        assert total - 5 <= count <= total, f"only {count} of {total} files were signed"

    def assert_all_signatures_valid():
        """gpg accepts every .sig that GRUB may read, with the main key alone."""
        sigs = "find /boot/grub /boot/kernels -name '*.sig'"
        good = machine.succeed(
            f"gpg --homedir ${gpgHome} --no-tty --status-fd 1 --verify-files $({sigs}) </dev/null 2>/dev/null | grep -c VALIDSIG"
        )
        t.assertEqual(int(good), int(machine.succeed(f"{sigs} | wc -l")))
        machine.succeed(
            "for f in /boot/grub/grub.cfg /boot/grub/x86_64-efi/*.mod $(ls -d /boot/kernels/* | grep -v '[.]sig$'); do test -f $f.sig || exit 1; done",
            "for s in $(find /boot/EFI -name '*.efi.sig'); do gpg --homedir ${gpgEspHome} --verify $s ''${s%.sig} || exit 1; done",
        )

    def next_entry(title):
        machine.succeed(f"grub-editenv /boot/grub/grubenv set next_entry='{title}'")

    def wait_console(regex, minutes=5):
        machine.wait_for_console_text(regex, timeout=timedelta(minutes=minutes))

    def crash():
        # A kernel panic makes QEMU exit by itself.
        if machine.process and machine.process.poll() is not None:
            machine.wait_for_shutdown()
        try:
            machine.crash()
        except OSError:  # it exited in between
            machine.wait_for_shutdown()

    def assert_refused_silently():
        """Cold boot; no kernel may start.

        GRUB prints nothing when it refuses grub.cfg, so only a timed wait can show it: five
        times what a normal start of the kernel took in this very VM. Slow machines wait
        longer.
        """
        assert kernel_time > 0, "a normal start must be measured first"
        crash()
        t.assertFalse(starts_kernel(max(8, 5 * kernel_time)), "a tampered file was accepted")

    def assert_refused(expected, forbidden=("Linux version",)):
        """Cold boot; the refusal must print all of this, and nothing forbidden.

        The last message means that the firmware, GRUB or the kernel has given up, so there
        is nothing to wait for after it. A machine broken for another reason does not print
        them and fails the test. GRUB pauses for 10 s after some errors, unless a key is
        pressed. In the menu, that key only starts the entry under test again.
        """
        crash()
        machine.start()
        deadline = time.monotonic() + 300
        while time.monotonic() < deadline:
            # Look at the process first: what it printed before exiting must be seen.
            stopped = machine.process is None or machine.process.poll() is not None
            time.sleep(0.2)
            console = machine.get_console_log()
            for text in forbidden:
                t.assertNotIn(text, console, "not refused, or not for the expected reason")
            if all(text in console for text in expected):
                return
            assert not stopped, f"the VM stopped without printing: {expected}"
            if "error: " in console:
                try:
                    machine.send_key("ret", log=False)
                except OSError:  # it exited in between: seen at the next turn
                    pass
        raise AssertionError(f"not refused with: {expected}")
  '';

  mkTest =
    name:
    {
      config ? { },
      testScript,
    }:
    testPkgs.testers.runNixOSTest {
      name = "fuerteboote-${name}";
      nodes.machine = {
        imports = [
          baseConfig
          config
        ];
      };
      testScript =
        { nodes, ... }@args:
        prelude nodes.machine
        + (if builtins.isFunction testScript then testScript args else testScript);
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

  # Evaluation-only checks. A bad setup must be rejected by our own assertion (not by an
  # unrelated error), and a valid one must evaluate completely.
  evalRejects =
    name: message: config:
    let
      failed = lib.filter (a: !a.assertion) (evalSystem config).config.assertions;
    in
    lib.assertMsg (lib.any (
      a: lib.hasInfix message a.message
    ) failed) "eval-${name}: not rejected with \"${message}\"";

  # The "no encrypted root" warning must appear exactly when there is no encrypted root.
  evalWarns =
    name: shouldWarn: config:
    let
      warns = lib.any (lib.hasInfix "no encrypted root filesystem") (evalSystem config).config.warnings;
    in
    lib.assertMsg (
      warns == shouldWarn
    ) "eval-${name}: expected warning = ${lib.boolToString shouldWarn}";

  # Building a disk image takes as long as a short test. Tests with the same configuration
  # share one, so options that do not interact are enabled together.
  everything =
    { pkgs, ... }:
    {
      # For os-prober: an unencrypted partition holding a fake Linux.
      virtualisation.emptyDiskImages = [ 64 ];
      boot.loader.grub = {
        theme = "${pkgs.nixos-grub2-theme}";
        useOSProber = true;
        memtest86.enable = true;
      };
      boot.initrd.secrets."/etc/initrd-secret" = pkgs.writeText "initrd-secret" "s3cret";
      services.fwupd.enable = true;
      environment.systemPackages = [ pkgs.openssl ];
      specialisation = {
        alt.configuration = {
          boot.initrd.kernelModules = [ "loop" ];
          environment.etc."specialisation-name".text = "alt";
        };
        # An EFI shell signed with db could start our kernel with any initrd.
        shell.configuration.boot.loader.grub.extraFiles."shell.efi" = shell;
      };
    };

  # No NVRAM boot entry: the firmware falls back to \EFI\BOOT\BOOTX64.EFI.
  removableSaved = {
    boot.loader = {
      efi.canTouchEfiVariables = false;
      grub = {
        efiInstallAsRemovable = true;
        default = "saved";
      };
    };
  };

  notEnrolled = {
    boot.loader.grub.secureBoot.autoEnrollKeys.enable = false;
    specialisation.off.configuration.boot.loader.grub.secureBoot.enable = lib.mkForce false;
  };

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

  # What each attack must print, all of it. A grub.cfg that is refused prints nothing.
  # GRUB wraps its messages at 80 columns: match short pieces.
  firmwareRefusal.expected = [
    "Access Denied"
    "No bootable option or device was found"
  ];
  refusals = {
    # GRUB still starts the signed kernel, without an initrd.
    initrd = {
      expected = [
        "bad signature"
        "Kernel panic"
      ];
      forbidden = [ "as init process" ];
    };
    module.expected = [
      "bad signature"
      "Rescue mode has been disabled"
    ];
    kernel-unsigned = {
      expected = [
        "linux_boot_image"
        "Failed to boot both default and fallback entries"
      ];
      # The GPG signature is valid: only the firmware may refuse this kernel.
      forbidden = [
        "bad signature"
        "Linux version"
      ];
    };
    grub-unsigned = firmwareRefusal;
  };
in
# VM tests, named after their attribute.
lib.mapAttrs mkTest {
  # First install inside the image build: keys are generated and enrolled, then the
  # machine boots with Secure Boot enforced, a graphical theme, initrd secrets and a
  # specialisation booted once through grubenv (grub-reboot).
  auto-enroll = {
    config = everything;
    testScript = ''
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
          assert_all_signed(machine.succeed("NIXOS_INSTALL_BOOTLOADER=1 /run/current-system/bin/switch-to-configuration boot 2>&1"))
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

      with subtest("Older generations stay in the menu when they have specialisations"):
          machine.succeed("grub-script-check /boot/grub/grub.cfg")
          sub = re.search(r'submenu --unrestricted "(NixOS - Configuration 1 [^"]*)"', cfg)
          entry = re.search(r'menuentry --unrestricted "(NixOS - Configuration 1 - \(alt[^"]*)"', cfg)
          assert sub and entry, "no nested entry for configuration 1"
          next_entry("NixOS - All configurations>" + sub.group(1) + ">" + entry.group(1))
          reboot()
          t.assertEqual(machine.succeed("cat /etc/specialisation-name").strip(), "alt")
    '';
  };

  # Keys are generated but not enrolled; the user enrolls them by hand.
  manual-enroll = {
    config = notEnrolled;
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
    config = removableSaved;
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
    config = everything;
    testScript = ''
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
      with subtest("Signatures of EFI binaries are kept"):
          machine.succeed(f"cp {bootmgfw}.sig /root/before.sig && echo stale > {bootmgfw}.sig")
          t.assertIn("signed 0 of", rebuild())
          machine.succeed(f"cmp /root/before.sig {bootmgfw}.sig")
      with subtest("They do not outlive a certificate removed from the firmware's db"):
          vendor = "/boot/EFI/vendor/vendor.efi"
          db = "/sys/firmware/efi/efivars/db-d719b2cb-3d3a-4596-a3bc-dad00e67656f"
          machine.succeed(
              "openssl req -x509 -newkey rsa:2048 -nodes -keyout /root/v.key -out /root/v.pem -days 30 -subj /CN=vendor",
              f"mkdir -p /boot/EFI/vendor && sbsign --key /root/v.key --cert /root/v.pem --output {vendor} ${shell}",
              "${pkgs.efitools}/bin/cert-to-efi-sig-list /root/v.pem /root/v.esl",
              f"cat {db} /root/v.esl > /root/db && mount --bind /root/db {db}",
          )
          rebuild()
          machine.succeed(f"test -e {vendor}.sig && umount {db}")
          t.assertIn(f"not signing {vendor}", rebuild())
          machine.fail(f"test -e {vendor}.sig")
          machine.succeed("rm -r /boot/EFI/vendor")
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

      # Prepare the disks of the two last cases, then cold boot each.
      next_entry("otherlinux")
      snapshot("otherlinux")
      machine.succeed(f"cp ${shell} {bootmgfw} && systemctl restart fuerteboote-esp.service")
      next_entry(title)
      snapshot("unsigned")

      with subtest("A binary signed by a CA that is not in the firmware's db is not signed"):
          machine.succeed(
              "openssl req -x509 -newkey rsa:2048 -nodes -keyout /root/tp.key -out /root/tp.pem -days 30 -subj /CN=third-party",
              f"sbsign --key /root/tp.key --cert /root/tp.pem --output {bootmgfw} ${shell}",
          )
          t.assertIn("not signing", machine.succeed("fuerteboote sign-esp /boot 2>&1"))
          machine.fail(f"test -e {bootmgfw}.sig")

      with subtest("GRUB chainloads the other Linux's shim"):
          restore("otherlinux")
          machine.start()
          wait_console("UEFI Interactive Shell")

      with subtest("An EFI binary not signed for the firmware is refused"):
          restore("unsigned")
          assert_refused(["bootmgfw.efi.sig'"], forbidden=["UEFI Interactive Shell"])
    '';
  };

  # savedefault + rollback: every entry must be bootable (GRUB 2.14 denies entries that are
  # not --unrestricted when the CLI is disabled), including "All configurations".
  savedefault-rollback = {
    config = removableSaved;
    testScript = ''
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
    config = everything;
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

  # README "Troubleshooting": disabling the module gives back a plain GRUB, and with the
  # module GRUB checks signatures even when Secure Boot is off.
  uninstall = {
    config = notEnrolled;
    testScript =
      { nodes, ... }:
      ''
        boot()
        assert_secure_boot("0")
        machine.succeed("fuerteboote check-enrolled")

        with subtest("Disabling the module reinstalls a GRUB that checks nothing"):
            machine.succeed("${nodes.machine.specialisation.off.configuration.system.build.toplevel}/bin/switch-to-configuration boot 2>&1")
            machine.fail("grep -q -- --pubkey /boot/grub/state")
            # Would be refused if signatures were still checked.
            machine.succeed("echo '# modified' >> /boot/grub/grub.cfg")
            reboot()
            machine.fail("command -v fuerteboote")

        with subtest("With the module, a modified file is refused even with Secure Boot off"):
            machine.succeed("${nodes.machine.system.build.toplevel}/bin/switch-to-configuration boot 2>&1")
            reboot()
            assert_secure_boot("0")
            machine.succeed("fuerteboote check-enrolled")
            machine.succeed("echo '# modified' >> /boot/grub/grub.cfg && sync")
            assert_refused_silently()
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

      with subtest("A signature that is not exactly ours is replaced, the others are kept"):
          count, total = signed(rebuild())
          # Only grub.cfg: the .sig that install-grub.pl deletes (kernels, initrds) are copied back.
          t.assertEqual(count, 1)
          t.assertGreater(total, 300)
          mods = "/boot/grub/x86_64-efi"
          cache = "/var/lib/fuerteboote/signatures/main/v1-*"
          cached = f"ls {cache}/$(sha256sum < {mods}/%s.mod | cut -d' ' -f1)-*.sig"
          machine.succeed(
              f"echo garbage >> {mods}/ext2.mod.sig",
              f"rm {mods}/ntfs.mod.sig && mkdir -p {mods}/ntfs.mod.sig/x {mods}/ntfs.mod.sig.tmp",
              # Signatures damaged in the cache too, as after a power loss.
              f"echo garbage | tee -a {mods}/gzio.mod.sig >> $({cached % 'gzio'})",
              f": | tee {mods}/part_gpt.mod.sig > $({cached % 'part_gpt'})",
              f"mkdir $(echo {cache})/junk",
              "rm /boot/grub/grub.cfg.sig && mkdir -p /boot/grub/grub.cfg.sig/x",
              f"rm {mods}/hfs.mod && mkdir -p {mods}/hfs.mod/x",
              f"cp {mods}/fat.mod.sig {mods}/btrfs.mod.sig",
              f"GNUPGHOME=${gpgEspHome} gpg --batch --yes --detach-sign -o {mods}/xfs.mod.sig {mods}/xfs.mod",
              f"rm {mods}/lvm.mod.sig",
              # Valid, but not the one that we made.
              f"GNUPGHOME=${gpgHome} gpg --batch --yes --detach-sign -o {mods}/luks.mod.sig {mods}/luks.mod",
              # A modified file with a valid signature of its new content.
              f"echo garbage >> {mods}/zfs.mod && GNUPGHOME=${gpgHome} gpg --batch --yes --detach-sign -o {mods}/zfs.mod.sig {mods}/zfs.mod",
          )
          out = rebuild()
          t.assertIn("zfs.mod, restoring it", out)
          t.assertEqual(signed(out), (3, total))
          machine.fail(f"test -e {cache}/junk")
          assert_all_signatures_valid()

      # GRUB accepts the signatures that were kept.
      reboot()
      assert_secure_boot("1")

      with subtest("Signatures made with a key that GRUB does not know are reported"):
          machine.succeed("cd /var/lib/fuerteboote && mv gnupg right && cp -a gnupg-esp gnupg")
          t.assertIn("does not match", machine.fail("/run/current-system/bin/switch-to-configuration boot 2>&1"))
          machine.succeed("cd /var/lib/fuerteboote && rm -r gnupg && mv right gnupg")
          rebuild()
          assert_all_signatures_valid()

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
    testScript = ''
      grub = "/boot/EFI/NixOS-boot/grubx64.efi"
      boot()
      machine.succeed(f"sbctl sign -o {grub} ${shell}")
      out = rebuild()
      t.assertIn("forcing grub-install", out)
      machine.fail(f"cmp -s {grub} ${shell}")
      # The start of a rebuild; auto-enroll covers a complete one that changes nothing.
      t.assertNotIn("forcing", machine.succeed(f"fuerteboote prepare /boot {grub} 2>&1"))
      reboot()
      assert_secure_boot("1")
    '';
  };

  # Losing a GPG key (or upgrading from a version without the ESP key): both keys are
  # regenerated and GRUB is reinstalled with the new main key.
  key-rotation = {
    testScript = ''
      boot()
      # An EFI binary that stays the same, with a signature of the old ESP key.
      machine.succeed("mkdir -p /boot/EFI/other && cp /boot/EFI/NixOS-boot/grubx64.efi /boot/EFI/other/other.efi")
      rebuild()
      assert_all_signatures_valid()
      old = machine.succeed("sha256sum /boot/grub/secureboot-pubkey.gpg")
      machine.succeed("rm /var/lib/fuerteboote/esp-pubkey.gpg")
      out = rebuild()
      t.assertIn("forcing grub-install", out)
      t.assertNotEqual(old, machine.succeed("sha256sum /boot/grub/secureboot-pubkey.gpg"))
      # No signature of the old key is kept.
      assert_all_signed(out)
      assert_all_signatures_valid()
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

      machine.succeed(f"cp {grub} /root/grub-old-key.efi")
      with subtest("Warn before rebooting when the db key is not enrolled"):
          t.assertNotIn(not_enrolled, machine.succeed("fuerteboote check-enrolled 2>&1"))
          machine.succeed("mv /var/lib/sbctl /root/sbctl-enrolled && sbctl create-keys")
          machine.succeed("mkdir -p /boot/EFI/old && cp /root/grub-old-key.efi /boot/EFI/old/old.efi")
          t.assertIn(not_enrolled, rebuild())
          machine.succeed("test -e /boot/EFI/old/old.efi.sig")
          machine.succeed("rm -rf /var/lib/sbctl && mv /root/sbctl-enrolled /var/lib/sbctl")
          t.assertNotIn(not_enrolled, machine.succeed("fuerteboote check-enrolled 2>&1"))

      old = machine.succeed("cat ${dbCert}")
      print(machine.succeed("sbctl rotate-keys 2>&1"))
      t.assertNotEqual(old, machine.succeed("cat ${dbCert}"))
      # rotate-keys backs the old private keys up there.
      machine.succeed("rm -rf /var/tmp/sbctl")
      # The signature kept for an EFI binary does not outlive the trust in its certificate.
      t.assertIn("not signing /boot/EFI/old/old.efi", rebuild())
      machine.fail("test -e /boot/EFI/old/old.efi.sig")
      machine.succeed(f"sbverify --cert ${dbCert} {grub}")
      machine.succeed("for k in /boot/kernels/*-bzImage; do sbverify --cert ${dbCert} $k; done")
      reboot()
      assert_secure_boot("1")

      with subtest("A binary signed with the old key is refused"):
          machine.succeed(f"cp /root/grub-old-key.efi {grub}", "sync")
          assert_refused(${builtins.toJSON firmwareRefusal.expected})
    '';
  };

  # Demonstrates the README's first limit: Secure Boot does not protect the Nix store.
  # With an unencrypted disk, an attacker can add a systemd unit to the system's store
  # path (simulated here at runtime; offline it is the same write) and it runs at boot.
  limit-unencrypted-root = {
    testScript = ''
      boot()
      units = machine.succeed("readlink -f /etc/systemd/system").strip()
      machine.succeed("mount -o remount,bind,rw /nix/store")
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
        virtualisation.emptyDiskImages = [ 512 ];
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
    config = everything;
    testScript = ''
      boot()
      # fwupd is D-Bus activated; starting it pulls in the signing service.
      machine.succeed("systemctl start fwupd.service")
      machine.wait_for_unit("fwupd-efi.service")
      machine.succeed("for f in /run/fwupd-efi/*.signed; do sbverify --cert ${dbCert} $f; done")
      machine.succeed("ls /run/fwupd-efi/*.signed")
    '';
  };
  # Modifying anything GRUB or the firmware loads must keep the system from reaching
  # userspace. One boot prepares a disk per attack, then each disk is cold-booted.
  tamper = {
    testScript = ''
      import json

      attacks = json.loads(${builtins.toJSON (builtins.toJSON attacks)})
      refusals = json.loads(${builtins.toJSON (builtins.toJSON refusals)})
      assert refusals.keys() <= attacks.keys(), "refusal of an unknown attack"

      boot()
      assert_secure_boot("1")
      esp = machine.succeed("findmnt -no SOURCE /boot").strip()
      machine.succeed(f"umount /boot && cat {esp} > /root/esp.img && mount {esp} /boot")
      snapshot("control")
      for name, attack in attacks.items():
          machine.succeed(attack)
          machine.succeed("umount /boot")
          machine.fail(f"cmp -s {esp} /root/esp.img")
          machine.succeed(f"mount {esp} /boot")
          snapshot(name)
          machine.succeed(f"umount /boot && cat /root/esp.img > {esp} && mount {esp} /boot")

      # The same check must see an untouched system start, or it proves nothing.
      with subtest("control: the untouched disk boots"):
          restore("control")
          assert starts_kernel(), "the untouched system did not boot"
          wait_console("as init process")

      for name in attacks:
          with subtest(f"{name} is refused"):
              restore(name)
              if name in refusals:
                  assert_refused(**refusals[name])
              else:
                  assert_refused_silently()
    '';
  };
}
// {
  # All evaluation-only checks in one: each only takes a moment.
  eval =
    let
      loader = "boot.loader.grub";
    in
    assert (evalSystem { }).config.system.build.toplevel.drvPath != "";
    assert evalRejects "grub-2_12" "requires GRUB >= 2.14" {
      nixpkgs.overlays = [ (_: prev: { grub2 = prev.grub2.overrideAttrs { version = "2.12"; }; }) ];
    };
    assert evalRejects "users" "incompatible with ${loader}.users" {
      boot.loader.grub.users.root.password = "x";
    };
    assert evalRejects "check-signatures" "do not set check_signatures" {
      boot.loader.grub.extraConfig = "set check_signatures=no";
    };
    assert evalRejects "splash-outside-store" "must be Nix paths or store paths" {
      boot.loader.grub.splashImage = "/boot/evil.png";
    };
    assert evalRejects "extra-file-outside-store" "must be Nix paths or store paths" {
      boot.loader.grub.extraFiles."evil.cfg" = "/boot/evil.cfg";
    };
    assert evalRejects "bios" "is UEFI only" { boot.loader.grub.device = "/dev/vda"; };
    assert evalRejects "no-efi" "requires ${loader}.efiSupport" {
      boot.loader.grub.efiSupport = false;
    };
    assert evalWarns "warn-unencrypted" true { };
    assert evalWarns "no-warn-luks" false {
      boot.initrd.luks.devices.cryptroot.device = "/dev/vda2";
    };
    pkgs.runCommand "fuerteboote-eval" { } "touch $out";
}
