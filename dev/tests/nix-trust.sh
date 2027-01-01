# shellcheck shell=bash disable=SC2034,SC2154
# Nix trust and refusal tests (U14): wrong key, ?trusted=1 unsigned cache, garbage key message,
# short-list comparison of nix config show --json, plugin-files, access-tokens, netrc-file, priority,
# duplicate key names, NIX_CONFIG/NIX_USER_CONF_FILES overrides, /etc/nix/agos.conf and machines
# bypasses, refusal before first download (silent.hits == 0), and agos-update rejecting a config key.
# shellcheck source=dev/tests/nix.bash
. dev/tests/nix.bash
builds=()

wrong_key_and_unsigned_cache_refused() {
  local pkg2 pkg_unsigned good_pub wrong_pub before
  pkg2=$(in_vm "cat $key_dir/pkg2" </dev/null) || return
  pkg_unsigned=$(in_vm "cat $key_dir/pkg_unsigned" </dev/null) || return
  good_pub=$(in_vm "cat $key_dir/good.pub" </dev/null) || return
  wrong_pub=$(in_vm "cat $key_dir/wrong.pub" </dev/null) || return
  [[ -n $pkg2 && -n $pkg_unsigned && -n $good_pub && -n $wrong_pub ]] || { echo "missing test packages or keys" >&2; return 1; }

  # Start with a key that could authorize the download. Only the proposed keys may count.
  apply_nix '["hello", "git"]' \
    "Part { nix: \"extra-substituters = http://127.0.0.1:$cache_port?priority=50\\nextra-trusted-public-keys = $good_pub\\n\" }" || return
  in_vm "nix config show trusted-public-keys | grep -Fq '$good_pub'" </dev/null || return
  refuse_nix "wrong cache key" \
    "[\"hello\", \"git\", \"$pkg2\"]" \
    "Part { nix: \"max-jobs = 2\\nextra-substituters = http://127.0.0.1:$cache_port?priority=50\\nextra-trusted-public-keys = $wrong_pub\\n\" }" \
    'not signed by any of the keys' \
    'there is no package' || return
  if in_vm "nix-store --check-validity '$pkg2'" </dev/null 2>/dev/null; then
    echo "package signed by untrusted key entered the store" >&2
    return 1
  fi

  before=$(system) || return
  refuse_nix "extra-substituters with ?trusted=1" \
    "[\"hello\", \"git\", \"$pkg_unsigned\"]" \
    "Part { nix: \"extra-substituters = http://127.0.0.1:$cache_port/unsigned?trusted=1\\n\" }" \
    'trusted|option|query|substituter|not allowed|invalid' || return
  if in_vm "nix-store --check-validity '$pkg_unsigned'" </dev/null 2>/dev/null; then
    echo "unsigned package from ?trusted=1 cache entered the store" >&2
    return 1
  fi
  [[ $(system) == "$before" ]] && undo_within 1
}

garbage_and_duplicate_keys_refused() {
  local good_pub base_key bad_base key
  good_pub=$(in_vm "cat $key_dir/good.pub" </dev/null) || return
  base_key=$(in_vm "nix config show trusted-public-keys | tr ' ' '\n' | grep '^cache.nixos.org-1:' | head -n 1" </dev/null) || return
  [[ -n $good_pub && -n $base_key ]] || { echo "missing good.pub or base key" >&2; return 1; }
  bad_base='cache.nixos.org-1:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA='

  for key in "garbage" "mine-1:abc"; do
    refuse_nix "garbage key $key" '["hello", "git"]' \
      "Part { nix: \"extra-trusted-public-keys = $good_pub $key\\n\" }" \
      'must be NAME:' || return
  done
  refuse_nix "base key name with different key" '["hello", "git"]' \
    "Part { nix: \"extra-trusted-public-keys = $bad_base\\n\" }" \
    'cache\.nixos\.org-1|twice|base|public key' || return
  refuse_nix "wrong base key before real base key" '["hello", "git"]' \
    "Part { nix: \"trusted-public-keys = $bad_base $base_key\\n\" }" \
    'cache\.nixos\.org-1|twice|base|public key' || return
  refuse_nix "duplicate custom key name" '["hello", "git"]' \
    "Part { nix: \"extra-trusted-public-keys = mine-1:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA= mine-1:BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=\\n\" }" \
    'mine-1|twice|duplicate' || return
}

secrets_plugins_and_cache_url_rules_refused() {
  local pw pat p_gh token
  pw='s3cr3tpassw0rd'
  pat='1234567890abcdef'
  p_gh='ghp_'
  token="${p_gh}1234567890abcdefghij"

  refuse_nix "plugin-files" '["hello", "git"]' \
    'Part { nix: "plugin-files = /tmp/agos-missing-plugin.so\n" }' \
    'plugin-files' \
    'cannot read directory|dynamically open' || return
  refuse_nix "access-tokens gitlab PAT" '["hello", "git"]' \
    "Part { nix: \"access-tokens = gitlab.example.com=PAT:$pat\\n\" }" \
    'access-tokens' "$pat" || return
  refuse_nix "access-tokens github token" '["hello", "git"]' \
    "Part { nix: \"access-tokens = github.com=$token\\n\" }" \
    'access-tokens' "$token" || return
  refuse_nix "netrc-file" '["hello", "git"]' \
    'Part { nix: "netrc-file = /etc/nix/netrc\n" }' \
    'netrc-file' || return
  refuse_nix "cache URL user:password@" '["hello", "git"]' \
    "Part { nix: \"extra-substituters = https://user:$pw@127.0.0.1:$cache_port?priority=50\\n\" }" \
    'substituter|@|password|token|invalid' "$pw" || return
  refuse_nix "cache priority 40" '["hello", "git"]' \
    "Part { nix: \"extra-substituters = http://127.0.0.1:$cache_port?priority=40\\n\" }" \
    'priority' || return
}

only_known_settings_can_change() {
  local out
  out=$(remote_bash <<'SH'
python3 -IS - <<'CHECK'
import json
from pathlib import Path
import subprocess
import sys
import tempfile

check = "/run/current-system/base/agos/nix.py"
allowed = """
max-jobs cores extra-platforms system-features builders builders-use-substitutes
substituters trusted-public-keys http-connections max-substitution-jobs connect-timeout
stalled-download-timeout filetransfer-retry-attempts timeout max-silent-time
min-free max-free keep-outputs keep-derivations log-lines
""".split()
with tempfile.TemporaryDirectory() as tmp:
    base, candidate = Path(tmp, "base"), Path(tmp, "candidate")
    base.write_bytes(subprocess.check_output(["nix", "config", "show", "--json"]))
    command = [sys.executable, "-IS", check, base, candidate]
    settings = json.loads(base.read_bytes())
    candidate.write_bytes(base.read_bytes())
    subprocess.run(command, check=True, stdout=subprocess.DEVNULL)
    assert set(allowed) <= settings.keys()
    for name in sorted(settings.keys() - set(allowed)):
        entry = settings[name]
        old = entry["value"]
        entry["value"] = "changed by the test"
        candidate.write_text(json.dumps(settings))
        entry["value"] = old
        result = subprocess.run(command, text=True, capture_output=True)
        if result.returncode != 1 or f'"{name}"' not in result.stderr:
            sys.exit(f"expected a refusal naming {name}, got {result.returncode}: {result.stderr}")
    print(f"checked {len(settings) - len(allowed)} fixed Nix settings")
CHECK
echo agos-nix-list-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-nix-list-ok <<<"$out"
}

allowed_settings_together() {
  local good_pub host_key settings
  good_pub=$(in_vm "cat $key_dir/good.pub" </dev/null) || return
  host_key=$(in_vm 'cat /etc/ssh/ssh_host_ed25519_key.pub' </dev/null) || return
  settings="max-jobs = 2\ncores = 2\nextra-platforms = i686-linux\nextra-system-features = test\nbuilders-use-substitutes = true\n"
  settings+="extra-substituters = http://127.0.0.1:$cache_port?priority=50\nextra-trusted-public-keys = $good_pub\n"
  settings+="http-connections = 8\nmax-substitution-jobs = 4\nconnect-timeout = 10\nstalled-download-timeout = 20\nfiletransfer-retry-attempts = 3\n"
  settings+="timeout = 300\nmax-silent-time = 120\nmin-free = 1000\nmax-free = 2000\nkeep-outputs = true\nkeep-derivations = false\nlog-lines = 30\n"
  apply_nix '["hello", "git"]' \
    "Part { nix: \"$settings\" }, build_on([Builder { host: \"b1.example.test\", host_key: \"$host_key\" }])" || return
  in_vm 'test "$(nix config show log-lines)" = 30 && grep -q "^builders = ssh-ng://agent@b1.example.test " /etc/nix/agos.conf' </dev/null || return
  undo_within 1
}

disallowed_nix_settings_and_bypasses_refused() {
  local good_pub
  good_pub=$(in_vm "cat $key_dir/good.pub" </dev/null) || return
  [[ -n $good_pub ]] || { echo "missing good.pub" >&2; return 1; }

  # Original refusals + every setting from Security 1 table.
  refuse_nix "extra-trusted-users" '["hello", "git"]' 'Part { nix: "extra-trusted-users = nobody\n" }' 'trusted-users' || return
  refuse_nix "build-use-sandbox" '["hello", "git"]' 'Part { nix: "build-use-sandbox = false\n" }' 'sandbox' || return
  refuse_nix "trusted-public-keys without base key" '["hello", "git"]' "Part { nix: \"trusted-public-keys = $good_pub\\n\" }" 'trusted-public-keys' || return
  refuse_nix "substituters without base" '["hello", "git"]' "Part { nix: \"substituters = http://127.0.0.1:$cache_port?priority=50\\n\" }" 'substituters' || return
  refuse_nix "experimental-features without base" '["hello", "git"]' 'Part { nix: "experimental-features = nix-command\n" }' 'experimental-features' || return
  refuse_nix "require-sigs false" '["hello", "git"]' 'Part { nix: "require-sigs = false\n" }' 'require-sigs' || return
  refuse_nix "unknown setting warning" '["hello", "git"]' 'Part { nix: "max-jbos = 9\n" }' 'max-jbos' || return
  refuse_nix "include directive" '["hello", "git"]' 'Part { nix: "include /etc/nix/nix.conf\n" }' 'include /etc|include.*not allowed' || return
  refuse_nix "duplicate setting" '["hello", "git"]' 'Part { nix: "max-jobs = 1\nmax-jobs = 2\n" }' 'max-jobs' || return

  refuse_nix "accept-flake-config" '["hello", "git"]' 'Part { nix: "accept-flake-config = true\n" }' 'accept-flake-config' || return
  refuse_nix "post-build-hook" '["hello", "git"]' 'Part { nix: "post-build-hook = /bin/true\n" }' 'post-build-hook' || return
  refuse_nix "pre-build-hook" '["hello", "git"]' 'Part { nix: "pre-build-hook = /bin/true\n" }' 'pre-build-hook' || return
  refuse_nix "build-hook" '["hello", "git"]' 'Part { nix: "build-hook = /bin/true\n" }' 'build-hook' || return
  refuse_nix "empty build-users-group" '["hello", "git"]' 'Part { nix: "build-users-group =\n" }' 'build-users-group' || return
  refuse_nix "sandbox-fallback" '["hello", "git"]' 'Part { nix: "sandbox-fallback = true\n" }' 'sandbox-fallback' || return
  refuse_nix "extra-sandbox-paths" '["hello", "git"]' 'Part { nix: "extra-sandbox-paths = /etc/ssh\n" }' 'sandbox-paths' || return
  refuse_nix "filter-syscalls" '["hello", "git"]' 'Part { nix: "filter-syscalls = false\n" }' 'filter-syscalls' || return
  refuse_nix "builders @file" '["hello", "git"]' 'Part { nix: "builders = @/home/agent/machines\n" }' 'builders' || return
  refuse_nix "store override" '["hello", "git"]' 'Part { nix: "store = /tmp/other-store\n" }' 'store =|"store"' || return
  refuse_nix "flake-registry override" '["hello", "git"]' 'Part { nix: "flake-registry = /tmp/empty.json\n" }' 'flake-registry' || return
  refuse_nix "substitute false" '["hello", "git"]' 'Part { nix: "substitute = false\n" }' 'substitute' || return
  # /etc/ssl/certs/ca-certificates.crt is already the base value in the VM.
  in_vm 'cert=$(nix config show ssl-cert-file) && echo "--    base ssl-cert-file: $cert" &&
    cp "$cert" /tmp/agos-other-certificates.crt' </dev/null || return
  refuse_nix "ssl-cert-file override" '["hello", "git"]' 'Part { nix: "ssl-cert-file = /tmp/agos-other-certificates.crt\n" }' 'ssl-cert-file' || return
  refuse_nix "extra-experimental-features" '["hello", "git"]' 'Part { nix: "extra-experimental-features = ca-derivations\n" }' 'experimental-features' || return

  # Ways around Part.nix: File overrides and NIX_CONFIG on nix-daemon.
  refuse_nix "File /etc/nix/agos.conf" '["hello", "git"]' 'Part { files: [File { path: "/etc/nix/agos.conf", text: "require-sigs = false\n" }] }' 'agos\.conf' || return
  refuse_nix "File /etc/nix/machines" '["hello", "git"]' 'Part { files: [File { path: "/etc/nix/machines", text: "ssh://bad\n" }] }' 'machines' || return
  refuse_nix "nix-daemon NIX_CONFIG drop-in" '["hello", "git"]' 'Part { services: [Service { name: "nix-daemon", run: "", env: [EnvVar { name: "NIX_CONFIG", value: "accept-flake-config = true" }] }] }' 'NIX_CONFIG' || return

  # Caller environment NIX_CONFIG / NIX_USER_CONF_FILES must not hide a refusal.
  in_vm "printf 'sandbox = true\naccept-flake-config = false\n' >/tmp/agos-override.conf" </dev/null || return
  refuse_nix "NIX_CONFIG env override" '["hello", "git"]' \
    'Part { nix: "accept-flake-config = true\n" }' \
    'accept-flake-config' '' \
    "NIX_CONFIG='accept-flake-config = false' NIX_USER_CONF_FILES=/tmp/agos-override.conf" || return
  in_vm 'rm -f /tmp/agos-override.conf' </dev/null || true
}

refusal_happens_before_first_download() {
  local hits
  in_vm ": | sudo tee '$key_dir/silent.hits' >/dev/null" </dev/null || return
  refuse_nix "refusal before download" \
    '["hello", "git", "/nix/store/00000000000000000000000000000002-agos-never-fetch"]' \
    "Part { nix: \"accept-flake-config = true\\nextra-substituters = http://127.0.0.1:$silent_port?priority=50\\n\" }" \
    'accept-flake-config' || return
  hits=$(in_vm "wc -l <'$key_dir/silent.hits'" </dev/null) || return
  echo "--    silent.hits after refused apply: $hits"
  if ((hits != 0)); then
    echo "refused apply contacted silent cache $hits times before refusing" >&2
    return 1
  fi
}

update_rejects_added_cache_key() {
  local good_pub fake_base rc=0 out
  good_pub=$(in_vm "cat $key_dir/good.pub" </dev/null) || return
  fake_base=$(in_vm "cat $key_dir/fake_base" </dev/null) || return
  [[ -n $good_pub && -n $fake_base ]] || { echo "missing good.pub or fake_base" >&2; return 1; }

  # First make the config's cache and key live in /etc/nix/agos.conf and nix-daemon.
  apply_nix '["hello", "git"]' \
    "Part { nix: \"max-jobs = 2\\nextra-substituters = http://127.0.0.1:$cache_port?priority=50\\nextra-trusted-public-keys = $good_pub\\n\" }" || return

  out=$(remote_bash "$release_port" "$fake_base" "$good_pub" <<'SH'
release_port=$1 fake_base=$2 good_pub=$3
if ! grep -Fq "$good_pub" /etc/nix/agos.conf 2>/dev/null; then
  echo "missing config key in /etc/nix/agos.conf before update trust test" >&2
  exit 1
fi
if ! nix config show trusted-public-keys | grep -Fq "$good_pub"; then
  echo "config key not active in nix config show trusted-public-keys before update trust test" >&2
  exit 1
fi
sudo rm -f /var/lib/agos/failed-release
r=0
timeout 30 sudo AGOS_RELEASES="http://127.0.0.1:$release_port" agos-update </dev/null >/tmp/agos-update.log 2>&1 || r=$?
sudo rm -f /var/lib/agos/failed-release
echo "update_rc=$r"
cat /tmp/agos-update.log
if [[ $r == 0 || $r == 124 ]]; then
  echo "agos-update unexpectedly exited $r" >&2
  exit 1
fi
if grep -Eq 'strange release name|no base system|another system in it|no config yet' /tmp/agos-update.log; then
  echo "agos-update failed on release metadata instead of signature trust" >&2
  exit 1
fi
grep -q 'not signed by any of the keys' /tmp/agos-update.log || {
  echo "agos-update did not report a rejected signature" >&2
  exit 1
}
if nix-store --check-validity "$fake_base" 2>/dev/null; then
  echo "agos-update accepted fake base signed only by config's added key" >&2
  exit 1
fi
rm -f /tmp/agos-update.log
echo agos-update-trust-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-update-trust-ok <<<"$out" || { echo "update trust check ended early" >&2; return 1; }
}

tests() {
  expect - "local signed, unsigned, and fake release caches start offline" setup_local_cache 1
  expect - "every Nix setting outside the allowed list is protected" only_known_settings_can_change
  expect - "all allowed Nix settings work together in one apply" allowed_settings_together
  expect - "wrong key and ?trusted=1 unsigned cache are refused without entering store" wrong_key_and_unsigned_cache_refused
  expect - "garbage keys say must be NAME:, and duplicate or overridden key names are refused" garbage_and_duplicate_keys_refused
  expect - "plugin-files, access-tokens, netrc-file, user:pass@, and priority <= 40 are refused" secrets_plugins_and_cache_url_rules_refused
  expect - "disallowed settings, File bypasses, nix-daemon NIX_CONFIG, and env overrides are refused" disallowed_nix_settings_and_bypasses_refused
  expect - "refused apply fails before the first download (silent.hits == 0)" refusal_happens_before_first_download
  expect - "agos-update refuses a fake base signed only by a config's added key" update_rejects_added_cache_key
  expect U14 "nix trust rules, refusals before download, and update key isolation hold" all_passed
  stop_local_cache
}
