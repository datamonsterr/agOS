# shellcheck shell=bash disable=SC2154
# Multi-account SSH & GitHub workflow in a real VM, completely offline. dev/vm runs this.
# shellcheck source=dev/tests/home.bash
. dev/tests/home.bash

ssh_port=22222

setup_local_sshd() {
  stop_local_sshd
  in_vm "bash -s $ssh_port" <<'SH'
set -eu
port=$1
rm -rf ~/srv ~/.ssh/id_acct_a ~/.ssh/id_acct_a.pub ~/.ssh/id_acct_b ~/.ssh/id_acct_b.pub ~/.ssh/config
mkdir -p ~/srv ~/.ssh
chmod 700 ~/srv ~/.ssh

ssh-keygen -q -t ed25519 -N "" -f ~/srv/host_ed25519
ssh-keygen -q -t ed25519 -N "" -f ~/.ssh/id_acct_a -C "work@example.com"
ssh-keygen -q -t ed25519 -N "" -f ~/.ssh/id_acct_b -C "personal@example.com"

git init -q --bare ~/srv/work.git
git init -q --bare ~/srv/personal.git
git -C ~/srv/work.git symbolic-ref HEAD refs/heads/main
git -C ~/srv/personal.git symbolic-ref HEAD refs/heads/main

cat >~/srv/gate.sh <<'EOF'
#!/bin/sh
set -eu
acct=$1
printf '%s %s\n' "$acct" "${SSH_ORIGINAL_COMMAND:-}" >>"$HOME/srv/auth.log"
exec git-shell -c "${SSH_ORIGINAL_COMMAND:-}"
EOF
chmod 700 ~/srv/gate.sh
: >~/srv/auth.log

{
  printf 'command="%s/srv/gate.sh acct-a",no-port-forwarding,no-X11-forwarding,no-agent-forwarding,no-pty %s\n' "$HOME" "$(cat ~/.ssh/id_acct_a.pub)"
  printf 'command="%s/srv/gate.sh acct-b",no-port-forwarding,no-X11-forwarding,no-agent-forwarding,no-pty %s\n' "$HOME" "$(cat ~/.ssh/id_acct_b.pub)"
} >~/srv/authorized_keys
chmod 600 ~/srv/authorized_keys

cat >~/srv/sshd_config <<EOF
Port $port
ListenAddress 127.0.0.1
HostKey $HOME/srv/host_ed25519
PidFile $HOME/srv/sshd.pid
AuthorizedKeysFile $HOME/srv/authorized_keys
UsePAM no
StrictModes yes
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
PermitUserEnvironment no
LogLevel VERBOSE
EOF

sshd_bin=$(command -v sshd)
"$sshd_bin" -f ~/srv/sshd_config -E ~/srv/sshd.log
for _ in $(seq 1 30); do
  [[ -s ~/srv/sshd.pid ]] && kill -0 "$(cat ~/srv/sshd.pid)" 2>/dev/null && exit 0
  sleep 0.1
done
cat ~/srv/sshd.log >&2
exit 1
SH
}

stop_local_sshd() {
  in_vm 'if [[ -s ~/srv/sshd.pid ]]; then kill "$(cat ~/srv/sshd.pid)" 2>/dev/null || true; rm -f ~/srv/sshd.pid; fi' || true
}

empty_ssh_has_no_dir() {
  in_vm '
    set -eu
    test ! -e /run/current-system/home/ssh
    grep -qF "Include /run/current-system/home/ssh/config" /etc/ssh/ssh_config
    grep -qF "GlobalKnownHostsFile /etc/ssh/ssh_known_hosts /run/current-system/home/ssh/known_hosts" /etc/ssh/ssh_config
  '
}

symlink_trap_fails_openssh() {
  in_vm '
    set -eu
    mkdir -p ~/.ssh && chmod 700 ~/.ssh
    rm -f ~/.ssh/config
    # OpenSSH rejects config symlinks whose target is not owned by root/self or is group/world-writable.
    sudo sh -c "echo Host trap >/tmp/agos-ssh-trap && chown nobody /tmp/agos-ssh-trap && chmod 644 /tmp/agos-ssh-trap"
    ln -s /tmp/agos-ssh-trap ~/.ssh/config
    out=$(ssh -o BatchMode=yes -o ConnectTimeout=2 127.0.0.1 true 2>&1 || true)
    rm -f ~/.ssh/config
    sudo rm -f /tmp/agos-ssh-trap
    echo "$out"
    grep -q "Bad owner or permissions" <<<"$out"
  '
}

apply_multi_ssh() {
  local host_pub
  host_pub=$(in_vm "awk '{print \$1 \" \" \$2}' ~/srv/host_ed25519.pub") || return
  apply_home "namespace fleet

pub fn test_home() -> Home {
    Home {
        git: Git {
            name: \"Default Agent\"
            email: \"default@example.com\"
            signing: .Off
            ignore: []
            lfs: false
            settings: [GitSetting { key: \"init.defaultBranch\", value: \"main\" }]
            folders: [
                GitFolder {
                    folder: \"~/work\"
                    name: \"Work Agent\"
                    email: \"work@example.com\"
                    signing: .Ssh { key: \"/home/agent/.ssh/id_acct_a\" }
                    settings: [
                        GitSetting { key: \"url.ssh://gh-acct-a/.insteadOf\", value: \"https://acct-a.example.test/\" },
                    ]
                },
                GitFolder {
                    folder: \"~/personal\"
                    name: \"Personal Agent\"
                    email: \"personal@example.com\"
                    signing: .Ssh { key: \"/home/agent/.ssh/id_acct_b\" }
                    settings: [
                        GitSetting { key: \"url.ssh://gh-acct-b/.insteadOf\", value: \"https://acct-b.example.test/\" },
                    ]
                },
            ]
        }
        ssh: Ssh {
            hosts: [
                SshHost {
                    host: \"gh-acct-a\"
                    hostname: \"127.0.0.1\"
                    user: \"agent\"
                    port: $ssh_port
                    identity_file: \"/home/agent/.ssh/id_acct_a\"
                    identities_only: true
                    extra: [
                        SshOption { key: \"StrictHostKeyChecking\", value: \"yes\" },
                        SshOption { key: \"UserKnownHostsFile\", value: \"/dev/null\" },
                    ]
                },
                SshHost {
                    host: \"gh-acct-b\"
                    hostname: \"127.0.0.1\"
                    user: \"agent\"
                    port: $ssh_port
                    identity_file: \"/home/agent/.ssh/id_acct_b\"
                    identities_only: true
                    extra: [
                        SshOption { key: \"StrictHostKeyChecking\", value: \"yes\" },
                        SshOption { key: \"UserKnownHostsFile\", value: \"/dev/null\" },
                    ]
                },
                SshHost { host: \"gh-*\", port: 2222 },
            ]
            known_hosts: [
                \"[127.0.0.1]:$ssh_port $host_pub\",
            ]
        }
        files: []
    }
}"
}

ssh_g_resolves_aliases() {
  in_vm "bash -s $ssh_port" <<'SH'
set -eu
port=$1
test -f /run/current-system/home/ssh/config
read -r type key _ < ~/srv/host_ed25519.pub
grep -Fxq "[127.0.0.1]:$port $type $key" /run/current-system/home/ssh/known_hosts
test ! -e ~/.ssh/config

check_alias() {
  local alias=$1 key=$2 out
  out=$(ssh -G "$alias")
  grep -qx "hostname 127.0.0.1" <<<"$out"
  grep -qx "user agent" <<<"$out"
  grep -qx "port $port" <<<"$out"
  grep -qx "identityfile $key" <<<"$out"
  grep -qx "identitiesonly yes" <<<"$out"
  grep -qx "stricthostkeychecking true" <<<"$out"
  grep -qx "globalknownhostsfile /etc/ssh/ssh_known_hosts /run/current-system/home/ssh/known_hosts" <<<"$out"
}

# Both aliases match gh-* too. The first matching Port wins.
check_alias gh-acct-a /home/agent/.ssh/id_acct_a
check_alias gh-acct-b /home/agent/.ssh/id_acct_b
other=$(ssh -G gh-other)
grep -qx "port 2222" <<<"$other"
SH
}

parallel_git_push_and_signing() {
  in_vm 'bash -s' <<'SH'
set -eu
rm -rf ~/work/repo ~/personal/repo
mkdir -p ~/work/repo ~/personal/repo
: >~/srv/auth.log

setup_repo() {
  local dir=$1 remote=$2 email=$3 pub=$4 msg=$5
  git init -q "$dir"
  printf '%s namespaces="git" %s\n' "$email" "$(cat "$pub")" >"$dir/allowed_signers"
  git -C "$dir" config gpg.ssh.allowedSignersFile "$dir/allowed_signers"
  git -C "$dir" remote add origin "$remote"
  printf '%s\n' "$msg" >"$dir/README.md"
  git -C "$dir" add README.md
  git -C "$dir" commit -q -m "$msg"
}

setup_repo ~/work/repo https://acct-a.example.test/home/agent/srv/work.git work@example.com ~/.ssh/id_acct_a.pub "work commit"
setup_repo ~/personal/repo https://acct-b.example.test/home/agent/srv/personal.git personal@example.com ~/.ssh/id_acct_b.pub "personal commit"

work_sha=$(git -C ~/work/repo rev-parse HEAD)
personal_sha=$(git -C ~/personal/repo rev-parse HEAD)

# Verify per-folder identity and SSH signature before pushing.
[[ $(git -C ~/work/repo log -1 --format='%an <%ae>') == "Work Agent <work@example.com>" ]]
[[ $(git -C ~/personal/repo log -1 --format='%an <%ae>') == "Personal Agent <personal@example.com>" ]]
git -C ~/work/repo verify-commit HEAD
git -C ~/personal/repo verify-commit HEAD
# Cross-account signature verification must fail.
if git -C ~/work/repo -c gpg.ssh.allowedSignersFile="$HOME/personal/repo/allowed_signers" verify-commit HEAD; then
  echo "cross-account verify-commit unexpectedly succeeded for work" >&2
  exit 1
fi
if git -C ~/personal/repo -c gpg.ssh.allowedSignersFile="$HOME/work/repo/allowed_signers" verify-commit HEAD; then
  echo "cross-account verify-commit unexpectedly succeeded for personal" >&2
  exit 1
fi

# Push in parallel and check each PID individually.
git -C ~/work/repo push -q origin main &
p1=$!
git -C ~/personal/repo push -q origin main &
p2=$!
p1_rc=0 p2_rc=0
wait "$p1" || p1_rc=$?
wait "$p2" || p2_rc=$?
[[ $p1_rc == 0 && $p2_rc == 0 ]]

# Both bare repositories must hold the exact pushed commit SHA.
[[ $(git -C ~/srv/work.git rev-parse refs/heads/main) == "$work_sha" ]]
[[ $(git -C ~/srv/personal.git rev-parse refs/heads/main) == "$personal_sha" ]]

# ls-remote in parallel and check each PID and returned SHA individually.
git -C ~/work/repo ls-remote origin refs/heads/main >~/srv/ls-work &
p3=$!
git -C ~/personal/repo ls-remote origin refs/heads/main >~/srv/ls-personal &
p4=$!
p3_rc=0 p4_rc=0
wait "$p3" || p3_rc=$?
wait "$p4" || p4_rc=$?
[[ $p3_rc == 0 && $p4_rc == 0 ]]
[[ $(awk '{print $1}' ~/srv/ls-work) == "$work_sha" ]]
[[ $(awk '{print $1}' ~/srv/ls-personal) == "$personal_sha" ]]

cat ~/srv/auth.log
# Strictly key A touched work.git, strictly key B touched personal.git.
grep -q "^acct-a .*work.git" ~/srv/auth.log
grep -q "^acct-b .*personal.git" ~/srv/auth.log
if grep -q "^acct-a .*personal.git" ~/srv/auth.log; then
  echo "acct-a unexpectedly authenticated for personal.git" >&2
  exit 1
fi
if grep -q "^acct-b .*work.git" ~/srv/auth.log; then
  echo "acct-b unexpectedly authenticated for work.git" >&2
  exit 1
fi
SH
}

user_ssh_config_overrides() {
  in_vm '
    set -eu
    rm -f ~/.ssh/config
    printf "Host gh-acct-a\n  User override-user\n  IdentityFile /home/agent/.ssh/id_user_override\n" >~/.ssh/config
    chmod 600 ~/.ssh/config
    out=$(ssh -G gh-acct-a)
    rm -f ~/.ssh/config
    # Scalar options follow first-match-wins (user overrides profile).
    grep -qx "user override-user" <<<"$out"
    grep -qx "hostname 127.0.0.1" <<<"$out"
    # IdentityFile accumulates from user config and profile config, in order.
    mapfile -t ids < <(grep "^identityfile " <<<"$out")
    [[ ${#ids[@]} == 2 ]]
    [[ ${ids[0]} == "identityfile /home/agent/.ssh/id_user_override" ]]
    [[ ${ids[1]} == "identityfile /home/agent/.ssh/id_acct_a" ]]
    # Removing ~/.ssh/config restores profile defaults.
    grep -qx "user agent" < <(ssh -G gh-acct-a)
  '
}

undo_rolls_back_ssh_atomically() {
  undo_within 1 || return
  in_vm '
    set -eu
    test ! -e /run/current-system/home/ssh
    grep -qx "hostname gh-acct-a" < <(ssh -G gh-acct-a)
    grep -qx "user agent" < <(ssh -G gh-acct-a)
  '
}

agos_check_ignores_host_wildcard() {
  in_vm 'sudo rm -f /tmp/agos-root-proxy-ran' || return
  apply_home 'namespace fleet

pub fn test_home() -> Home {
    let h = empty_home()
    h.ssh = Ssh {
        hosts: [
            SshHost {
                host: "*"
                port: 2222
                extra: [
                    SshOption { key: "ProxyCommand", value: "sh -c \"touch /tmp/agos-root-proxy-ran; exit 1\"" },
                ]
            },
        ]
        known_hosts: []
    }
    h
}' || return
  in_vm '
    set -eu
    sudo agos-check --ssh
    test ! -e /tmp/agos-root-proxy-ran
  ' || return
  undo_within 1
}

invalid_ssh_option_refused() {
  local before
  before=$(system) || return
  # Unknown keyword inside a non-matching Host block must be refused before switching.
  ! apply_home 'namespace fleet

pub fn test_home() -> Home {
    let h = empty_home()
    h.ssh = Ssh {
        hosts: [
            SshHost {
                host: "github-work"
                extra: [
                    SshOption { key: "ServerAliveIntervall", value: "60" },
                ]
            },
        ]
        known_hosts: []
    }
    h
}' >"$state/err" 2>&1 || { cat "$state/err"; echo "expected apply to fail for unknown SSH option" >&2; return 1; }
  cat "$state/err"
  grep -q 'invalid home/ssh/config' "$state/err" || return
  ! grep -q 'back on' "$state/err" || return
  grep -q 'ServerAliveIntervall' "$state/err" || return
  [[ $(system) == "$before" ]] || return
  in_vm 'ssh -G example.com >/dev/null' || return

  # Valid keyword with an invalid value inside a non-matching Host block must also be refused.
  ! apply_home 'namespace fleet

pub fn test_home() -> Home {
    let h = empty_home()
    h.ssh = Ssh {
        hosts: [
            SshHost {
                host: "github-work"
                extra: [
                    SshOption { key: "ServerAliveInterval", value: "notanumber" },
                ]
            },
        ]
        known_hosts: []
    }
    h
}' >"$state/err" 2>&1 || { cat "$state/err"; echo "expected apply to fail for invalid SSH option value" >&2; return 1; }
  cat "$state/err"
  grep -q 'invalid home/ssh/config' "$state/err" || return
  ! grep -q 'back on' "$state/err" || return
  grep -q 'ServerAliveInterval' "$state/err" || return
  [[ $(system) == "$before" ]] || return
  in_vm 'ssh -G example.com >/dev/null' || return

  # Malformed CanonicalizePermittedCNAMEs must still be refused despite -o CanonicalizePermittedCNAMEs=none.
  ! apply_home 'namespace fleet

pub fn test_home() -> Home {
    let h = empty_home()
    h.ssh = Ssh {
        hosts: [
            SshHost {
                host: "*"
                extra: [
                    SshOption { key: "CanonicalizePermittedCNAMEs", value: "badvalue" },
                ]
            },
        ]
        known_hosts: []
    }
    h
}' >"$state/err" 2>&1 || { cat "$state/err"; echo "expected apply to fail for malformed CanonicalizePermittedCNAMEs" >&2; return 1; }
  cat "$state/err"
  grep -q 'invalid home/ssh/config' "$state/err" || return
  ! grep -q 'back on' "$state/err" || return
  grep -q 'CanonicalizePermittedCNAMEs' "$state/err" || return
  [[ $(system) == "$before" ]] || return
  in_vm 'ssh -G example.com >/dev/null' || return

  # Valid config referencing an identity_file that does not exist on disk must still apply.
  apply_home 'namespace fleet

pub fn test_home() -> Home {
    let h = empty_home()
    h.ssh = Ssh {
        hosts: [
            SshHost {
                host: "github-future"
                hostname: "github.com"
                user: "git"
                identity_file: "/home/agent/.ssh/does_not_exist_yet"
                identities_only: true
                extra: [
                    SshOption { key: "ServerAliveInterval", value: "60" },
                ]
            },
        ]
        known_hosts: []
    }
    h
}' || return
  in_vm '
    set -eu
    test ! -e /home/agent/.ssh/does_not_exist_yet
    out=$(ssh -G github-future)
    grep -qx "identityfile /home/agent/.ssh/does_not_exist_yet" <<<"$out"
    grep -qx "serveraliveinterval 60" <<<"$out"
  ' || return
  undo_within 1
}

canonicalize_and_env_ssh_passes() {
  # Host * with Canonicalize*/ForkAfterAuthentication and ${HOME}/${XDG_RUNTIME_DIR} must apply
  # cleanly and survive agos-activate without HOME or XDG_RUNTIME_DIR (as in agos-update.service).
  apply_home 'namespace fleet

pub fn test_home() -> Home {
    let h = empty_home()
    h.ssh = Ssh {
        hosts: [
            SshHost {
                host: "*"
                extra: [
                    SshOption { key: "CanonicalizeHostname", value: "yes" },
                    SshOption { key: "CanonicalDomains", value: "example.invalid" },
                    SshOption { key: "CanonicalizeFallbackLocal", value: "no" },
                    SshOption { key: "CanonicalizePermittedCNAMEs", value: "*.a:*.b" },
                    SshOption { key: "ForkAfterAuthentication", value: "yes" },
                    SshOption { key: "IdentityAgent", value: "$${HOME}/.ssh/agent.sock" },
                ]
            },
            SshHost {
                host: "github-xdg"
                extra: [
                    SshOption { key: "IdentityAgent", value: "$${XDG_RUNTIME_DIR}/agent.sock" },
                ]
            },
        ]
        known_hosts: []
    }
    h
}' || return
  in_vm '
    set -eu
    grep -qF "IdentityAgent \${HOME}/.ssh/agent.sock" /run/current-system/home/ssh/config
    grep -qF "IdentityAgent \${XDG_RUNTIME_DIR}/agent.sock" /run/current-system/home/ssh/config
    env -u HOME -u XDG_RUNTIME_DIR sudo -n agos-activate "$(readlink /run/current-system)"
  ' || return
  undo_within 1
}

tests() {
  expect H8 "empty ssh profile creates no ssh directory and /etc/ssh/ssh_config includes it" empty_ssh_has_no_dir
  expect H8 "OpenSSH rejects ~/.ssh/config symlinked to an untrusted owner" symlink_trap_fails_openssh
  expect H8 "local unprivileged sshd starts for offline multi-account test" setup_local_sshd
  expect H8 "multi-account SSH and per-folder Git signing apply cleanly" apply_multi_ssh
  expect H8 "ssh -G uses the first matching port, per-host keys and the declared known hosts" ssh_g_resolves_aliases
  expect H8 "parallel git push and ls-remote use strictly matching keys and verified signatures" parallel_git_push_and_signing
  expect H8 "user ~/.ssh/config overrides scalar options and accumulates IdentityFile" user_ssh_config_overrides
  expect H8 "agos undo removes declarative ssh config atomically within 1 s" undo_rolls_back_ssh_atomically
  expect H8 "agos-check --ssh ignores Host * port and ProxyCommand in profile" agos_check_ignores_host_wildcard
  expect H8 "invalid extra SSH options and values are refused before switching while missing identity_file passes" invalid_ssh_option_refused
  expect H8 "Canonicalize*, ForkAfterAuthentication, and HOME/XDG_RUNTIME_DIR env vars pass apply and envless activate" canonicalize_and_env_ssh_passes
  stop_local_sshd
  timed "multi-account ssh"
}
