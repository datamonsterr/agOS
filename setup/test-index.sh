#!/usr/bin/env bash
# setup/index.sh must build both packages.tsv (unchanged) and files.tsv (bin/NAME, lib/NAME.so*, include/**
# from all cached outputs except doc, man, info, debug, devdoc and dist) in a single evaluation, offline.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
mkdir -p "$dir"/{bin,repo/setup,repo/core,out,eval-jobs/bin}
cp "$here/index.sh" "$dir/repo/setup/index.sh"
chmod +x "$dir/repo/setup/index.sh"
echo "0123456789abcdef0123456789abcdef01234567" >"$dir/repo/core/UPSTREAM"
printf '{"nodes":{"nixpkgs":{"original":{"ref":"nixos-26.11"}}}}\n' >"$dir/repo/flake.lock"

# Keep the real minimum-count guard intact; lower it only in our temp copy for the tiny fixture.
if ! grep -q '((found > 60000))' "$here/index.sh"; then
  echo "FAIL setup/index.sh lost its found > 60000 guard"
  exit 1
fi
sed -i '/found/s/60000/3/g' "$dir/repo/setup/index.sh"

# Valid 32-char Nix base32 hashes for fixture store paths.
h_ossl_bin=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
h_ossl_doc=dddddddddddddddddddddddddddddddd
h_ossl_man=eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee
h_ossl_info=ffffffffffffffffffffffffffffffff
h_ossl_debug=gggggggggggggggggggggggggggggggg
h_ossl_devdoc=hhhhhhhhhhhhhhhhhhhhhhhhhhhhhhhh
h_ossl_dist=iiiiiiiiiiiiiiiiiiiiiiiiiiiiiiii
h_mtr=jjjjjjjjjjjjjjjjjjjjjjjjjjjjjjjj
h_psql=kkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkk
h_extra=llllllllllllllllllllllllllllllll
h_uncached=mmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmm

export TEST_DIR=$dir

cat >"$dir/bin/nix" <<'NIX'
#!/usr/bin/env bash
set -euo pipefail
case "$1 $2" in
  "flake prefetch") printf '{"storePath":"/nix/store/00000000000000000000000000000000-source"}\n' ;;
  "build --no-link") printf '%s\n' "$TEST_DIR/eval-jobs" ;;
  *) echo "unexpected nix call: $*" >&2; exit 2 ;;
esac
NIX
chmod +x "$dir/bin/nix"

if ! command -v xz >/dev/null 2>&1; then
  cat >"$dir/bin/xz" <<'XZ'
#!/usr/bin/env bash
exec python3 -c 'import lzma, sys; sys.stdout.buffer.write(lzma.decompress(sys.stdin.buffer.read()))'
XZ
  chmod +x "$dir/bin/xz"
fi

cat >"$dir/eval-jobs/bin/nix-eval-jobs" <<'EVAL'
#!/usr/bin/env bash
set -euo pipefail
echo eval >>"$TEST_DIR/eval-calls"
python3 - <<'PY'
import json
pkgs = [
    {
        "attr": "openssl",
        "error": None,
        "outputs": {
            "out": "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-openssl-3.6.0",
            "bin": "/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-openssl-3.6.0-bin",
            "dev": "/nix/store/cccccccccccccccccccccccccccccccc-openssl-3.6.0-dev",
            "doc": "/nix/store/dddddddddddddddddddddddddddddddd-openssl-3.6.0-doc",
            "man": "/nix/store/eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee-openssl-3.6.0-man",
            "info": "/nix/store/ffffffffffffffffffffffffffffffff-openssl-3.6.0-info",
            "debug": "/nix/store/gggggggggggggggggggggggggggggggg-openssl-3.6.0-debug",
            "devdoc": "/nix/store/hhhhhhhhhhhhhhhhhhhhhhhhhhhhhhhh-openssl-3.6.0-devdoc",
            "dist": "/nix/store/iiiiiiiiiiiiiiiiiiiiiiiiiiiiiiii-openssl-3.6.0-dist",
        },
        "meta": {"outputsToInstall": ["bin", "man"], "mainProgram": "openssl"},
    },
    {
        "attr": "mtr",
        "error": None,
        "outputs": {"out": "/nix/store/jjjjjjjjjjjjjjjjjjjjjjjjjjjjjjjj-mtr-0.96"},
        "meta": {"outputsToInstall": ["out"], "mainProgram": "mtr"},
    },
    {
        "attr": "postgresql",
        "error": None,
        "outputs": {"out": "/nix/store/kkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkk-postgresql-17.0"},
        "meta": {"outputsToInstall": ["out"], "mainProgram": "psql"},
    },
    {
        "attr": "extra-cached",
        "error": None,
        "outputs": {"out": "/nix/store/llllllllllllllllllllllllllllllll-extra-cached-1.0"},
        "meta": {"outputsToInstall": ["out"]},
    },
    {
        "attr": "uncached",
        "error": None,
        "outputs": {"out": "/nix/store/mmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmm-uncached-1.0"},
        "meta": {"outputsToInstall": ["out"]},
    },
    {
        "attr": "broken",
        "error": "evaluation failed",
    },
]
for p in pkgs:
    print(json.dumps(p))
PY
EVAL
chmod +x "$dir/eval-jobs/bin/nix-eval-jobs"

python3 - "$dir" <<'PY'
import json, lzma, os, subprocess, sys

d = sys.argv[1]
cached_paths = [
    "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-openssl-3.6.0",
    "/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-openssl-3.6.0-bin",
    "/nix/store/cccccccccccccccccccccccccccccccc-openssl-3.6.0-dev",
    "/nix/store/dddddddddddddddddddddddddddddddd-openssl-3.6.0-doc",
    "/nix/store/eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee-openssl-3.6.0-man",
    "/nix/store/ffffffffffffffffffffffffffffffff-openssl-3.6.0-info",
    "/nix/store/gggggggggggggggggggggggggggggggg-openssl-3.6.0-debug",
    "/nix/store/hhhhhhhhhhhhhhhhhhhhhhhhhhhhhhhh-openssl-3.6.0-devdoc",
    "/nix/store/iiiiiiiiiiiiiiiiiiiiiiiiiiiiiiii-openssl-3.6.0-dist",
    "/nix/store/jjjjjjjjjjjjjjjjjjjjjjjjjjjjjjjj-mtr-0.96",
    "/nix/store/kkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkk-postgresql-17.0",
]
with open(os.path.join(d, "store-paths.xz"), "wb") as f:
    f.write(lzma.compress(("\n".join(cached_paths) + "\n").encode()))

def reg():
    return {"type": "regular", "size": 10}

def sym(target):
    return {"type": "symlink", "target": target}

def folder(entries):
    return {"type": "directory", "entries": entries}

ls_dir = os.path.join(d, "ls")
os.makedirs(ls_dir, exist_ok=True)
ls_map = {
    "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa": folder({
        "lib": folder({
            "libssl.so.3": sym("libssl.so.3.6.0"),
            "libcrypto.so.3": reg(),
            "engines-3": folder({"padlock.so": reg()}),
            "pkgconfig": folder({"libssl.pc": reg()}),
        }),
    }),
    "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb": folder({
        "bin": folder({
            "openssl": reg(),
            "sub": folder({"nested": reg()}),
        }),
    }),
    "cccccccccccccccccccccccccccccccc": folder({
        "include": folder({
            "openssl": folder({
                "ssl.h": reg(),
                "evp.h": sym("evp_real.h"),
            }),
            "top.h": reg(),
        }),
        "lib": folder({"pkgconfig": folder({"openssl.pc": reg()})}),
    }),
    "dddddddddddddddddddddddddddddddd": folder({"bin": folder({"from-doc": reg()}), "include": folder({"from-doc.h": reg()})}),
    "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee": folder({"bin": folder({"from-man": reg()}), "lib": folder({"libfromman.so.1": reg()})}),
    "ffffffffffffffffffffffffffffffff": folder({"bin": folder({"from-info": reg()})}),
    "gggggggggggggggggggggggggggggggg": folder({"lib": folder({"libfromdebug.so.1": reg()})}),
    "hhhhhhhhhhhhhhhhhhhhhhhhhhhhhhhh": folder({"include": folder({"from-devdoc.h": reg()})}),
    "iiiiiiiiiiiiiiiiiiiiiiiiiiiiiiii": folder({"bin": folder({"from-dist": reg()})}),
    "jjjjjjjjjjjjjjjjjjjjjjjjjjjjjjjj": folder({
        "bin": folder({"mtr": reg()}),
        "lib": folder({"foo.txt": reg()}),
        "share": folder({"doc": folder({"mtr": folder({"README": reg()})})}),
    }),
    "kkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkk": folder({
        "bin": folder({"psql": reg()}),
        "lib": folder({"libpq.so.5": reg(), "libpq.so": sym("libpq.so.5")}),
    }),
    "llllllllllllllllllllllllllllllll": folder({
        "bin": folder({"extra": reg()}),
        "lib": folder({"libextra.so.1": reg()}),
    }),
    "mmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmm": folder({
        "bin": folder({"uncached": reg()}),
    }),
}

for h, root in ls_map.items():
    raw = json.dumps({"version": 1, "root": root}).encode()
    if h == "llllllllllllllllllllllllllllllll":
        # Real cache.nixos.org serves .ls files compressed with zstd.
        comp = subprocess.run(["zstd", "-q", "-c"], input=raw, capture_output=True, check=True).stdout
        with open(os.path.join(ls_dir, h + ".ls"), "wb") as f:
            f.write(comp)
    else:
        with open(os.path.join(ls_dir, h + ".ls"), "wb") as f:
            f.write(raw)
PY

cat >"$dir/bin/curl" <<'CURL'
#!/usr/bin/env python3
import os, re, sys

d = os.environ["TEST_DIR"]
args = sys.argv[1:]
cfg = None
out_path = None
write_out = None
urls = []
i = 0
while i < len(args):
    a = args[i]
    if a in ("--config", "-K"):
        cfg = args[i + 1]
        i += 2
    elif a in ("--output", "-o"):
        out_path = args[i + 1]
        i += 2
    elif a in ("--write-out", "-w"):
        write_out = args[i + 1]
        i += 2
    elif a in ("--retry", "--parallel-max", "--max-time", "--connect-timeout"):
        i += 2
    elif a.startswith("http://") or a.startswith("https://"):
        urls.append(a)
        i += 1
    else:
        i += 1

def handle_one(url, target):
    if "nix-releases.s3.amazonaws.com" in url:
        data = b"<CommonPrefixes><Prefix>nixos/26.11/nixos-26.11.123456.0123456789ab/</Prefix></CommonPrefixes>\n"
        code = 200
    elif url.endswith("/store-paths.xz"):
        with open(os.path.join(d, "store-paths.xz"), "rb") as f:
            data = f.read()
        code = 200
    elif m := re.match(r"https://cache\.nixos\.org/([a-z0-9]{32})\.narinfo$", url):
        h = m.group(1)
        data = b""
        code = 200 if h == "llllllllllllllllllllllllllllllll" else 404
    elif m := re.match(r"https://cache\.nixos\.org/([a-z0-9]{32})\.ls$", url):
        h = m.group(1)
        with open(os.path.join(d, "asked-ls"), "a") as log:
            log.write(h + "\n")
        ls_file = os.path.join(d, "ls", h + ".ls")
        if os.path.exists(ls_file):
            with open(ls_file, "rb") as f:
                data = f.read()
            code = 200
        else:
            data = b""
            code = 404
    else:
        sys.stderr.write(f"unexpected curl url: {url}\n")
        sys.exit(2)

    if target and target != "/dev/null":
        os.makedirs(os.path.dirname(target) or ".", exist_ok=True)
        with open(target, "wb") as f:
            f.write(data)
    elif target is None and data:
        sys.stdout.buffer.write(data)
    if write_out:
        out = write_out.replace("%{http_code}", str(code)).replace("%{url}", url).replace("\\n", "\n")
        sys.stdout.write(out)

if cfg:
    cur_url = None
    cur_out = None
    with open(cfg) as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            if line.startswith("url = "):
                if cur_url:
                    handle_one(cur_url, cur_out)
                cur_url = line.split("=", 1)[1].strip().strip('"')
                cur_out = None
            elif line.startswith("output = "):
                cur_out = line.split("=", 1)[1].strip().strip('"')
    if cur_url:
        handle_one(cur_url, cur_out)
else:
    for u in urls:
        handle_one(u, out_path)
CURL
chmod +x "$dir/bin/curl"

failed=0
export PATH="$dir/bin:$PATH"
if ! "$dir/repo/setup/index.sh" "$dir/out/packages.tsv" "$dir/out/files.tsv" >"$dir/log" 2>&1; then
  echo "FAIL setup/index.sh exited non-zero"
  cat "$dir/log"
  exit 1
fi

eval_calls=$(wc -l <"$dir/eval-calls" 2>/dev/null || echo 0)
if [[ $eval_calls != 1 ]]; then
  echo "FAIL expected 1 nix-eval-jobs call, got $eval_calls"
  failed=1
fi

cat >"$dir/want-packages" <<EOF
extra-cached	/nix/store/${h_extra}-extra-cached-1.0	
mtr	/nix/store/${h_mtr}-mtr-0.96	mtr
openssl	/nix/store/${h_ossl_bin}-openssl-3.6.0-bin /nix/store/${h_ossl_man}-openssl-3.6.0-man	openssl
postgresql	/nix/store/${h_psql}-postgresql-17.0	psql
EOF
if ! diff -u "$dir/want-packages" "$dir/out/packages.tsv"; then
  echo "FAIL packages.tsv changed unexpectedly"
  failed=1
else
  echo "ok   packages.tsv stays unchanged"
fi

if [[ ! -s $dir/out/files.tsv ]]; then
  echo "FAIL setup/index.sh did not write files.tsv"
  exit 1
fi

cat >"$dir/want-files" <<'EOF'
bin/extra	extra-cached
bin/mtr	mtr
bin/openssl	openssl
bin/psql	postgresql
include/openssl/evp.h	openssl
include/openssl/ssl.h	openssl
include/top.h	openssl
lib/libcrypto.so.3	openssl
lib/libextra.so.1	extra-cached
lib/libpq.so	postgresql
lib/libpq.so.5	postgresql
lib/libssl.so.3	openssl
EOF
if ! diff -u "$dir/want-files" "$dir/out/files.tsv"; then
  echo "FAIL files.tsv does not match expected entries"
  failed=1
else
  echo "ok   files.tsv keeps bin/NAME, lib/NAME.so* and include/** (including symlinks and zstd .ls)"
fi

if [[ -f $dir/asked-ls ]]; then
  for required in aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa "$h_ossl_bin" cccccccccccccccccccccccccccccccc "$h_mtr" "$h_psql" "$h_extra"; do
    if ! grep -Fxq "$required" "$dir/asked-ls"; then
      echo "FAIL setup/index.sh did not request required .ls: $required"
      failed=1
    fi
  done
  for excluded in "$h_ossl_doc" "$h_ossl_man" "$h_ossl_info" "$h_ossl_debug" "$h_ossl_devdoc" "$h_ossl_dist" "$h_uncached"; do
    if grep -Fxq "$excluded" "$dir/asked-ls"; then
      echo "FAIL setup/index.sh requested excluded or uncached .ls: $excluded"
      failed=1
    fi
  done
  if ((failed == 0)); then
    echo "ok   excluded outputs (doc, man, info, debug, devdoc, dist) and uncached paths were not fetched"
  fi
else
  echo "FAIL no .ls files were fetched"
  failed=1
fi

exit "$failed"
