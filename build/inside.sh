#!/bin/sh
# Runs inside an aarch64 alpine:${ALPINE_VERSION} container.
# Bootstraps the official Alpine miniroot tarball, installs the package set,
# builds and signs the matching AOT apk repository, pins AOT packages in
# /etc/apk/world, strips caches/dynamic mountpoints, and emits a clean rootfs
# tarball.
set -eu

: "${ALPINE_BRANCH:?}"
: "${ALPINE_VERSION:?}"
: "${ARCH:?}"
: "${OUT_NAME:?}"
: "${OUT_NAME_ZSTD:?}"
: "${AOT_SNAPSHOT_TAG:?}"
AOT_REPO_BASE_URL="${AOT_REPO_BASE_URL:-https://repo.vishapp.dev/alpine-aot}"

TARGET=/tmp/rootfs
WORK=/tmp/work
REPO_OUT="/out/aot-repo/${ARCH}"
mkdir -p "$TARGET" "$WORK" "$REPO_OUT"

apk add --no-cache curl tar zstd abuild python3 >/dev/null

MIRROR="https://dl-cdn.alpinelinux.org/alpine"
MIN_TARBALL="alpine-minirootfs-${ALPINE_VERSION}-${ARCH}.tar.gz"
MIN_URL="$MIRROR/$ALPINE_BRANCH/releases/$ARCH/$MIN_TARBALL"

echo ">> Fetching $MIN_URL"
curl -fsSL -o "$WORK/$MIN_TARBALL" "$MIN_URL"

echo ">> Extracting miniroot"
tar -xzf "$WORK/$MIN_TARBALL" -C "$TARGET"

# Configure repos for the target itself (so consumers can apk add later).
mkdir -p "$TARGET/etc/apk" "$TARGET/etc/apk/keys"
cat > "$TARGET/etc/apk/repositories" <<EOF
$MIRROR/$ALPINE_BRANCH/main
$MIRROR/$ALPINE_BRANCH/community
EOF

# Install the ViSH AOT repository public key.
install -m 0644 /build/vish-aot.rsa.pub "$TARGET/etc/apk/keys/vish-aot.rsa.pub"

# Provide DNS to the chroot during install only.
cp /etc/resolv.conf "$TARGET/etc/resolv.conf"

PACKAGES=$(grep -vE '^[[:space:]]*(#|$)' /build/packages.txt | tr '\n' ' ')

echo ">> Installing packages:"
echo "   $PACKAGES"
chroot "$TARGET" /sbin/apk update
# shellcheck disable=SC2086
chroot "$TARGET" /sbin/apk add --no-cache $PACKAGES
# The miniroot pins the base packages (musl, ca-certificates-bundle, ...) at
# the point release; pull in the branch's security fixes as well.
chroot "$TARGET" /sbin/apk upgrade --no-cache

# Refresh apk index cache inside $TARGET so we can resolve same-origin -dev and
# companion packages for the AOT repository.
chroot "$TARGET" /sbin/apk update

echo ">> Resolving AOT packages and companion -dev packages"
python3 - "$TARGET" /build/aot-patterns.txt "$WORK/aot-pkgs.txt" "$WORK/repo-pkgs.txt" <<'PY'
import fnmatch, glob, os, sys, tarfile

target, patterns_path, aot_out, repo_out = sys.argv[1:5]

patterns = []
with open(patterns_path, encoding="utf-8") as f:
    for line in f:
        s = line.strip()
        if s and not s.startswith("#"):
            patterns.append(s)

installed_db = os.path.join(target, "lib/apk/db/installed")
file_to_pkg = {}
pkg_ver = {}
pkg_origin = {}
with open(installed_db, encoding="utf-8", errors="replace") as f:
    for stanza in f.read().split("\n\n"):
        pkg = ver = origin = curdir = None
        for line in stanza.splitlines():
            if line.startswith("P:"):
                pkg = line[2:]
            elif line.startswith("V:"):
                ver = line[2:]
            elif line.startswith("o:"):
                origin = line[2:]
            elif line.startswith("F:"):
                curdir = line[2:]
            elif line.startswith("R:") and pkg is not None:
                fname = line[2:]
                rel = f"{curdir}/{fname}" if curdir else fname
                file_to_pkg[rel] = pkg
        if pkg:
            pkg_ver[pkg] = ver
            pkg_origin[pkg] = origin or pkg

matched_patterns = {p: False for p in patterns}
aot_pkgs = {}
aot_origins = set()

for rel, pkg in file_to_pkg.items():
    hits = [p for p in patterns if fnmatch.fnmatch(rel, p)]
    if not hits:
        continue
    full = os.path.join(target, rel)
    if not os.path.isfile(full) or os.path.islink(full):
        continue
    with open(full, "rb") as ef:
        if ef.read(4) != b"\x7fELF":
            continue
    for p in hits:
        matched_patterns[p] = True
    aot_pkgs[pkg] = pkg_ver[pkg]
    aot_origins.add(pkg_origin[pkg])

missing = [p for p, ok in matched_patterns.items() if not ok]
if missing:
    raise SystemExit(f"ERROR: unmatched AOT ELF patterns in rootfs: {missing}")

# Find same-origin companion packages (runtime + -dev, excluding -doc/-dbg/-static/-pyc/-tests/-lang/-openrc/-krb5/-pam/-fips)
# from cached APKINDEX tarballs so `apk add build-base python3-dev ...` resolves against
# the exact AOT-pinned versions without conflicting with newer upstream revisions.
skip_suffixes = (
    "-doc", "-dbg", "-static", "-pyc", "-tests", "-lang",
    "-zsh-completion", "-bash-completion", "-fish-completion",
    "-openrc", "-krb5", "-pam", "-fips", "-idle",
    "-pycache-pyc0", "-pycache-pyc1", "-pycache-pyc2",
)
repo_pkgs = dict(aot_pkgs)

for idx_path in sorted(glob.glob(os.path.join(target, "var/cache/apk/APKINDEX.*.tar.gz"))):
    with tarfile.open(idx_path, "r:gz") as tf:
        try:
            m = tf.getmember("APKINDEX")
        except KeyError:
            continue
        text = tf.extractfile(m).read().decode("utf-8", errors="replace")
        for stanza in text.split("\n\n"):
            pkg = ver = origin = None
            for line in stanza.splitlines():
                if line.startswith("P:"):
                    pkg = line[2:]
                elif line.startswith("V:"):
                    ver = line[2:]
                elif line.startswith("o:"):
                    origin = line[2:]
            if not pkg or not ver:
                continue
            origin = origin or pkg
            if origin not in aot_origins:
                continue
            if pkg in repo_pkgs:
                continue
            if pkg.endswith(skip_suffixes):
                continue
            repo_pkgs[pkg] = ver

with open(aot_out, "w", encoding="utf-8") as f:
    for pkg in sorted(aot_pkgs):
        f.write(f"{pkg}={aot_pkgs[pkg]}\n")

with open(repo_out, "w", encoding="utf-8") as f:
    for pkg in sorted(repo_pkgs):
        f.write(f"{pkg}={repo_pkgs[pkg]}\n")

print(f">> AOT packages: {len(aot_pkgs)}, total mirrored repo packages (with companions/-dev): {len(repo_pkgs)}")
PY

echo ">> Fetching AOT + companion .apk packages into $REPO_OUT"
mkdir -p "$TARGET/tmp/aot-repo-fetch"
# Fetch by package name (apk v3 fetch rejects `pkg=ver` in some modes and solves
# all arguments together when passed at once; fetching individually avoids
# solver conflicts between optional companion subpackages).
cut -d= -f1 "$WORK/repo-pkgs.txt" | xargs -r -n 1 chroot "$TARGET" /sbin/apk fetch --output /tmp/aot-repo-fetch
mv "$TARGET/tmp/aot-repo-fetch"/*.apk "$REPO_OUT/"
rmdir "$TARGET/tmp/aot-repo-fetch"

# Verify every AOT package's exact installed version was fetched into the repo.
while IFS='=' read -r pkg ver; do
  [ -n "$pkg" ] || continue
  if [ ! -f "$REPO_OUT/${pkg}-${ver}.apk" ]; then
    echo "ERROR: expected AOT package ${pkg}-${ver}.apk missing from $REPO_OUT" >&2
    exit 1
  fi
done < "$WORK/aot-pkgs.txt"

echo ">> Indexing AOT apk repository"
apk index --rewrite-arch "$ARCH" -o "$REPO_OUT/APKINDEX.tar.gz" "$REPO_OUT"/*.apk

if [ -f /run/secrets/vish-aot.rsa ]; then
  echo ">> Signing APKINDEX.tar.gz"
  abuild-sign -k /run/secrets/vish-aot.rsa "$REPO_OUT/APKINDEX.tar.gz"
else
  echo ">> WARNING: /run/secrets/vish-aot.rsa not mounted; APKINDEX.tar.gz left unsigned (local build only)" >&2
fi

# Register the ViSH AOT tagged repository and pin all AOT packages in /etc/apk/world.
# Placed after main/community so mirror previews keep showing the user's Alpine mirror.
ALPINE_SHORT_VER="${ALPINE_BRANCH#v}"
AOT_REPO_URL="${AOT_REPO_BASE_URL}/${ALPINE_SHORT_VER}/${AOT_SNAPSHOT_TAG}"
printf '@vish-aot %s\n' "$AOT_REPO_URL" >> "$TARGET/etc/apk/repositories"

python3 - "$TARGET/etc/apk/world" "$WORK/aot-pkgs.txt" <<'PY'
import re, sys

world_path, aot_path = sys.argv[1:3]
pins = {}
with open(aot_path, encoding="utf-8") as f:
    for line in f:
        s = line.strip()
        if s and "=" in s:
            pkg, ver = s.split("=", 1)
            pins[pkg] = f"{pkg}={ver}@vish-aot"

entries = {}
order = []
with open(world_path, encoding="utf-8") as f:
    for line in f:
        s = line.strip()
        if not s:
            continue
        name = re.split(r"[=<>~@]", s, maxsplit=1)[0]
        if name not in entries:
            order.append(name)
        entries[name] = s

for pkg, spec in sorted(pins.items()):
    if pkg not in entries:
        order.append(pkg)
    entries[pkg] = spec

with open(world_path, "w", encoding="utf-8") as f:
    for name in sorted(set(order)):
        f.write(entries[name] + "\n")
PY

mkdir -p "$TARGET/.vish"
cut -d= -f1 "$WORK/aot-pkgs.txt" | LC_ALL=C sort -u > "$TARGET/.vish/aot-locked-packages"
printf '%s\n' "$AOT_SNAPSHOT_TAG" > "$TARGET/.vish/aot-snapshot"
chmod 0644 "$TARGET/.vish/aot-locked-packages" "$TARGET/.vish/aot-snapshot"

# Ship default DNS so consumers have working resolution out of the box.
cat > "$TARGET/etc/resolv.conf" <<EOF
nameserver 1.1.1.1
nameserver 8.8.8.8
EOF

# Blank the MOTD shipped by the miniroot.
: > "$TARGET/etc/motd"

# Default environment. Every value here is a guarded fallback — whatever the
# spawner passes in wins. Installed twice: /etc/profile.d for login shells
# and /etc/bash for interactive non-login bash (sourced by Alpine's
# /etc/bash/bashrc).
# TERM/HOME are NOT set here: the app injects them via execve envp and login(1)
# preserves TERM / sets HOME from /etc/passwd, so a rootfs fallback would only
# duplicate them. PATH stays because login resets it (see below).
mkdir -p "$TARGET/etc/profile.d" "$TARGET/etc/bash"
for f in "$TARGET/etc/profile.d/10-default-env.sh" "$TARGET/etc/bash/10-default-env.sh"; do
  cat > "$f" <<'EOF'
export SSL_CERT_FILE="${SSL_CERT_FILE:-/etc/ssl/certs/ca-certificates.crt}"
export EDITOR="${EDITOR:-nano}"
export VISUAL="${VISUAL:-$EDITOR}"
# login(1) strips the inherited PATH and /etc/profile resets it to the standard
# six; re-prepend user-local binary directories afterward.
# Unconditional: installers (pip, uv, bun) create these dirs mid-session, and
# a not-yet-existing PATH entry is harmless.
for _d in "$HOME/.bun/bin" "$HOME/.local/bin"; do
  case ":$PATH:" in
    *":$_d:"*) ;;
    *) PATH="$_d:$PATH" ;;
  esac
done
unset _d
export PATH
EOF
  chmod 0644 "$f"
done

# Make bash the login shell for root. The grep makes the build fail loudly if
# upstream ever changes the passwd layout and the sed stops matching.
sed -i 's#^\(root:.*\):/bin/sh$#\1:/bin/bash#' "$TARGET/etc/passwd"
grep -q '^root:.*:/bin/bash$' "$TARGET/etc/passwd"

# Interactive bash defaults: history behavior and a couple of aliases.
# Lives only in /etc/bash so ash never sources the bash-only shopt.
# No grep/ls color aliases on purpose: busybox grep has no --color, and
# busybox ls is compiled with color-by-default.
cat > "$TARGET/etc/bash/20-interactive.sh" <<'EOF'
HISTCONTROL=ignoreboth
HISTSIZE=1000
HISTFILESIZE=2000
shopt -s histappend
# Persist history incrementally instead of waiting for a normal shell exit.
PROMPT_COMMAND="${PROMPT_COMMAND:+$PROMPT_COMMAND$'\n'}history -a"

alias ll='ls -alh'
alias la='ls -A'
EOF
chmod 0644 "$TARGET/etc/bash/20-interactive.sh"

# Enable the colored prompt shipped (disabled) by alpine-baselayout:
# red for root, green for everyone else.
ln -sf color_prompt.sh.disabled "$TARGET/etc/profile.d/color_prompt.sh"

# Defensive cleanup — keep the archive small and reproducible.
rm -rf \
  "$TARGET/var/cache/apk/"* \
  "$TARGET/tmp/"* \
  "$TARGET/root/.ash_history" \
  "$TARGET/root/.bash_history" \
  "$TARGET/root/.wget-hsts" 2>/dev/null || true

# Empty the dynamic mountpoints but keep the directories.
for d in proc sys dev; do
  rm -rf "${TARGET:?}/$d"
  mkdir -p "$TARGET/$d"
done

echo ">> Packing $OUT_NAME and $OUT_NAME_ZSTD"
cd "$TARGET"
TAR_TMP="$WORK/rootfs.tar"
tar --numeric-owner --owner=0 --group=0 -cf "$TAR_TMP" .
gzip -9 -c "$TAR_TMP" > "/out/$OUT_NAME"
zstd -19 --long -T0 -q -o "/out/$OUT_NAME_ZSTD" "$TAR_TMP"
rm -f "$TAR_TMP"

ls -lah "/out/$OUT_NAME" "/out/$OUT_NAME_ZSTD"
ls -lah "$REPO_OUT/APKINDEX.tar.gz"
