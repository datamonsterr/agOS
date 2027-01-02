# shellcheck shell=bash disable=SC2034,SC2154
# Ubuntu 26.04 box image: pinned, complete, clean of keys and logins. dev/vm runs this.
builds=(ubuntu-image)

# Reusable check: fails if a rootfs tree holds keys, logins, machine identity, or password hashes.
check_no_keys_or_logins() { # ROOT_DIR
  local root=$1 bad=0 found f

  # Split literals so dev/rules does not flag this test script itself.
  local pem_hdr="-----""BEGIN [A-Z ]*PRIVATE KEY"
  local age_hdr="AGE-""SECRET-KEY-1"
  local key_pat="${pem_hdr}|${age_hdr}"

  # Exact upstream files known to hold a doc/magic string mentioning a private key header
  # (never their parent folders). Each is still inspected for a real key body below.
  local allowed_key_docs=(
    "etc/ImageMagick-7/mime.xml"
    "usr/local/lib/node_modules/npm/docs/content/using-npm/config.md"
    "usr/local/lib/node_modules/npm/docs/output/using-npm/config.html"
    "usr/local/lib/node_modules/npm/man/man7/config.7"
    "usr/local/lib/node_modules/npm/node_modules/@npmcli/config/lib/definitions/definitions.js"
  )

  # Private key headers anywhere outside /usr/share, package test data, and the 5 exact doc files.
  local find_args=("$root" -xdev -type f
    ! -path "$root/usr/share/*"
    ! -path '*/tests/*'
    ! -path '*/test/*'
    ! -path '*/testdata/*'
    ! -path '*/test-data/*')
  for f in "${allowed_key_docs[@]}"; do
    find_args+=(! -path "$root/$f")
  done
  found=$(find "${find_args[@]}" -exec grep -lIE -e "$key_pat" -- {} + 2>/dev/null || true)
  if [[ -n $found ]]; then
    echo "Private key header found in:"
    printf '%s\n' "$found"
    bad=1
  fi

  # Verify the 5 allowlisted doc/config files hold no real private key (header + base64 body) or age key.
  for f in "${allowed_key_docs[@]}"; do
    [[ -f $root/$f ]] || continue
    if ! python3 - "$root/$f" "$pem_hdr" "$age_hdr" <<'PY'
import re, sys

path, pem_hdr, age_hdr = sys.argv[1:]
text = open(path, encoding="utf-8", errors="replace").read()
if re.search(age_hdr, text):
    print(f"Real age secret key found in {path}")
    raise SystemExit(1)

pem_re = re.compile(pem_hdr + r"-*")
for m in pem_re.finditer(text):
    # Inspect up to 2048 bytes after the header for a real base64 body (multi-line or \n-escaped).
    tail = text[m.end():m.end() + 2048]
    # Split on real newlines or literal \n sequences (as in docs/JS strings).
    chunks = re.split(r'(?:\\+n|\r?\n)', tail)
    for chunk in chunks[1:]:
        s = chunk.strip()
        if not s:
            continue
        if s.startswith("-----" + "END "):
            break
        # Reject placeholder runs like "XXXX"; require a substantial base64-like body chunk.
        if re.fullmatch(r'[A-Za-z0-9+/=]{24,}', s) and not re.fullmatch(r'[Xx]+', s):
            print(f"Real private key body found in {path}")
            raise SystemExit(1)
PY
    then
      bad=1
    fi
  done

  # SSH host keys and *_key files outside /usr/share and package test data.
  found=$(find "$root" -xdev -name 'ssh_host_*' 2>/dev/null || true)
  if [[ -n $found ]]; then
    echo "SSH host keys found:"
    printf '%s\n' "$found"
    bad=1
  fi
  found=$(find "$root" -xdev -type f -name '*_key' \
    ! -path "$root/usr/share/*" \
    ! -path '*/tests/*' \
    ! -path '*/test/*' \
    ! -path '*/testdata/*' \
    ! -path '*/test-data/*' 2>/dev/null || true)
  if [[ -n $found ]]; then
    echo "Files ending in _key found:"
    printf '%s\n' "$found"
    bad=1
  fi

  # Credential and login files anywhere in the image.
  # npm ships an empty /usr/local/lib/node_modules/npm/.npmrc; allow it only when 0 bytes.
  local npm_rc=$root/usr/local/lib/node_modules/npm/.npmrc
  if [[ -e $npm_rc && ( ! -f $npm_rc || -s $npm_rc ) ]]; then
    echo "Non-empty or non-regular npm .npmrc: $npm_rc"
    bad=1
  fi
  found=$(find "$root" -xdev \
    \( -name '.netrc' -o \( -name '.npmrc' ! -path "$npm_rc" \) -o -name '.docker' -o -path '*/gh/hosts.yml' -o -name '.git-credentials' -o -name '.pypirc' \) \
    2>/dev/null || true)
  if [[ -n $found ]]; then
    echo "Login/credential files found:"
    printf '%s\n' "$found"
    bad=1
  fi

  # /root may hold only Ubuntu's default .bashrc and .profile skeletons (still scanned for keys above).
  found=$(find "$root/root" -mindepth 1 \
    ! -path "$root/root/.bashrc" \
    ! -path "$root/root/.profile" 2>/dev/null || true)
  if [[ -n $found ]]; then
    echo "Unexpected entries under /root:"
    printf '%s\n' "$found"
    bad=1
  fi
  found=$(find "$root/home/box" -mindepth 1 \
    ! -path "$root/home/box/.cache" \
    ! -path "$root/home/box/.config" \
    ! -path "$root/home/box/.local" \
    ! -path "$root/home/box/.local/bin" \
    ! -path "$root/home/box/.local/share" \
    ! -path "$root/home/box/.local/state" 2>/dev/null || true)
  if [[ -n $found ]]; then
    echo "Unexpected entries under /home/box:"
    printf '%s\n' "$found"
    bad=1
  fi

  # machine-id must exist and be empty.
  if [[ ! -f $root/etc/machine-id || -s $root/etc/machine-id ]]; then
    echo "/etc/machine-id is missing or non-empty"
    bad=1
  fi

  # No password hash in /etc/shadow.
  found=$(awk -F: '$2 ~ /^\$/ { print $1 }' "$root/etc/shadow" 2>/dev/null || true)
  if [[ -n $found ]]; then
    echo "Password hash in /etc/shadow for: $found"
    bad=1
  fi

  return "$bad"
}

# Reusable check: fails if snapd, Chrome, or Claude are installed — or if dpkg cannot be queried.
check_no_unwanted_packages() { # ROOT_DIR
  local root=$1 installed bad=0 prog
  local chroot_env=(/usr/bin/env PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin)

  installed=$(chroot "$root" "${chroot_env[@]}" /usr/bin/dpkg-query -W -f='${Package}\t${Status}\n') || {
    echo "dpkg-query failed inside $root"
    return 1
  }
  if (($(wc -l <<<"$installed") < 50)); then
    echo "dpkg-query returned unexpectedly few packages ($(wc -l <<<"$installed"))"
    return 1
  fi
  if printf '%s\n' "$installed" | grep -E '^(snapd|google-chrome[^[:space:]]*)[[:space:]].*install ok installed$'; then
    echo "Unwanted package is installed"
    bad=1
  fi

  # Confirm chroot shell execution works before testing absence of binaries.
  chroot "$root" "${chroot_env[@]}" /bin/bash -c 'command -v bash' >/dev/null || {
    echo "Unable to execute bash inside $root"
    return 1
  }
  for prog in snap google-chrome google-chrome-stable claude; do
    if chroot "$root" "${chroot_env[@]}" /bin/bash -c 'command -v "$1"' _ "$prog" >/dev/null 2>&1; then
      echo "Unwanted program found in PATH: $prog"
      bad=1
    fi
  done

  if ! grep -q 'Pin-Priority: -10' "$root/etc/apt/preferences.d/no-snapd"; then
    echo "Missing no-snapd apt pin"
    bad=1
  fi
  return "$bad"
}

tests() {
  local img_dir=${built[0]} img=${built[0]}/ubuntu.erofs mnt=/tmp/agos-ubuntu-test
  local keys_fn unwanted_fn
  keys_fn=$(declare -f check_no_keys_or_logins)
  unwanted_fn=$(declare -f check_no_unwanted_packages)
  local chroot_cmd="/usr/bin/env PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

  know "$img_dir" || return

  # Mount the EROFS image read-only in the VM and ensure cleanup on exit.
  in_vm "sudo umount '$mnt' 2>/dev/null || true; sudo rm -rf '$mnt'; sudo mkdir -p '$mnt'; sudo mount -t erofs -o ro,loop '$img' '$mnt'" || {
    echo "FAIL -     mount ubuntu.erofs read-only"
    failed=1
    return
  }
  trap 'in_vm "sudo umount '\''$mnt'\'' 2>/dev/null || true; sudo rmdir '\''$mnt'\'' 2>/dev/null || true" >/dev/null 2>&1 || true' RETURN

  expect - "store path contains only ubuntu.erofs with no store references" in_vm "
    set -euo pipefail
    mapfile -t files < <(ls -A '$img_dir')
    [[ \${#files[@]} -eq 1 && \${files[0]} == ubuntu.erofs ]]
    [[ -z \$(nix-store --query --references '$img_dir') ]]
  "

  expect - "os-release identifies Ubuntu 26.04" in_vm "
    set -euo pipefail
    grep -Fxq 'ID=ubuntu' '$mnt/etc/os-release'
    grep -Fxq 'VERSION_ID=\"26.04\"' '$mnt/etc/os-release'
  "

  expect - "important programs, node, fd symlink, locale, empty dirs, and apt config are present" in_vm "
    set -euo pipefail
    for prog in node npm npx python3 python pip3 pipx git gh git-lfs curl wget jq rg fd gcc g++ make cmake ninja pkg-config sqlite3 ffmpeg tmux htop strace rsync ssh sudo nano less tree bc file unzip zip xz zstd time xauth Xvfb hyperfine gpg dig ping ip; do
      sudo chroot '$mnt' $chroot_cmd /bin/bash -c 'command -v \"\$1\"' _ \"\$prog\" >/dev/null
    done
    test \"\$(readlink '$mnt/usr/local/bin/fd')\" = /usr/bin/fdfind
    ! compgen -G '$mnt/usr/lib/python3*/EXTERNALLY-MANAGED' >/dev/null
    test -d '$mnt/nix/store' && test -z \"\$(ls -A '$mnt/nix/store')\"
    test -d '$mnt/run/box' && test -z \"\$(ls -A '$mnt/run/box')\"
    sudo chroot '$mnt' $chroot_cmd /usr/bin/locale -a | grep -qiE '^c\\.utf-?8\$'
    grep -q 'archive.ubuntu.com' '$mnt/etc/apt/sources.list.d/ubuntu.sources'
    grep -q 'security.ubuntu.com' '$mnt/etc/apt/sources.list.d/ubuntu.sources'
    ! grep -rq 'snapshot.ubuntu.com' '$mnt/etc/apt/'
    grep -q 'APT::Install-Recommends \"false\";' '$mnt/etc/apt/apt.conf.d/99agos'
    grep -q 'Acquire::Retries \"3\";' '$mnt/etc/apt/apt.conf.d/99agos'
    grep -q 'DPkg::Lock::Timeout \"120\";' '$mnt/etc/apt/apt.conf.d/99agos'
    grep -q 'Keep-Downloaded-Packages \"true\";' '$mnt/etc/apt/apt.conf.d/99agos'
    ! find '$mnt/var/lib/apt/lists' -type f | grep -q .
    ! find '$mnt/var/cache/apt/archives' -name '*.deb' | grep -q .
  "

  expect - "sudo is setuid root" in_vm "
    set -euo pipefail
    sudo_real=\$(sudo chroot '$mnt' $chroot_cmd /usr/bin/readlink -f /usr/bin/sudo)
    [[ -n \$sudo_real ]]
    [[ \$(sudo chroot '$mnt' $chroot_cmd /usr/bin/stat -c '%u:%g %a %F' \"\$sudo_real\") == '0:0 4755 regular file' ]]
  "

  expect - "agent user, home layout, and sudoers are configured without ubuntu user" in_vm "
    set -euo pipefail
    ! grep -q '^ubuntu:' '$mnt/etc/passwd'
    grep -qx 'agent:x:1000:100::/home/box:/bin/bash' '$mnt/etc/passwd'
    grep -qx 'users:x:100:' '$mnt/etc/group'
    for d in '' /.cache /.config /.local /.local/bin /.local/share /.local/state; do
      [[ \$(stat -c '%u:%g' \"$mnt/home/box\$d\") == '1000:100' ]]
    done
    [[ \$(stat -c '%u:%g %a' '$mnt/etc/sudoers.d/agent') == '0:0 440' ]]
    [[ \$(sudo cat '$mnt/etc/sudoers.d/agent') == 'agent ALL=(ALL) NOPASSWD:ALL' ]]
    sudo chroot '$mnt' $chroot_cmd /usr/sbin/visudo -cf /etc/sudoers.d/agent
  "

  expect - "no snapd, chrome, or claude are installed" in_vm "
    set -euo pipefail
    $unwanted_fn
    sudo bash -c \"\$(declare -f check_no_unwanted_packages); check_no_unwanted_packages '$mnt'\"
  "

  expect - "no keys, logins, machine-id, or password hashes are in the image" in_vm "
    set -euo pipefail
    $keys_fn
    sudo bash -c \"\$(declare -f check_no_keys_or_logins); check_no_keys_or_logins '$mnt'\"
    ! test -e '$mnt/etc/resolv.conf' || [[ ! -s '$mnt/etc/resolv.conf' ]]
    ! test -e '$mnt/etc/hostname' || [[ ! -s '$mnt/etc/hostname' ]]
    ! find '$mnt/var/log' -type f -size +0c | grep -q .
  "

  expect - "ubuntu.erofs is 600 MB or less" in_vm "
    set -euo pipefail
    size=\$(stat -c %s '$img')
    echo \"--    ubuntu.erofs size: \$size bytes (\$((size / 1024 / 1024)) MiB)\"
    ((size > 0 && size <= 600 * 1000 * 1000))
  "

  expect - "Python .pyc headers match their .py sources" in_vm "
    set -euo pipefail
    sudo chroot '$mnt' $chroot_cmd /usr/bin/python3 - <<'PY'
import glob, importlib.util, os, struct

checked_ts = 0
checked_hash = 0
mismatched = []
for root in glob.glob('/usr/lib/python3*'):
    if not os.path.isdir(root):
        continue
    for dirpath, _, filenames in os.walk(root):
        if os.path.basename(dirpath) != '__pycache__':
            continue
        parent = os.path.dirname(dirpath)
        for name in filenames:
            if not name.endswith('.pyc'):
                continue
            parts = name.split('.')
            if len(parts) < 3:
                continue
            py = os.path.join(parent, parts[0] + '.py')
            if not os.path.isfile(py):
                continue
            pyc = os.path.join(dirpath, name)
            with open(pyc, 'rb') as f:
                header = f.read(16)
            if len(header) < 16 or header[:4] != importlib.util.MAGIC_NUMBER:
                continue
            flags = struct.unpack('<I', header[4:8])[0]
            if flags & 1:
                expected = importlib.util.source_hash(open(py, 'rb').read())
                actual = header[8:16]
                checked_hash += 1
                if actual != expected:
                    mismatched.append(('hash', py, expected.hex(), actual.hex()))
            else:
                pyc_mtime = struct.unpack('<I', header[8:12])[0]
                py_mtime = int(os.stat(py).st_mtime) & 0xFFFFFFFF
                checked_ts += 1
                if pyc_mtime != py_mtime:
                    mismatched.append(('mtime', py, py_mtime, pyc_mtime))
            if (checked_ts + checked_hash) >= 100 and not mismatched:
                break
        if (checked_ts + checked_hash) >= 100 and not mismatched:
            break

total = checked_ts + checked_hash
if total == 0:
    raise SystemExit('no .pyc files found to verify')
if mismatched:
    sample = mismatched[:5]
    raise SystemExit(f'.pyc mismatch (e.g. {sample})')
print(f'--    verified {total} .pyc file(s) ({checked_hash} hash-based, {checked_ts} timestamp-based)')
PY
  "
}
