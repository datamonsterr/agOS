#!/usr/bin/env bash
# Runs inside the Ubuntu 26.04 rootfs (via chroot) at image build time.
# Expects:
#   /tmp/agos-packages  package list (one per line, # comments)
#   /debs               local file: apt repository (Packages file + pool/*.deb)
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C.UTF-8
export LANG=C.UTF-8
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# Prevent services from starting during package postinst scripts.
cat > /usr/sbin/policy-rc.d <<'EOF'
#!/bin/sh
exit 101
EOF
chmod 0755 /usr/sbin/policy-rc.d

# Pin snapd away permanently (matches T3OS no-snapd preference).
mkdir -p /etc/apt/preferences.d
cat > /etc/apt/preferences.d/no-snapd <<'EOF'
Package: snapd
Pin: release a=*
Pin-Priority: -10
EOF

# Apt settings for runtime boxes: no recommends, retries, lock timeout, keep downloaded .debs.
mkdir -p /etc/apt/apt.conf.d
cat > /etc/apt/apt.conf.d/99agos <<'EOF'
APT::Install-Recommends "false";
APT::Install-Suggests "false";
Acquire::Retries "3";
DPkg::Lock::Timeout "120";
APT::Keep-Downloaded-Packages "true";
Binary::apt::APT::Keep-Downloaded-Packages "true";
EOF

# Save normal Ubuntu sources and temporarily point apt only at the local offline repo.
saved_sources=$(mktemp -d)
if [[ -d /etc/apt/sources.list.d ]]; then
  mv /etc/apt/sources.list.d/* "$saved_sources/" 2>/dev/null || true
fi
: > /etc/apt/sources.list
cat > /etc/apt/sources.list.d/local-build.list <<'EOF'
deb [trusted=yes] file:/debs ./
EOF

# Read package list (strip comments and blank lines).
mapfile -t pkgs < <(sed -e 's/#.*//' -e 's/[[:space:]]//g' -e '/^$/d' /tmp/agos-packages)
((${#pkgs[@]} > 0)) || { echo "No packages in /tmp/agos-packages" >&2; exit 1; }

# Update from local repo, upgrade base packages to the snapshot, and install requested packages.
apt-get -o Acquire::Languages=none update
apt-get -y --no-install-recommends -o Dpkg::Options::=--force-unsafe-io -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold dist-upgrade
apt-get -y --no-install-recommends -o Dpkg::Options::=--force-unsafe-io -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold install "${pkgs[@]}"

# Restore Ubuntu's normal archive and security servers (never the snapshot).
rm -f /etc/apt/sources.list.d/local-build.list
cat > /etc/apt/sources.list.d/ubuntu.sources <<'EOF'
Types: deb
URIs: http://archive.ubuntu.com/ubuntu/
Suites: resolute resolute-updates resolute-backports
Components: main universe restricted multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg

Types: deb
URIs: http://security.ubuntu.com/ubuntu/
Suites: resolute-security
Components: main universe restricted multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg
EOF
rm -rf "$saved_sources"

# Remove build-only policy-rc.d.
rm -f /usr/sbin/policy-rc.d

# Refuse unwanted packages if anything pulled them in.
if dpkg-query -W -f='${Status}\n' snapd 2>/dev/null | grep -q 'install ok installed'; then
  echo "snapd must not be installed" >&2
  exit 1
fi

# Remove default "ubuntu" user if present.
if id ubuntu >/dev/null 2>&1; then
  userdel -r ubuntu
fi

# Ensure group users (gid 100) exists and create agent (uid 1000, gid 100, home /home/box, no password).
getent group users >/dev/null || groupadd -g 100 users
useradd -M -u 1000 -g 100 -d /home/box -s /bin/bash agent

# Home directory layout owned by agent:users.
mkdir -p /home/box/.cache /home/box/.config /home/box/.local/bin /home/box/.local/share /home/box/.local/state
chown -R 1000:100 /home/box

# Passwordless sudo for agent, verified with visudo.
mkdir -p /etc/sudoers.d
printf 'agent ALL=(ALL) NOPASSWD:ALL\n' > /etc/sudoers.d/agent
chmod 0440 /etc/sudoers.d/agent
chown 0:0 /etc/sudoers.d/agent
visudo -cf /etc/sudoers.d/agent

# Empty mount points for Nix store and runtime box state.
mkdir -p /nix/store /run/box
chmod 0755 /nix /nix/store /run/box

# Verify C.UTF-8 locale works and set as default.
locale -a | grep -qiE '^c\.utf-?8$'
printf 'LANG=C.UTF-8\n' > /etc/default/locale

# Convenience symlink: fd -> fdfind.
ln -sf /usr/bin/fdfind /usr/local/bin/fd

# Allow pip to install directly inside the ephemeral box.
rm -f /usr/lib/python3*/EXTERNALLY-MANAGED

# Clean apt lists, caches, and package indexes.
rm -rf /var/lib/apt/lists/* /var/cache/apt/archives/*.deb /var/cache/apt/archives/partial/* /var/cache/apt/*.bin
mkdir -p /var/lib/apt/lists/partial /var/cache/apt/archives/partial

# Scrub machine identity, keys, logs, builder network files, backups, and temp files.
: > /etc/machine-id
rm -f /var/lib/dbus/machine-id
rm -f /etc/ssh/ssh_host_*
find /var/log -type f -delete
mkdir -p /var/log/apt
rm -f /etc/resolv.conf /etc/hostname
rm -f /etc/passwd- /etc/group- /etc/shadow- /etc/gshadow- /etc/subuid- /etc/subgid-
rm -rf /tmp/* /var/tmp/*

# Ensure no password hash exists in /etc/shadow.
if awk -F: '$2 ~ /^\$/ { print $1; bad=1 } END { exit bad }' /etc/shadow; then
  :
else
  echo "Unexpected password hash in /etc/shadow" >&2
  exit 1
fi
