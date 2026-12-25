# fuerteboote: key setup, integrity checks and signing around nixpkgs' install-grub.pl.
#
# Trust model: everything GRUB reads from /boot gets a detached GPG signature
# (GRUB runs with check_signatures=enforce), and everything the firmware loads
# (GRUB itself, kernels) gets an Authenticode signature from the sbctl db key.
# We only sign content we can trace back to the Nix store or that
# install-grub.pl rewrote during this run; anything else is restored first.
#
# GRUB accepts a detached signature for any file, whatever its name: a .sig made
# for one file also authenticates the same bytes copied over grub.cfg. So content
# we cannot trace (EFI binaries on the ESP, updated by Windows) is signed with a
# second key, which grub.cfg only trusts for the duration of a `chainloader`.

STATE=/var/lib/fuerteboote
export GNUPGHOME=$STATE/gnupg
PUBKEY=$STATE/pubkey.gpg
ESP_GNUPGHOME=$STATE/gnupg-esp
ESP_PUBKEY=$STATE/esp-pubkey.gpg
MANIFEST=$STATE/signed-kernels
GRUB_MANIFEST=$STATE/signed-grub
SIG_CACHE=$STATE/signatures
DB_CERT=/var/lib/sbctl/keys/db/db.pem
DB_VAR=/sys/firmware/efi/efivars/db-d719b2cb-3d3a-4596-a3bc-dad00e67656f

shopt -s nullglob

log() { echo "fuerteboote: $*" >&2; }
die() {
  log "error: $*"
  exit 1
}

# cp, gpg -o and sbctl -o write through symlinks: one planted on a non-FAT /boot
# could redirect our writes to the keys in /var/lib.
no_symlinks() {
  local l
  l=$(find "$@" -type l -print -quit)
  [[ -z $l ]] || die "refusing to sign: $l is a symlink"
}

sb_signed() { sbverify --cert "$DB_CERT" "$1" >/dev/null 2>&1; }
sha() { sha256sum <"$1" | cut -d' ' -f1; }
# First byte of an EFI variable's value (after 4 bytes of attributes).
efivar_byte() { od -An -t u1 -j 4 -N 1 "$1" | tr -d ' '; }

# The GRUB image at this path is the one we signed last. A valid db signature is not
# enough: an older GRUB (e.g. before a security fix) is signed with the same key.
grub_known() {
  [[ -e $1 ]] && grep -qxF "$(sha "$1") $1" "$GRUB_MANIFEST" 2>/dev/null
}

grub_record() {
  local line out=()
  if [[ -e $GRUB_MANIFEST ]]; then
    while IFS= read -r line; do [[ ${line#* } == "$1" ]] || out+=("$line"); done <"$GRUB_MANIFEST"
  fi
  out+=("$(sha "$1") $1")
  printf '%s\n' "${out[@]}" >"$GRUB_MANIFEST.new"
  mv "$GRUB_MANIFEST.new" "$GRUB_MANIFEST"
}

ensure_keys() {
  if [[ ! -e $DB_CERT ]]; then
    [[ ${GSB_AUTO_GENERATE_KEYS:-0} == 1 ]] ||
      die "no Secure Boot keys found ($DB_CERT). Run 'sbctl create-keys' or set boot.loader.grub.secureBoot.autoGenerateKeys = true."
    log "generating Secure Boot keys with sbctl"
    sbctl create-keys
    [[ -e $DB_CERT ]] || die "sbctl create-keys did not create $DB_CERT"
  fi
  if [[ ! -s $PUBKEY || ! -s $ESP_PUBKEY ]]; then
    # Both keys together: without the ESP key, an older version signed ESP binaries
    # (content we do not control) with the main key, so that key must go too. A new
    # main key forces a grub-install (see cmd_prepare).
    log "generating the GRUB GPG signing keys"
    rm -rf "$GNUPGHOME" "$ESP_GNUPGHOME" "$PUBKEY" "$ESP_PUBKEY"
    install -d -m 700 "$STATE" "$GNUPGHOME" "$ESP_GNUPGHOME"
    gen_key "$GNUPGHOME" "$PUBKEY" "GRUB Secure Boot"
    gen_key "$ESP_GNUPGHOME" "$ESP_PUBKEY" "GRUB Secure Boot ESP"
  fi
}

# gen_key GNUPGHOME PUBKEY_OUT NAME
gen_key() {
  # GRUB only verifies RSA/DSA. No passphrase: signing runs unattended on every rebuild.
  GNUPGHOME=$1 gpg --batch --quiet --pinentry-mode loopback --passphrase '' \
    --quick-gen-key "$3 ($(uname -n)) <root@localhost>" rsa4096 sign never
  GNUPGHOME=$1 gpg --batch --export >"$2.tmp"
  mv "$2.tmp" "$2"
}

# gpg_sign GNUPGHOME FILE
gpg_sign() {
  rm -rf -- "$2.sig.tmp"
  GNUPGHOME=$1 gpg --batch --yes --quiet --digest-algo SHA256 --detach-sign -o "$2.sig.tmp" "$2"
  # mv would move it into a directory planted there.
  [[ -f $2.sig ]] || rm -rf -- "$2.sig"
  mv "$2.sig.tmp" "$2.sig"
}

# The signatures that we made are kept in $SIG_CACHE/KIND/ID/HASH-SIGHASH.sig, next to the
# keys (root only): HASH is the signed content's, SIGHASH the signature's. ID stands for
# what the signature depends on besides the content (the key, the trusted certificates).
# Nothing on /boot is trusted: the caller has already checked that each file may be signed,
# and a .sig that differs from ours is replaced. The result is what signing everything
# again would give, which takes about 25 ms per file and is what NIXOS_INSTALL_BOOTLOADER=1
# (the recovery procedure) does.
declare -A HASH=() CACHED=()
CACHE=

# hash_files FILE...: set HASH[FILE]. Files that cannot be read get no hash, and neither do
# names with special characters ("\HASH  NAME"): callers treat those as changed.
hash_files() {
  local line
  (($#)) || return 0
  while IFS= read -r line; do HASH[${line:66}]=${line:0:64}; done < <(sha256sum -- "$@" 2>/dev/null)
}

# open_cache KIND ID: set CACHE, and CACHED[HASH] to the SIGHASH of each intact signature.
open_cache() {
  local d f name
  CACHE=$SIG_CACHE/$1/$2
  CACHED=()
  for d in "$SIG_CACHE/$1"/*; do [[ $d == "$CACHE" ]] || rm -rf -- "$d"; done
  mkdir -p "$CACHE"
  [[ ${NIXOS_INSTALL_BOOTLOADER:-} != 1 ]] || return 0
  hash_files "$CACHE"/*.sig
  for f in "$CACHE"/*.sig; do
    name=${f##*/}
    name=${name%.sig}
    # A power loss may have left an incomplete file.
    if [[ ${HASH[$f]:-} == "${name#*-}" ]]; then CACHED[${name%-*}]=${name#*-}; fi
  done
}

# sign_cached GNUPGHOME FILE...: give each FILE, already hashed, its signature. Sets SIGNED.
SIGNED=0
sign_cached() {
  local home=$1 f h s
  local -A used=()
  local -a copies=()
  shift
  SIGNED=0
  for f in "$@"; do
    # A directory or a FIFO planted there would make every rebuild fail.
    [[ -f $f.sig ]] || rm -rf -- "$f.sig"
  done
  hash_files "${@/%/.sig}"
  for f in "$@"; do
    h=${HASH[$f]:-}
    s=${CACHED[${h:-none}]:-}
    if [[ -z $s ]]; then
      gpg_sign "$home" "$f"
      SIGNED=$((SIGNED + 1))
      [[ -n $h ]] || continue
      s=$(sha "$f.sig")
      cp "$f.sig" "$CACHE/$h-$s.sig"
      CACHED[$h]=$s
    elif [[ ${HASH[$f.sig]:-} != "$s" ]]; then
      copies+=("$CACHE/$h-$s.sig" "$f.sig")
    fi
    used[$h-$s]=1
  done
  ((${#copies[@]} == 0)) || printf '%s\0' "${copies[@]}" | xargs -0 -n 2 -P 4 cp --remove-destination --
  for f in "$CACHE"/*; do
    h=${f##*/}
    [[ -n ${used[${h%.sig}]:-} ]] || rm -rf -- "$f"
  done
}

# sign_main BOOT CFG: sign CFG and $TO_SIGN with the main key.
sign_main() {
  # CFG is always signed, which also checks the key: GRUB only knows $PUBKEY.
  gpg_sign "$GNUPGHOME" "$2"
  gpgv --quiet --keyring "$PUBKEY" "$2.sig" "$2" 2>/dev/null ||
    die "the key in $GNUPGHOME does not match $PUBKEY, GRUB would refuse to boot. Restore both from the same backup, or delete $PUBKEY, then rebuild before rebooting."
  # Change the version when gpg_sign changes, to replace the signatures made before.
  open_cache main "v1-$(sha "$PUBKEY")"
  hash_files "${TO_SIGN[@]}"
  sign_cached "$GNUPGHOME" "${TO_SIGN[@]}"
  TO_SIGN+=("$2")
  log "signed $((SIGNED + 1)) of ${#TO_SIGN[@]} files in $1"
}

# Last 32 bits of the ESP key's fingerprint, the form GRUB's `distrust` takes.
esp_keyid() {
  local out fpr
  out=$(GNUPGHOME=$ESP_GNUPGHOME gpg --batch --with-colons --fingerprint)
  fpr=$(grep -m1 '^fpr:' <<<"$out" | cut -d: -f10)
  [[ ${#fpr} == 40 ]] || die "cannot read the ESP key fingerprint"
  echo "${fpr: -8}"
}

# prepare BOOT_PATH EFI_BINARY...
# Runs inside install-grub.pl before grub-install. Forces a fresh grub-install
# when the installed GRUB image is not ours, so we never sign a foreign binary.
cmd_prepare() {
  local boot=$1 efi reinstall=0
  shift
  ensure_keys
  cmp -s "$PUBKEY" "$boot/grub/secureboot-pubkey.gpg" || reinstall=1
  for efi in "$@"; do
    sb_signed "$efi" && grub_known "$efi" || reinstall=1
  done
  if ((reinstall)); then
    log "forcing grub-install for $boot"
    rm -f "$boot/grub/state"
  fi
}

TO_SIGN=()

# Copy SRC over DST when they differ (DST was modified outside of NixOS).
restore() {
  if ! cmp -s "$1" "$2"; then
    log "warning: $2 does not match $1, restoring it"
    cp "$1" "$2.tmp"
    mv "$2.tmp" "$2"
  fi
}

# sb_sign_if_unsigned_pe FILE NAME: db-sign an unsigned PE image from extraFiles, only if
# NAME is in $GSB_SIGN_PE (e.g. memtest86): a db-signed EFI shell would bypass Secure Boot.
sb_sign_if_unsigned_pe() {
  [[ $(head -c2 "$1") == MZ ]] || return 0
  local out
  # No pipe: under pipefail, sbverify's exit status would decide instead of its output.
  out=$(sbverify --list "$1" 2>&1 || true)
  [[ $out == *'No signature table'* ]] || return 0
  grep -qxF -- "$2" <<<"${GSB_SIGN_PE:-}" ||
    die "extraFiles.\"$2\" is an unsigned EFI image; add it to boot.loader.grub.secureBoot.firmwareSignedExtraFiles if it is safe to run (not a shell or bootloader)"
  sbctl sign "$1" >/dev/null
}

collect_kernels() {
  local boot=$1 toplevel=$2 sys s k p name f src hash
  declare -A src_of kind_of
  for sys in "$toplevel" /nix/var/nix/profiles/system-*-link /nix/var/nix/profiles/system-profiles/*-link; do
    for s in "$sys" "$sys"/specialisation/*; do
      for k in kernel initrd xen.gz; do
        [[ -e $s/$k ]] || continue
        p=$(readlink -f "$s/$k")
        # Same naming as copyToKernelsDir in install-grub.pl.
        name=${p#/nix/store/}
        name=${name//\//-}
        src_of[$name]=$p
        kind_of[$name]=$k
      done
    done
  done

  local manifest_new=$MANIFEST.new
  : >"$manifest_new"
  for f in "$boot"/kernels/*; do
    name=${f##*/}
    case $name in *.sig | *.tmp) continue ;; esac
    if [[ $name == *-secrets ]]; then
      # install-grub.pl regenerates initrd secrets on every run.
      TO_SIGN+=("$f")
      continue
    fi
    src=${src_of[$name]:-}
    [[ -n $src ]] || die "$f does not belong to any system generation, refusing to sign it"
    if [[ ${kind_of[$name]} == kernel ]]; then
      hash=$(sha "$f")
      # Ours and signed with the current db key (the key may have been rotated).
      if ! grep -qxF "$hash $name" "$MANIFEST" 2>/dev/null || ! sb_signed "$f"; then
        sbctl sign -o "$f.tmp" "$src" >/dev/null
        mv "$f.tmp" "$f"
        hash=$(sha "$f")
      fi
      echo "$hash $name" >>"$manifest_new"
    else
      restore "$src" "$f"
    fi
    TO_SIGN+=("$f")
  done
  mv "$manifest_new" "$MANIFEST"
}

# GRUB modules, fonts and translations must be byte-identical to the GRUB package.
collect_grub_files() {
  local boot=$1 libdir=$2 share=$3 f lang
  local -A src=()
  # core.efi, load.cfg and *.sig have no counterpart; GRUB never reads them at runtime.
  for f in "$boot/grub/${libdir##*/}"/*; do src[$f]=$libdir/${f##*/}; done
  for f in "$boot"/grub/fonts/*.pf2; do src[$f]=$share/${f##*/}; done
  for f in "$boot"/grub/locale/*.mo; do
    lang=${f##*/}
    src[$f]=$share/../locale/${lang%.mo}/LC_MESSAGES/grub.mo
  done
  for f in "${!src[@]}"; do
    if [[ ! -e ${src[$f]} ]]; then
      unset "src[$f]"
    elif [[ ! -f $f ]]; then
      # Reading a FIFO planted there would hang.
      rm -rf -- "$f"
    fi
  done
  # One process for all the files instead of one each.
  hash_files "${!src[@]}" "${src[@]}"
  for f in "${!src[@]}"; do
    [[ -n ${HASH[$f]:-} && ${HASH[$f]} == "${HASH[${src[$f]}]:-}" ]] || restore "${src[$f]}" "$f"
    TO_SIGN+=("$f")
  done
}

ESP_SIGN=()

# Lines os-prober may emit for an EFI chainload entry (GRUB's 30_os-prober "efi" case).
# Anything else (other OSes' kernels, which the firmware refuses anyway) is dropped.
# shellcheck disable=SC2016 # literal GRUB script
OS_PROBER_LINES=(
  '^if \[ "\$grub_platform" = "efi" \]; then$'
  '^fi$'
  "^menuentry '[^']*'( --class [[:alnum:]_]+)* \\\$menuentry_id_option 'osprober-efi-[[:alnum:]-]+' \\{\$"
  '^[[:space:]]+(savedefault|else|fi)$'
  '^[[:space:]]+insmod [[:alnum:]_]+$'
  "^[[:space:]]+set root='[[:alnum:],]+'\$"
  '^[[:space:]]+if \[ x\$feature_platform_search_hint = xy \]; then$'
  '^[[:space:]]+search --no-floppy --fs-uuid --set=root( +--hint(-[a-z]+)?=[[:alnum:],]+)* +[[:alnum:]-]+$'
  '^[[:space:]]+chainloader /[[:alnum:]/._-]+$'
  '^\}$'
)

os_prober_line_ok() {
  local re
  for re in "${OS_PROBER_LINES[@]}"; do [[ $1 =~ $re ]] && return 0; done
  return 1
}

# install-grub.pl appends os-prober's output verbatim, and os-prober copies kernel
# parameters from other partitions' grub.cfg unescaped: "ro ; set check_signatures=no"
# on any unencrypted partition would end up in grub.cfg, signed by us. Keep only
# entries made exclusively of the lines above.
filter_os_prober() {
  local cfg=$1 i start=-1 end=-1 depth=0 line ok=1
  local -a lines out unit=()
  mapfile -t lines <"$cfg"
  # install-grub.pl's own config ends with its "All configurations"/"Profile" submenus;
  # os-prober never emits a line starting with `submenu "` (it single-quotes titles).
  # Only top-level submenus count: generations with specialisations have nested ones.
  for ((i = 0; i < ${#lines[@]}; i++)); do
    if ((start < 0)); then
      [[ ${lines[i]} == 'submenu "'* ]] || continue
      start=$i
      depth=0
    fi
    if [[ ${lines[i]} =~ \{[[:space:]]*$ ]]; then depth=$((depth + 1)); fi
    if [[ ${lines[i]} =~ ^[[:space:]]*\}[[:space:]]*$ ]]; then depth=$((depth - 1)); fi
    if ((depth == 0)); then
      end=$i
      start=-1
    fi
  done
  ((start < 0)) || die "unterminated submenu in $cfg"
  ((end >= 0)) || die "cannot find the NixOS submenus in $cfg"
  ((end + 1 < ${#lines[@]})) || return 0

  out=("${lines[@]:0:end+1}")
  depth=0
  for ((i = end + 1; i < ${#lines[@]}; i++)); do
    line=${lines[i]}
    # Blank lines and comments between entries.
    if ((depth == 0)) && [[ $line =~ ^[[:space:]]*(#.*)?$ ]]; then continue; fi
    unit+=("$line")
    os_prober_line_ok "$line" || ok=0
    if [[ $line =~ (\{|;[[:space:]]*then)[[:space:]]*$ ]]; then depth=$((depth + 1)); fi
    if [[ $line =~ ^[[:space:]]*(\}|fi)[[:space:]]*$ ]]; then depth=$((depth - 1)); fi
    if ((depth <= 0)); then
      if ((ok && depth == 0)); then
        out+=("${unit[@]}")
      else
        log "warning: dropping os-prober entry: ${unit[0]}"
      fi
      unit=()
      ok=1
      depth=0
    fi
  done
  ((${#unit[@]} == 0)) || log "warning: dropping unterminated os-prober output: ${unit[0]}"
  printf '%s\n' "${out[@]}" >"$cfg.tmp"
  mv "$cfg.tmp" "$cfg"
}

# EFI binaries on the ESP (Windows Boot Manager, other distributions' shim or GRUB)
# that GRUB chainloads. The firmware checks their Authenticode signature at
# LoadImage; GRUB's check_signatures additionally requires a detached .sig.
# Anyone with the disk can write there, so they get the ESP key, never the main one,
# and only when the firmware would run them anyway (signed by a db certificate).
collect_esp() {
  local esp=$1 f
  [[ -d $esp/EFI ]] || return 0
  load_db_certs
  while IFS= read -r -d '' f; do
    if esp_trusted "$f"; then
      ESP_SIGN+=("$f")
    else
      log "not signing $f: not signed by a certificate in the firmware's db"
    fi
  done < <(find "$esp/EFI" -type f -iname '*.efi' -print0)
}

# sign_esp ESP: sign the EFI binaries on the ESP with the ESP key.
sign_esp() {
  local esp=$1 f
  local -a found=()
  local -A main=()
  [[ -d $esp/EFI ]] || return 0
  # Files traced to the store (extraFiles under EFI/) keep their main-key signature.
  for f in "${TO_SIGN[@]}"; do main[$f]=1; done
  while IFS= read -r -d '' f; do
    [[ -n ${main[$f]:-} ]] || found+=("$f")
  done < <(find "$esp/EFI" -type f -iname '*.efi' -print0)
  # Only trusted binaries are in the cache, and the ID changes with the trusted certificates.
  # Change the version when esp_trusted or load_db_certs gets stricter, too.
  open_cache esp "v1-$(cat "$ESP_PUBKEY" "$DB_CERT" "$DB_VAR" 2>/dev/null | sha256sum | cut -d' ' -f1)"
  hash_files "${found[@]}"
  load_db_certs
  for f in "${found[@]}"; do
    if [[ -n ${CACHED[${HASH[$f]:-none}]:-} ]] || esp_trusted "$f"; then
      ESP_SIGN+=("$f")
    else
      log "not signing $f: not signed by a certificate in the firmware's db"
    fi
  done
  sign_cached "$ESP_GNUPGHOME" "${ESP_SIGN[@]}"
  log "signed $SIGNED of ${#ESP_SIGN[@]} EFI binaries in $esp"
}

# The certificates of the firmware's db (yours, and Microsoft's with --microsoft): only
# the KEK owner can change it. Trusting less in GRUB would not help: whatever these
# sign, the firmware already boots in place of our GRUB image.
DB_CERTS=()
CA_DIR=
cleanup() {
  local h
  rm -rf "$CA_DIR"
  # Signing starts agents that keep the keys in memory and delay the next shutdown by 90 s.
  for h in "$GNUPGHOME" "$ESP_GNUPGHOME"; do
    [[ ! -d $h ]] || gpgconf --homedir "$h" --kill all >/dev/null 2>&1 || true
  done
}
trap cleanup EXIT
load_db_certs() {
  local c subj
  [[ -e $DB_VAR && -z $CA_DIR ]] || return 0
  CA_DIR=$(mktemp -d)
  # 4 bytes of attributes, then EFI_SIGNATURE_LISTs.
  tail -c +5 "$DB_VAR" >"$CA_DIR/db.esl"
  sig-list-to-certs "$CA_DIR/db.esl" "$CA_DIR/c" >/dev/null 2>&1 || true
  for c in "$CA_DIR"/c-*.der; do
    subj=$(openssl x509 -inform DER -in "$c" -noout -subject -nameopt RFC2253 2>/dev/null) || continue
    openssl x509 -inform DER -in "$c" -out "$c.pem"
    DB_CERTS+=("$c.pem")
    log "trusting ESP binaries signed by ${subj#subject=}"
  done
}

esp_trusted() {
  local c
  sb_signed "$1" && return 0
  for c in "${DB_CERTS[@]}"; do
    sbverify --cert "$c" "$1" >/dev/null 2>&1 && return 0
  done
  return 1
}

# other_efi_entries ESP OWN_EFI_BINARY...: a chainload entry for each other bootloader on
# the ESP (other Linux distributions' shim or GRUB); os-prober only finds Windows there.
# Names go into grub.cfg, so only plain ones are used.
other_efi_entries() {
  local esp=$1 uuid d name f
  shift
  declare -A own
  for f in "$@"; do own[${f%/*}]=1; done
  uuid=$(findmnt -no UUID --target "$esp")
  [[ $uuid =~ ^[[:alnum:]-]+$ ]] || die "cannot read the UUID of $esp"
  load_db_certs
  for d in "$esp"/EFI/*/; do
    d=${d%/}
    name=${d##*/}
    case ${name,,} in boot | microsoft) continue ;; esac
    [[ -z ${own[$d]:-} ]] || continue
    f=$(find "$d" -maxdepth 1 -type f -iname 'shim*.efi' -print -quit)
    [[ -n $f ]] || f=$(find "$d" -maxdepth 1 -type f -iname 'grub*.efi' -print -quit)
    [[ -n $f ]] || continue
    if [[ ! $name =~ ^[[:alnum:]._-]+$ || ! ${f##*/} =~ ^[[:alnum:]._-]+$ ]]; then
      log "warning: skipping $f: unexpected characters in its name"
      continue
    fi
    esp_trusted "$f" || continue
    printf "menuentry '%s' --class os {\n  search --no-floppy --fs-uuid --set=root %s\n  chainloader /EFI/%s/%s\n}\n" \
      "$name" "$uuid" "$name" "${f##*/}"
  done
}

# Remove signatures that we did not produce in this run. The ESP (and /boot's top
# level, often the ESP) is shared with the firmware and other systems: HP keeps its
# BIOS recovery .sig in EFI/HP/BIOS/Current. There, only our keys' leftovers go;
# GRUB trusts no other key, so anyone else's .sig is inert.
prune_sigs() {
  local boot=$1 esp=$2 f h id ids
  declare -A keep
  for f in "${TO_SIGN[@]}" "${ESP_SIGN[@]}"; do keep[$f.sig]=1; done
  ids=$(for h in "$GNUPGHOME" "$ESP_GNUPGHOME"; do
    GNUPGHOME=$h gpg --batch --with-colons --list-keys | grep '^pub:' | cut -d: -f5
  done)
  while IFS= read -r -d '' f; do
    [[ -z ${keep[$f]:-} ]] || continue
    case $f in
      "$boot"/grub/* | "$boot"/kernels/* | "$boot"/theme/*) ;;
      *)
        id=$(gpg --batch --list-packets "$f" 2>/dev/null | grep -m1 -oE 'keyid [0-9A-F]{16}' || true)
        if [[ -z $id ]] || ! grep -qxF "${id#keyid }" <<<"$ids"; then continue; fi
        ;;
    esac
    rm -f "$f"
  done < <(
    find "$boot/grub" "$boot/kernels" "$boot/theme" "$esp/EFI" -type f -name '*.sig' -print0 2>/dev/null
    find "$boot" "$esp" -maxdepth 1 -type f -name '*.sig' -print0 2>/dev/null
  )
}

# sign BOOT_PATH ESP GRUB_LIBDIR GRUB_SHAREDIR TOPLEVEL EFI_BINARY...
# Runs after install-grub.pl. Extra files (relative to the ESP) come from $GSB_EXTRA_FILES.
cmd_sign() {
  local boot=$1 esp=$2 libdir=$3 share=$4 toplevel=${5:-/nix/var/nix/profiles/system} f
  shift 5
  [[ -s $PUBKEY ]] || die "missing $PUBKEY"
  no_symlinks "$boot" "$esp"

  for f in "$@"; do
    [[ -e $f ]] || die "GRUB image $f not found"
    # cmd_prepare forced a reinstall if it was not ours, so an unknown image is fresh
    # from grub-install, hence unsigned.
    if ! grub_known "$f" || ! sb_signed "$f"; then
      sb_signed "$f" && die "$f is signed but is not the GRUB image we installed, refusing to keep it"
      sbctl sign "$f" >/dev/null
      sb_signed "$f" || die "failed to sign $f"
      grub_record "$f"
    fi
  done

  collect_kernels "$boot" "$toplevel"
  collect_grub_files "$boot" "$libdir" "$share"

  # Files install-grub.pl rewrites from the Nix store on every run.
  local cfg=$boot/grub/grub.cfg
  [[ -e $cfg ]] || die "$cfg not found"
  filter_os_prober "$cfg"
  [[ -z ${GSB_OTHER_EFI:-} ]] || other_efi_entries "$esp" "$@" >>"$cfg"
  # grubenv changes at runtime (savedefault, grub-reboot) so it cannot carry a
  # signature: read it unsigned, but only the variables the NixOS menu uses.
  # With --disable-cli, GRUB denies every entry that is not --unrestricted, before
  # even asking for a password (normal/auth.c). NixOS leaves specialisations, older
  # generations and os-prober/extra entries restricted, so unlock them all.
  # shellcheck disable=SC2016 # literal GRUB script, not shell expansions
  sed -i -E \
    -e 's|if \[ -s \$prefix/grubenv \]; then|if true; then|' \
    -e 's|^([[:space:]]*)load_env[[:space:]]*$|\1load_env --skip-sig saved_entry next_entry|' \
    -e '/--unrestricted/! s/^([[:space:]]*)(menuentry|submenu)([[:space:]])/\1\2 --unrestricted\3/' \
    "$cfg"
  # Trust the ESP key only while reading the chainloaded image. GRUB keeps going
  # after a failed command, so the distrust also runs when chainloader fails.
  local keyid
  keyid=$(esp_keyid)
  sed -i -E "s|^([[:space:]]*)chainloader([[:space:]].*)?\$|\1trust \$prefix/esp-pubkey.gpg\n\1chainloader\2\n\1distrust $keyid|" "$cfg"
  cp "$ESP_PUBKEY" "$boot/grub/esp-pubkey.gpg"
  TO_SIGN+=("$boot/grub/esp-pubkey.gpg")
  # install-grub.pl only rewrites the ones grub.cfg uses; a leftover is not ours.
  # Compare whole names: a planted background.pn is a substring of background.png.
  local used
  used=$(grep -oE '/(background\.[[:alnum:]]+|converted-font\.pf2)' "$cfg" || true)
  for f in "$boot"/background.* "$boot/converted-font.pf2"; do
    [[ $f != *.sig && -e $f ]] || continue
    if grep -qxF "/${f##*/}" <<<"$used"; then TO_SIGN+=("$f"); fi
  done
  if [[ -d $boot/theme ]]; then
    while IFS= read -r -d '' f; do TO_SIGN+=("$f"); done < <(find "$boot/theme" -type f ! -name '*.sig' -print0)
  fi

  # One "PATH<TAB>STORE_SOURCE" per line. grub.nix copies them in extraPrepareConfig
  # but install-grub.pl ignores its exit status, so compare again before signing.
  local rel src
  while IFS=$'\t' read -r rel src; do
    [[ -n $rel ]] || continue
    restore "$src" "$esp/$rel"
    sb_sign_if_unsigned_pe "$esp/$rel" "$rel"
    TO_SIGN+=("$esp/$rel")
  done <<<"${GSB_EXTRA_FILES:-}"

  sign_main "$boot" "$cfg"
  sign_esp "$esp"
  prune_sigs "$boot" "$esp"
  cp "$PUBKEY" "$boot/grub/secureboot-pubkey.gpg"
  sync
}

# sign-esp ESP: re-sign ESP EFI binaries (e.g. after a Windows update replaced bootmgfw.efi).
cmd_sign_esp() {
  local f
  [[ -s $ESP_PUBKEY ]] || die "missing $ESP_PUBKEY, run nixos-rebuild first"
  no_symlinks "$1"
  collect_esp "$1"
  declare -A keep
  for f in "${ESP_SIGN[@]}"; do keep[$f]=1; done
  # Drop ESP-key signatures of binaries that are no longer trusted.
  while IFS= read -r -d '' f; do
    [[ -z ${keep[$f]:-} && -e $f.sig ]] || continue
    gpg --batch --quiet --verify "$f.sig" "$f" 2>/dev/null || rm -f "$f.sig"
  done < <(find "$1/EFI" -type f -iname '*.efi' -print0 2>/dev/null)
  for f in "${ESP_SIGN[@]}"; do
    # A main-key signature (extraFiles traced to the store) or a current ESP one.
    gpg --batch --quiet --verify "$f.sig" "$f" 2>/dev/null && continue
    GNUPGHOME=$ESP_GNUPGHOME gpg --batch --quiet --verify "$f.sig" "$f" 2>/dev/null && continue
    log "re-signing $f"
    gpg_sign "$ESP_GNUPGHOME" "$f"
  done
}

# enroll SBCTL_ARGS...: enroll keys if the firmware is in Setup Mode.
cmd_enroll() {
  local var=/sys/firmware/efi/efivars/SetupMode-8be4df61-93ca-11d2-aa0d-00e098032b8c
  if [[ ! -e $var ]]; then
    log "no EFI variables available, skipping key enrollment"
    return 0
  fi
  if [[ $(efivar_byte "$var") != 1 ]]; then
    log "firmware is not in Setup Mode, skipping key enrollment"
    return 0
  fi
  log "enrolling Secure Boot keys: sbctl enroll-keys $*"
  sbctl enroll-keys "$@"
}

# check-enrolled: warn when Secure Boot is on but our db certificate is not in the
# firmware's db, i.e. the next boot would refuse GRUB (first activation on a machine
# that already runs Secure Boot with only the vendor keys).
cmd_check_enrolled() {
  local sb=/sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c db=$DB_VAR
  [[ -e $sb && $(efivar_byte "$sb") == 1 ]] || return 0
  local cert
  cert=$(openssl x509 -in "$DB_CERT" -outform DER | od -An -v -t x1 | tr -d ' \n')
  if [[ ! -e $db || $(od -An -v -t x1 "$db" | tr -d ' \n') != *"$cert"* ]]; then
    log "WARNING: Secure Boot is enabled but your db key ($DB_CERT) is not enrolled in the firmware."
    log "WARNING: the firmware will refuse to start GRUB at the next boot. Before rebooting, either"
    log "WARNING: enroll the keys (firmware Setup Mode, then 'sbctl enroll-keys --microsoft') or disable Secure Boot."
  fi
}

cmd=${1:-}
shift || true
case $cmd in
  prepare) cmd_prepare "$@" ;;
  sign) cmd_sign "$@" ;;
  sign-esp) cmd_sign_esp "$@" ;;
  enroll) cmd_enroll "$@" ;;
  check-enrolled) cmd_check_enrolled ;;
  *) die "usage: fuerteboote {prepare|sign|sign-esp|enroll|check-enrolled} ..." ;;
esac
