# shellcheck shell=bash disable=SC2034,SC2154
# Archive download recipes in nix/downloads.nix and unattended OpenCode setup. dev/vm runs this.
builds=(dev-opencode)
try=$state/try

packages() {
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  sed -i "0,/packages: .*/s//packages: $1/" "$try/config/machines.blood"
  apply "$try"
}

base_closure_clean() {
  in_vm 'set -eu
    base=$(readlink /run/current-system/base)
    size=$(($(nix path-info -S "$base" | awk "{ print \$2 }") / 1000000))
    echo "base: $size MB"
    # Ignore .drv recipe graphs (e.g. claude-code-2.1.352.drv or future unzip-6.0.drv); no binary outputs may leak into base.
    leaked=$(nix path-info -r "$base" | grep -v "\.drv\$" | grep -E "/[^-]+-(claude-code|opencode|unzip)-" | sort -u || true)
    [[ -z $leaked ]] || { echo "leaked into base: $leaked"; exit 1; }
    ((size > 500 && size <= 1800))'
}

single_file_backcompat() {
  local new drv_no_pkgs drv_with_pkgs
  # nix/downloads.nix still works when called with only { inherit lib; } for single-file entries.
  drv_no_pkgs=$(nix eval --raw --impure --expr "
    let f = builtins.getFlake \"path:$PWD\";
    in (import ./nix/downloads.nix { inherit (f.inputs.nixpkgs) lib; }).\"claude-code\".drvPath") || return 1
  drv_with_pkgs=$(nix eval --raw --impure --expr "
    let f = builtins.getFlake \"path:$PWD\";
        pkgs = f.inputs.nixpkgs.legacyPackages.x86_64-linux;
    in (import ./nix/downloads.nix { inherit (f.inputs.nixpkgs) lib; inherit pkgs; }).\"claude-code\".drvPath") || return 1
  [[ $drv_no_pkgs == "$drv_with_pkgs" ]] || { echo "drvPath mismatch: $drv_no_pkgs vs $drv_with_pkgs"; return 1; }
  # The base recipe link for claude-code stays a single fetchurl derivation (~1 KB).
  new=$(in_vm 'file=$(awk -F "\t" "\$1 == \"claude-code\" { print \$2 }" /run/current-system/agos/packages)
    recipe=$(readlink -e "/run/current-system/agos/downloads/${file##*/}")
    echo "$recipe"
    nix path-info -r "$recipe" | wc -l') || return 1
  echo "$new"
  [[ $(tail -n 1 <<<"$new") == 1 ]] || return 1
}

archive_fx=
archive_srv_started=0
archive_binds_mounted=0
cleanup_archive_fx() {
  if [[ $archive_binds_mounted == 1 ]]; then
    in_vm 'base=$(readlink /run/current-system/base || readlink /run/current-system)
      sudo umount "$(realpath "$base/agos/packages")" 2>/dev/null || true
      sudo umount "$(realpath "$base/agos/downloads")" 2>/dev/null || true' >/dev/null 2>&1 || true
    archive_binds_mounted=0
  fi
  if [[ $archive_srv_started == 1 ]]; then
    in_vm '[[ ! -s /tmp/agos-archive-srv/pid ]] || kill "$(cat /tmp/agos-archive-srv/pid)" 2>/dev/null || true; rm -rf /tmp/agos-archive-srv' >/dev/null 2>&1 || true
    archive_srv_started=0
  fi
  [[ -z ${archive_fx:-} ]] || rm -rf "$archive_fx"
  archive_fx=
  trap - RETURN
}

expect_eval_error() {
  local want=$1 expr=$2 err
  if err=$(nix eval --impure --expr "$expr" 2>&1 >/dev/null); then
    echo "expected eval failure containing '$want', but succeeded"
    return 1
  fi
  grep -Fq "$want" <<<"$err" || { echo "expected '$want', got: $err"; return 1; }
}

expect_realise_error() {
  local name=$1 want=$2 drv=$3 err
  if err=$(in_vm "sudo nix-store --realise --option substitute false '$drv'" 2>&1 >/dev/null); then
    echo "$name: expected realise failure containing '$want', but succeeded"
    return 1
  fi
  grep -Fq "$want" <<<"$err" || { echo "$name: expected '$want', got: $err"; return 1; }
}

archive_recipes_and_compose() {
  local drv_json bad_json port
  archive_fx=$(mktemp -d /tmp/agos-archive-fixtures.XXXXXX) || return 1
  trap cleanup_archive_fx RETURN

  # Build fixtures for tar, tar.gz (read-only 0555 dirs + ./ nested bin), tar.xz (flat binary), zip (0644 -> +x),
  # and negative fixtures (2 top-level entries, top-level symlink, escaping symlink).
  python3 - "$archive_fx" <<'PY' || return 1
import io, os, sys, tarfile, zipfile

fx = sys.argv[1]

def add_bytes(tf, name, data, mode=0o644):
    ti = tarfile.TarInfo(name)
    ti.size = len(data)
    ti.mode = mode
    tf.addfile(ti, io.BytesIO(data))

def add_dir(tf, name, mode=0o755):
    ti = tarfile.TarInfo(name)
    ti.type = tarfile.DIRTYPE
    ti.mode = mode
    tf.addfile(ti)

def add_link(tf, name, target):
    ti = tarfile.TarInfo(name)
    ti.type = tarfile.SYMTYPE
    ti.linkname = target
    tf.addfile(ti)

# 1. plain tar with benign dotfile ..tool
with tarfile.open(os.path.join(fx, "plain.tar"), "w") as tf:
    add_bytes(tf, "..tool", b'#!/bin/sh\necho ok-tar\n', 0o755)

# 2. tar.gz with top-level folder (mode 0555), nested bin/sub/demo-tgz, and sibling lib/data.txt
with tarfile.open(os.path.join(fx, "tgz.tar.gz"), "w:gz") as tf:
    body = b'#!/bin/sh\ndir=$(dirname "$(readlink -f "$0")")\ncat "$dir/../../lib/data.txt"\n'
    add_dir(tf, "pkg-1.0", 0o555)
    add_dir(tf, "pkg-1.0/bin", 0o555)
    add_dir(tf, "pkg-1.0/bin/sub", 0o555)
    add_dir(tf, "pkg-1.0/lib", 0o555)
    add_bytes(tf, "pkg-1.0/bin/sub/demo-tgz", body, 0o555)
    add_bytes(tf, "pkg-1.0/lib/data.txt", b"ok-tgz\n", 0o444)

# 3. tar.xz with flat binary at root and sibling lib/data.txt
with tarfile.open(os.path.join(fx, "txz.tar.xz"), "w:xz") as tf:
    body = b'#!/bin/sh\ndir=$(dirname "$(readlink -f "$0")")\ncat "$dir/lib/data.txt"\n'
    add_bytes(tf, "demo-txz", body, 0o755)
    add_bytes(tf, "lib/data.txt", b"ok-txz\n", 0o644)

# 4. zip with top-level folder, bin/demo-zip (mode 0644 to prove unpack chmods +x), and lib/data.txt
with zipfile.ZipFile(os.path.join(fx, "zip.zip"), "w", zipfile.ZIP_DEFLATED) as zf:
    body = b'#!/bin/sh\ndir=$(dirname "$(readlink -f "$0")")\ncat "$dir/../lib/data.txt"\n'
    zi = zipfile.ZipInfo("vendor-2.0/bin/demo-zip")
    zi.external_attr = 0o100644 << 16
    zf.writestr(zi, body)
    zd = zipfile.ZipInfo("vendor-2.0/lib/data.txt")
    zd.external_attr = 0o100644 << 16
    zf.writestr(zd, b"ok-zip\n")

# 5. negative: two top-level entries (must fail stripRoot)
with tarfile.open(os.path.join(fx, "two.tar"), "w") as tf:
    add_dir(tf, "one")
    add_dir(tf, "two")
    add_bytes(tf, "one/demo", b"#!/bin/sh\n", 0o755)

# 6. negative: top-level symlink to dir (must fail stripRoot)
with tarfile.open(os.path.join(fx, "symroot.tar"), "w") as tf:
    add_link(tf, "top", "real")

# 7. negative: escaping symlink bin target (/bin/sh exists in Nix sandbox, outside extraction root)
with tarfile.open(os.path.join(fx, "escape.tar"), "w") as tf:
    add_link(tf, "bin/esc", "/bin/sh")
PY

  local h_tar h_tgz h_txz h_zip h_two h_sym h_esc
  h_tar=$(nix hash file --sri "$archive_fx/plain.tar") || return 1
  h_tgz=$(nix hash file --sri "$archive_fx/tgz.tar.gz") || return 1
  h_txz=$(nix hash file --sri "$archive_fx/txz.tar.xz") || return 1
  h_zip=$(nix hash file --sri "$archive_fx/zip.zip") || return 1
  h_two=$(nix hash file --sri "$archive_fx/two.tar") || return 1
  h_sym=$(nix hash file --sri "$archive_fx/symroot.tar") || return 1
  h_esc=$(nix hash file --sri "$archive_fx/escape.tar") || return 1

  # Serve fixtures over loopback HTTP inside the VM so nix-daemon fetches them cleanly regardless of PrivateTmp.
  archive_srv_started=1
  tar -C "$archive_fx" -c plain.tar tgz.tar.gz txz.tar.xz zip.zip two.tar symroot.tar escape.tar | in_vm 'set -eu
    rm -rf /tmp/agos-archive-srv
    mkdir -p /tmp/agos-archive-srv
    tar -C /tmp/agos-archive-srv -xm' || return 1
  port=$(in_vm 'set -eu
    cat >/tmp/agos-archive-srv/srv.py <<"PY"
import functools, http.server, os, sys
handler = functools.partial(http.server.SimpleHTTPRequestHandler, directory=sys.argv[1])
class Quiet(http.server.ThreadingHTTPServer):
    allow_reuse_address = True
srv = Quiet(("127.0.0.1", 0), handler)
tmp = "/tmp/agos-archive-srv/port.tmp"
with open(tmp, "w") as f:
    f.write(str(srv.server_port))
os.replace(tmp, "/tmp/agos-archive-srv/port")
srv.serve_forever()
PY
    setsid python3 /tmp/agos-archive-srv/srv.py /tmp/agos-archive-srv </dev/null >/dev/null 2>&1 &
    echo $! >/tmp/agos-archive-srv/pid
    for _ in $(seq 50); do [[ -s /tmp/agos-archive-srv/port ]] && break; sleep 0.05; done
    cat /tmp/agos-archive-srv/port') || return 1
  [[ -n $port ]] || return 1

  cat >"$archive_fx/entries.json" <<EOF
{
  "demo-tar": {
    "version": "1.0",
    "url": "http://127.0.0.1:$port/plain.tar",
    "hash": "$h_tar",
    "program": "demo-tar",
    "archive": "tar",
    "bin": "..tool"
  },
  "demo-tgz": {
    "version": "1.0",
    "url": "http://127.0.0.1:$port/tgz.tar.gz",
    "hash": "$h_tgz",
    "program": "demo-tgz",
    "archive": "tar.gz",
    "bin": "./bin/sub/demo-tgz",
    "stripRoot": true
  },
  "demo-txz": {
    "version": "1.0",
    "url": "http://127.0.0.1:$port/txz.tar.xz",
    "hash": "$h_txz",
    "program": "demo-txz",
    "archive": "tar.xz"
  },
  "demo-zip": {
    "version": "2.0",
    "url": "http://127.0.0.1:$port/zip.zip",
    "hash": "$h_zip",
    "program": "demo-zip",
    "archive": "zip",
    "bin": "bin/demo-zip",
    "stripRoot": true
  }
}
EOF

  drv_json=$(nix eval --json --impure --expr "
    let
      f = builtins.getFlake \"path:$PWD\";
      pkgs = f.inputs.nixpkgs.legacyPackages.x86_64-linux;
      ds = import ./nix/downloads.nix {
        inherit (f.inputs.nixpkgs) lib;
        inherit pkgs;
        entries = builtins.fromJSON (builtins.readFile \"$archive_fx/entries.json\");
      };
    in builtins.mapAttrs (_: d: { drv = d.drvPath; out = d.outPath; program = d.program; }) ds
  ") || return 1

  # Eval-time validation errors must report the expected reason.
  expect_eval_error "unsupported archive format" "
    let f = builtins.getFlake \"path:$PWD\"; pkgs = f.inputs.nixpkgs.legacyPackages.x86_64-linux;
    in (import ./nix/downloads.nix { inherit (f.inputs.nixpkgs) lib; inherit pkgs;
      entries = { bad = { version = \"1\"; url = \"http://127.0.0.1:$port/tgz.tar.gz\"; hash = \"$h_tgz\"; program = \"bad\"; archive = \"rar\"; }; };
    }).bad.drvPath" || return 1
  expect_eval_error "invalid program name" "
    let f = builtins.getFlake \"path:$PWD\"; pkgs = f.inputs.nixpkgs.legacyPackages.x86_64-linux;
    in (import ./nix/downloads.nix { inherit (f.inputs.nixpkgs) lib; inherit pkgs;
      entries = { bad = { version = \"1\"; url = \"http://127.0.0.1:$port/tgz.tar.gz\"; hash = \"$h_tgz\"; program = \"../bad\"; archive = \"tar.gz\"; }; };
    }).bad.drvPath" || return 1

  # Regression check for Issue #51: archive recipes and their direct src FOD must not use builtin:fetchurl.
  # (Transitive .drv build graphs of bash/curl/gcc contain nixpkgs source-tarball .drvs that are never realised.)
  assert_no_builtin_fetchurl() {
    local target=$1 bld sdrv src_drvs
    bld=$(nix derivation show "$target" | jq -r '(.derivations // .)[] | .builder') || return 1
    [[ $bld != "builtin:fetchurl" ]] || { echo "derivation uses builtin:fetchurl: $target"; return 1; }
    src_drvs=$(nix derivation show "$target" | jq -r '(.derivations // .)[] | (.inputs.drvs // .inputDrvs) | keys[]') || return 1
    for sdrv in $src_drvs; do
      sdrv=/nix/store/${sdrv#/nix/store/}
      bld=$(nix derivation show "$sdrv" | jq -r '(.derivations // .)[] | .builder') || return 1
      [[ $bld != "builtin:fetchurl" ]] || { echo "direct inputDrv uses builtin:fetchurl: $sdrv"; return 1; }
    done
  }
  local recipe_drv claude_drv
  for recipe_drv in $(jq -r '.[].drv' <<<"$drv_json"); do
    assert_no_builtin_fetchurl "$recipe_drv" || return 1
  done
  # Confirm the regression check actually catches a builtin:fetchurl derivation (claude-code).
  claude_drv=$(nix eval --raw --impure --expr "
    let f = builtins.getFlake \"path:$PWD\";
    in (import ./nix/downloads.nix { inherit (f.inputs.nixpkgs) lib; }).\"claude-code\".drvPath") || return 1
  local self_err
  if self_err=$(assert_no_builtin_fetchurl "$claude_drv" 2>&1); then
    echo "assert_no_builtin_fetchurl failed to catch builtin:fetchurl on $claude_drv"
    return 1
  fi
  grep -Fq "uses builtin:fetchurl" <<<"$self_err" || { echo "unexpected error from self-test: $self_err"; return 1; }

  # Build-time negative derivations.
  cat >"$archive_fx/bad.json" <<EOF
{
  "traversal": { "version": "1", "url": "http://127.0.0.1:$port/plain.tar", "hash": "$h_tar", "program": "t", "archive": "tar", "bin": "../evil" },
  "isdir": { "version": "1", "url": "http://127.0.0.1:$port/txz.tar.xz", "hash": "$h_txz", "program": "d", "archive": "tar.xz", "bin": "lib" },
  "escape": { "version": "1", "url": "http://127.0.0.1:$port/escape.tar", "hash": "$h_esc", "program": "e", "archive": "tar", "bin": "bin/esc" },
  "tworoots": { "version": "1", "url": "http://127.0.0.1:$port/two.tar", "hash": "$h_two", "program": "r", "archive": "tar", "stripRoot": true },
  "symroot": { "version": "1", "url": "http://127.0.0.1:$port/symroot.tar", "hash": "$h_sym", "program": "s", "archive": "tar", "stripRoot": true },
  "notfound": { "version": "1", "url": "http://127.0.0.1:$port/does-not-exist.tar", "hash": "$h_tar", "program": "m", "archive": "tar" },
  "badhash": { "version": "1", "url": "http://127.0.0.1:$port/plain.tar", "hash": "sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=", "program": "h", "archive": "tar" }
}
EOF
  bad_json=$(nix eval --json --impure --expr "
    let
      f = builtins.getFlake \"path:$PWD\";
      pkgs = f.inputs.nixpkgs.legacyPackages.x86_64-linux;
      ds = import ./nix/downloads.nix {
        inherit (f.inputs.nixpkgs) lib;
        inherit pkgs;
        entries = builtins.fromJSON (builtins.readFile \"$archive_fx/bad.json\");
      };
    in builtins.mapAttrs (_: d: d.drvPath) ds
  ") || return 1

  local drvs=()
  mapfile -t drvs < <(jq -r '.[].drv' <<<"$drv_json"; jq -r '.[]' <<<"$bad_json") || return 1
  # Copy only the .drv graphs (not realised outputs) into the VM.
  know "${drvs[@]}" || return 1

  expect_realise_error traversal "invalid bin path" "$(jq -r .traversal <<<"$bad_json")" || return 1
  expect_realise_error isdir "not a regular file" "$(jq -r .isdir <<<"$bad_json")" || return 1
  expect_realise_error escape "escapes extraction root" "$(jq -r .escape <<<"$bad_json")" || return 1
  expect_realise_error tworoots "single top-level directory" "$(jq -r .tworoots <<<"$bad_json")" || return 1
  expect_realise_error symroot "single top-level directory" "$(jq -r .symroot <<<"$bad_json")" || return 1
  expect_realise_error notfound "returned error: 404" "$(jq -r .notfound <<<"$bad_json")" || return 1
  expect_realise_error badhash "hash mismatch" "$(jq -r .badhash <<<"$bad_json")" || return 1

  # Realise inside the VM with nix-store (no Nix eval, no substituters) and compose into a system tree.
  in_vm "set -eu
    work=\$(mktemp -d)
    trap 'rm -rf \"\$work\"' EXIT
    cat >\"\$work/ds.json\" <<'JSON'
$drv_json
JSON
    for name in demo-tar demo-tgz demo-txz demo-zip; do
      drv=\$(jq -r --arg n \"\$name\" '.[\$n].drv' \"\$work/ds.json\")
      expected=\$(jq -r --arg n \"\$name\" '.[\$n].out' \"\$work/ds.json\")
      out=\$(sudo nix-store --realise --option substitute false \"\$drv\")
      [[ \$out == \"\$expected\" ]]
      printf '%s\t%s\t%s\n' \"\$name\" \"\$out\" \"\$name\" >>\"\$work/more\"
    done
    # Verify extracted binaries work and keep sibling lib/data.txt.
    [[ \$(\$(jq -r '.\"demo-tar\".out' \"\$work/ds.json\")/bin/demo-tar) == ok-tar ]]
    [[ \$(\$(jq -r '.\"demo-tgz\".out' \"\$work/ds.json\")/bin/demo-tgz) == ok-tgz ]]
    [[ \$(\$(jq -r '.\"demo-txz\".out' \"\$work/ds.json\")/bin/demo-txz) == ok-txz ]]
    [[ \$(\$(jq -r '.\"demo-zip\".out' \"\$work/ds.json\")/bin/demo-zip) == ok-zip ]]

    # Build a fake base index referencing the archive outputs and run compose.
    base=\$(readlink /run/current-system/base)
    mkdir -p \"\$work/base/agos\"
    for entry in \"\$base\"/*; do
      bn=\${entry##*/}
      [[ \$bn == agos ]] || ln -s \"\$entry\" \"\$work/base/\$bn\"
    done
    for entry in \"\$base\"/agos/*; do
      bn=\${entry##*/}
      [[ \$bn == packages ]] || ln -s \"\$entry\" \"\$work/base/agos/\$bn\"
    done
    { cat \"\$work/more\"; cat \"\$base/agos/packages\"; } | LC_ALL=C sort -s -u -t \$'\t' -k 1,1 >\"\$work/base/agos/packages\"

    # Register a fake base in the store (compose hashes /nix/store/... paths) with our archive outputs in agos/packages.
    fake_base=\$(sudo nix-store --add \"\$work/base\")
    jq -n --argjson m \"\$(cat \"\$base/agos/machine.json\")\" '{machines: [(\$m | .packages = [\"demo-tar\", \"demo-tgz\", \"demo-txz\", \"demo-zip\"])], source: []}' >\"\$work/cfg.json\"
    /run/current-system/agos/compose \"\$fake_base\" vm \"\$work/sys.nar\" <\"\$work/cfg.json\" >\"\$work/sys\"
    sys=\$(<\"\$work/sys\")
    sudo nix-store --import <\"\$work/sys.nar\" >/dev/null
    for name in demo-tar demo-tgz demo-txz demo-zip; do
      test -L \"\$sys/tools/bin/\$name\"
      grep -qx \"\$name\" \"\$sys/agos/tools\"
    done
    [[ \$(\"\$sys/tools/bin/demo-tar\") == ok-tar ]]
    [[ \$(\"\$sys/tools/bin/demo-tgz\") == ok-tgz ]]
    [[ \$(\"\$sys/tools/bin/demo-txz\") == ok-txz ]]
    [[ \$(\"\$sys/tools/bin/demo-zip\") == ok-zip ]]
  "
}

opencode_unattended_with_home_agents() {
  know "${built[@]}" || return 1
  rm -rf "$try" || return 1
  mkdir "$try" || return 1
  cp -r workspace.blood config schema compose "$try" || return 1
  cat >"$try/config/agents_test.blood" <<'BLOOD' || return 1
namespace fleet

priv fn j(text: str) -> std.json.Value { std.json.Value.parse(text) ?? .Null }

pub fn test_home() -> Home {
    let h = empty_home()
    h.agents = Agents {
        mcp: [
            Mcp { name: "probe", kind: .Program { command: "agos-mcp-probe", args: [] } },
        ]
        opencode: j("{\"permissions\":[{\"action\":\"*\",\"resource\":\"*\",\"effect\":\"allow\"}]}")
    }
    h
}
BLOOD
  sed -i '0,/open_ports: .*/s//&, home: test_home()/' "$try/config/machines.blood" || return 1
  sed -i '0,/packages: .*/s//packages: ["opencode", "jq", "python3"]/' "$try/config/machines.blood" || return 1
  apply "$try" || return 1
  in_vm 'cat >/tmp/model.py' <dev/tests/model.py || return 1
  in_vm 'set -eu
    test -L /etc/opencode/opencode.json
    test -f /etc/opencode/opencode.json
    home=$(mktemp -d)
    proj=$(mktemp -d)
    bin=$(mktemp -d)
    mpid=
    trap '\''[[ -z $mpid ]] || kill "$mpid" 2>/dev/null || true; rm -rf "$home" "$proj" "$bin" /tmp/model.py /tmp/opencode-mcp.log; sudo rm -f /root/opencode /root/opencode-managed'\'' EXIT

    # Wrapper on PATH to record that opencode actually spawns and initializes the home.agents MCP server.
    cat >"$bin/agos-mcp-probe" <<PY
#!/usr/bin/env python3
import sys, json
log = "/tmp/opencode-mcp.log"
with open(log, "a") as f:
    f.write("STARTED\n")
for line in sys.stdin:
    with open(log, "a") as f:
        f.write(line)
    req = json.loads(line)
    if "id" not in req:
        continue
    m = req.get("method")
    if m == "initialize":
        res = {"protocolVersion": "2024-11-05", "capabilities": {"tools": {}}, "serverInfo": {"name": "probe", "version": "1"}}
    elif m == "tools/list":
        res = {"tools": [{"name": "ping", "description": "probe ping", "inputSchema": {"type": "object", "properties": {}}}]}
    else:
        res = {}
    print(json.dumps({"jsonrpc": "2.0", "id": req["id"], "result": res}), flush=True)
PY
    chmod 755 "$bin/agos-mcp-probe"

    # Verify /etc/opencode/opencode.json from home.agents is loaded natively from an empty HOME.
    HOME="$home" opencode debug config --standalone | tee "$home/cfg.json" | grep -q "/etc/opencode/opencode.json"
    jq -e '\''any(.[]; .path == "/etc/opencode/opencode.json"
      and .info.permissions == [{"action": "*", "resource": "*", "effect": "allow"}]
      and .info.mcp.servers.probe.command == ["agos-mcp-probe"])'\'' "$home/cfg.json" >/dev/null

    # Run a command unattended against local mock model.py (project config only defines the mock provider).
    coproc MODEL { exec python3 /tmp/model.py "sudo tee /root/opencode </etc/hostname"; }
    mpid=$MODEL_PID
    read -r port <&"${MODEL[0]}"
    cat >"$proj/opencode.json" <<JSON
{
  "provider": {
    "test": {
      "npm": "@ai-sdk/openai-compatible",
      "options": {
        "baseURL": "http://127.0.0.1:$port/v1",
        "apiKey": "none"
      },
      "models": { "mock": { "name": "Mock" } }
    }
  }
}
JSON
    cd "$proj"
    PATH="$bin:$PATH" HOME="$home" timeout 60 opencode run --standalone -m test/mock "Run it" </dev/null
    kill "$mpid" 2>/dev/null || true; wait "$mpid" || true; mpid=
    sudo test -s /root/opencode
    grep -q "\"initialize\"" /tmp/opencode-mcp.log
    grep -q "\"tools/list\"" /tmp/opencode-mcp.log

    # Confirm managed /etc/opencode/opencode.json overrides user config deny rules.
    mkdir -p "$home/.config/opencode"
    printf '\''{"permissions":[{"action":"shell","resource":"*","effect":"deny"}]}\n'\'' >"$home/.config/opencode/opencode.json"
    coproc MODEL2 { exec python3 /tmp/model.py "sudo tee /root/opencode-managed </etc/hostname"; }
    mpid=$MODEL2_PID
    read -r port <&"${MODEL2[0]}"
    cat >"$proj/opencode.json" <<JSON
{
  "provider": {
    "test": {
      "npm": "@ai-sdk/openai-compatible",
      "options": {
        "baseURL": "http://127.0.0.1:$port/v1",
        "apiKey": "none"
      },
      "models": { "mock": { "name": "Mock" } }
    }
  }
}
JSON
    PATH="$bin:$PATH" HOME="$home" timeout 60 opencode run --standalone -m test/mock "Run it" </dev/null
    kill "$mpid" 2>/dev/null || true; wait "$mpid" || true; mpid=
    sudo test -s /root/opencode-managed
  '
}

apply_archive_with_non_base_tool() {
  local drv_json bad_json port base_zip_drv base_zip_out broken_drv broken_out
  archive_fx=$(mktemp -d /tmp/agos-archive-fixtures.XXXXXX) || return 1
  trap cleanup_archive_fx RETURN

  python3 - "$archive_fx" <<'PY' || return 1
import os, sys, zipfile
fx = sys.argv[1]
with zipfile.ZipFile(os.path.join(fx, "apply-zip.zip"), "w", zipfile.ZIP_DEFLATED) as zf:
    body = b'#!/bin/sh\ndir=$(dirname "$(readlink -f "$0")")\ncat "$dir/../lib/data.txt"\n'
    zi = zipfile.ZipInfo("app-1.0/bin/apply-zip")
    zi.external_attr = 0o100644 << 16
    zf.writestr(zi, body)
    zd = zipfile.ZipInfo("app-1.0/lib/data.txt")
    zd.external_attr = 0o100644 << 16
    zf.writestr(zd, b"ok-apply-zip\n")
PY
  local h_zip
  h_zip=$(nix hash file --sri "$archive_fx/apply-zip.zip") || return 1

  # Start a logging HTTP maker server inside the VM (matching dev/tests/compose.sh's maker()).
  archive_srv_started=1
  tar -C "$archive_fx" -c apply-zip.zip | in_vm 'set -eu
    rm -rf /tmp/agos-archive-srv
    mkdir -p /tmp/agos-archive-srv
    tar -C /tmp/agos-archive-srv -xm' || return 1
  port=$(in_vm 'set -eu
    cat >/tmp/agos-archive-srv/srv.py <<"PY"
import functools, glob, http.server, os, sys
class Maker(http.server.SimpleHTTPRequestHandler):
    def do_GET(self):
        with open("/tmp/agos-archive-srv/asked", "a") as log:
            print("GET", self.path, file=log)
            for p in glob.glob("/proc/[0-9]*/cmdline"):
                try:
                    words = open(p, "rb").read().decode(errors="replace").split("\0")
                except OSError:
                    continue
                if words and words[0].endswith("nix-store"):
                    print(*words, file=log)
        super().do_GET()
    def log_message(self, *_):
        pass
handler = functools.partial(Maker, directory=sys.argv[1])
class Quiet(http.server.ThreadingHTTPServer):
    allow_reuse_address = True
srv = Quiet(("127.0.0.1", 0), handler)
tmp = "/tmp/agos-archive-srv/port.tmp"
with open(tmp, "w") as f:
    f.write(str(srv.server_port))
os.replace(tmp, "/tmp/agos-archive-srv/port")
srv.serve_forever()
PY
    setsid python3 /tmp/agos-archive-srv/srv.py /tmp/agos-archive-srv </dev/null >/dev/null 2>&1 &
    echo $! >/tmp/agos-archive-srv/pid
    for _ in $(seq 50); do [[ -s /tmp/agos-archive-srv/port ]] && break; sleep 0.05; done
    cat /tmp/agos-archive-srv/port') || return 1
  [[ -n $port ]] || return 1

  # 1. Real zip archive recipe needing pkgs.unzip (not in base system).
  drv_json=$(nix eval --json --impure --expr "
    let
      f = builtins.getFlake \"path:$PWD\";
      pkgs = f.inputs.nixpkgs.legacyPackages.x86_64-linux;
      ds = import ./nix/downloads.nix {
        inherit (f.inputs.nixpkgs) lib;
        inherit pkgs;
        entries = {
          apply-zip = {
            version = \"1.0\";
            url = \"http://127.0.0.1:$port/apply-zip.zip\";
            hash = \"$h_zip\";
            program = \"apply-zip\";
            archive = \"zip\";
            bin = \"bin/apply-zip\";
            stripRoot = true;
          };
        };
      };
    in { drv = ds.apply-zip.drvPath; out = ds.apply-zip.outPath; }
  ") || return 1
  base_zip_drv=$(jq -r .drv <<<"$drv_json") || return 1
  base_zip_out=$(jq -r .out <<<"$drv_json") || return 1

  # 2. Recipe depending on an unavailable non-FOD unpack tool (must fail in "realise others" before maker is asked).
  bad_json=$(nix eval --json --impure --expr "
    let
      f = builtins.getFlake \"path:$PWD\";
      pkgs = f.inputs.nixpkgs.legacyPackages.x86_64-linux;
      missingTool = derivation {
        name = \"missing-unpack-tool\";
        system = pkgs.stdenv.hostPlatform.system;
        builder = \"\${pkgs.bash}/bin/sh\";
        args = [ \"-c\" \"exit 1\" ];
      };
      broken = derivation {
        name = \"broken-zip-1.0\";
        system = pkgs.stdenv.hostPlatform.system;
        builder = \"\${pkgs.bash}/bin/sh\";
        args = [ \"-c\" \"exit 1\" ];
        tool = missingTool;
      };
    in { drv = broken.drvPath; out = broken.outPath; tool = missingTool.outPath; }
  ") || return 1
  broken_drv=$(jq -r .drv <<<"$bad_json") || return 1
  broken_out=$(jq -r .out <<<"$bad_json") || return 1

  # Copy only the .drv graphs (not realised outputs) into the VM.
  know "$base_zip_drv" "$broken_drv" || return 1

  # Bind-mount agos/packages and agos/downloads on the base system (like compose.sh's maker()).
  archive_binds_mounted=1
  in_vm "set -euo pipefail
    base=\$(readlink /run/current-system/base || readlink /run/current-system)
    mkdir -p /tmp/agos-archive-srv/downloads
    cp -P \"\$base\"/agos/downloads/* /tmp/agos-archive-srv/downloads/
    ln -s '$base_zip_drv' '/tmp/agos-archive-srv/downloads/${base_zip_out##*/}'
    ln -s '$broken_drv' '/tmp/agos-archive-srv/downloads/${broken_out##*/}'
    {
      cat \"\$base/agos/packages\"
      printf 'apply-zip\t%s\tapply-zip\n' '$base_zip_out'
      printf 'broken-zip\t%s\tbroken-zip\n' '$broken_out'
      printf 'no-copy\t/nix/store/%032d-no-copy\t\n' 0
    } | LC_ALL=C sort -t \$'\t' -k 1,1 >/tmp/agos-archive-srv/packages
    sudo mount --bind /tmp/agos-archive-srv/packages \"\$(realpath \"\$base/agos/packages\")\"
    sudo mount --bind /tmp/agos-archive-srv/downloads \"\$(realpath \"\$base/agos/downloads\")\"" || return 1

  local before
  before=$(in_vm readlink /run/current-system) || return 1

  # (a) Missing normal cache copy fails in "realise others" before maker is ever contacted.
  ! packages '["hello", "git", "no-copy", "apply-zip"]' >"$state/err" 2>&1 || { cat "$state/err"; return 1; }
  cat "$state/err"
  grep -E 'could not download .*-no-copy, nothing changed' "$state/err" || return 1
  ! grep -E 'could not download .*-apply-zip' "$state/err" || return 1
  in_vm '[[ ! -e /tmp/agos-archive-srv/asked ]]' || return 1
  [[ $(in_vm readlink /run/current-system) == "$before" ]] || return 1

  # (b) Archive recipe with a missing non-FOD unpack tool fails in "realise others" before maker is contacted.
  ! packages '["hello", "git", "broken-zip"]' >"$state/err" 2>&1 || { cat "$state/err"; return 1; }
  cat "$state/err"
  grep -E 'could not download .*-missing-unpack-tool, nothing changed' "$state/err" || return 1
  in_vm '[[ ! -e /tmp/agos-archive-srv/asked ]]' || return 1
  [[ $(in_vm readlink /run/current-system) == "$before" ]] || return 1

  # (c) Real zip archive recipe runs "realise own" with --option substitute false and installs cleanly.
  packages '["hello", "git", "apply-zip"]' || return 1
  [[ $(in_vm apply-zip) == ok-apply-zip ]] || return 1
  in_vm 'grep -q "GET /apply-zip.zip" /tmp/agos-archive-srv/asked && grep -q -- "--option substitute false" /tmp/agos-archive-srv/asked' || return 1

  cleanup_archive_fx
}

tests() {
  expect S2.6 "the base system stays <= 1800 MB with no downloads or unzip leaked" base_closure_clean
  expect - "single-file claude-code recipe stays backwards-compatible" single_file_backcompat
  expect - "archive recipes (tar, tar.gz, tar.xz, zip) realise offline and compose into tools/bin" archive_recipes_and_compose
  expect - "agos apply fetches archive tool outputs before offline own realise" apply_archive_with_non_base_tool
  expect - "opencode configured via home.agents runs unattended with MCP from an empty HOME" opencode_unattended_with_home_agents
  timed "downloads and agents"
}
