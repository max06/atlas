#!/usr/bin/env bash
# atlas — runs the atlas CLI from its container image.
#
# Copy this file into a consumer repository as bin/atlas. It needs docker and
# git, nothing else: helm, helmfile, kustomize, sops and the CLI come with the
# image, in the versions the CLI is tested with.
#
# Image version, first match wins:
#   1. ATLAS_IMAGE                  full image reference, e.g. to test a branch build
#   2. atlas.yaml `spec.engine:`    at the repository root (the engine pin)
#   3. ATLAS_DEFAULT_TAG below
#
# The repository is mounted at its own absolute path and the CLI runs in the
# caller's directory: rendered values embed absolute paths, so host and
# container renders stay identical. The caller's uid owns everything written.
# A named volume (atlas-cache) keeps charts and helmfile states between runs.
#
# Secrets: nothing is decrypted unless --decrypt, --redact or --argocd is
# given. Only then the wrapper passes the SOPS age key, mounted read-only:
#   1. SOPS_AGE_KEY_FILE  the key file
#   2. SOPS_AGE_KEY_CMD   a command that prints the key (e.g. gpg --decrypt of
#                         an encrypted key file). The wrapper runs it on the
#                         host, keeps the output in a private file (in /dev/shm
#                         where it exists) for this one run, and deletes it when
#                         the container exits.
# PGP keys (gpg-agent) are not forwarded into the container.
set -euo pipefail

ATLAS_DEFAULT_TAG="dev"
ATLAS_REPOSITORY="ghcr.io/max06/atlas"

command -v docker >/dev/null || { echo "atlas: docker not found" >&2; exit 127; }

repo="$(git rev-parse --show-toplevel 2>/dev/null)" || {
  echo "atlas: run inside a git repository" >&2
  exit 2
}

image="${ATLAS_IMAGE:-}"
if [ -z "$image" ]; then
  tag=""
  if [ -f "$repo/atlas.yaml" ]; then
    # spec.engine is the only "engine:" key in the file; atlas validates the rest.
    tag="$(sed -n 's/^[[:space:]]\{1,\}engine:[[:space:]]*["'\'']\{0,1\}\([^"'\''[:space:]#]*\).*/\1/p' "$repo/atlas.yaml" | head -n1)"
  fi
  image="$ATLAS_REPOSITORY:${tag:-$ATLAS_DEFAULT_TAG}"
fi

args=(
  --rm --init
  --user "$(id -u):$(id -g)"
  --volume "$repo:$repo"
  --volume "atlas-cache:/cache"
  --workdir "$PWD"
)

# A linked worktree's .git is a file pointing into the main clone: mount the
# common git dir as well, or git inside the container cannot read the history.
common="$(git -C "$repo" rev-parse --path-format=absolute --git-common-dir)"
case "$common" in
  "$repo"/*) ;;
  *) args+=(--volume "$common:$common") ;;
esac

[ -t 0 ] && [ -t 1 ] && args+=(--tty)
[ -t 0 ] || args+=(--interactive)

# Output paths outside the repository (render -o, review diff -o, review
# classify --out, review ci side --result) get their own mount at the same
# path. Without it the CLI writes into the container, and --rm discards the
# result without an error. The wrapper creates the directory first, so it
# belongs to the caller and not to the docker daemon.
mounted=" "
mount_out() { # <path> <dir|file>
  local p="$1"
  [ -n "$p" ] || return 0
  case "$p" in /*) ;; *) p="$PWD/$p" ;; esac
  [ "$2" = file ] && p="$(dirname "$p")"
  mkdir -p "$p"
  p="$(cd "$p" && pwd)"
  case "$p" in "$repo" | "$repo"/*) return 0 ;; esac
  case "$mounted" in *" $p "*) return 0 ;; esac
  mounted+="$p "
  args+=(--volume "$p:$p")
}

decrypt=false
prev=""
for a in "$@"; do
  case "$prev" in
    -o | --out | --output-dir) mount_out "$a" dir ;;
    --result) mount_out "$a" file ;;
  esac
  case "$a" in
    --decrypt | --redact | --argocd) decrypt=true ;;
    --out=* | --output-dir=*) mount_out "${a#*=}" dir ;;
    -o?*) a="${a#-o}" && mount_out "${a#=}" dir ;;
    --result=*) mount_out "${a#*=}" file ;;
  esac
  prev="$a"
done
keyfile=""
if $decrypt; then
  if [ -n "${SOPS_AGE_KEY_FILE:-}" ] && [ -f "$SOPS_AGE_KEY_FILE" ]; then
    args+=(--volume "$SOPS_AGE_KEY_FILE:/run/atlas/age-key:ro" --env SOPS_AGE_KEY_FILE=/run/atlas/age-key)
  elif [ -n "${SOPS_AGE_KEY_CMD:-}" ]; then
    # The plaintext key lives only for this run: in RAM (/dev/shm) where the
    # system has it, mode 600, removed on exit. A failed or empty command
    # stops here: a render with --decrypt must not continue without the key.
    shm=/dev/shm
    [ -d "$shm" ] && [ -w "$shm" ] || shm="${TMPDIR:-/tmp}"
    keyfile="$(umask 077 && mktemp "$shm/atlas-age-key.XXXXXX")"
    trap 'rm -f "$keyfile"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    if ! sh -c "$SOPS_AGE_KEY_CMD" >"$keyfile" || ! [ -s "$keyfile" ]; then
      echo "atlas: SOPS_AGE_KEY_CMD failed or printed no key" >&2
      exit 1
    fi
    args+=(--volume "$keyfile:/run/atlas/age-key:ro" --env SOPS_AGE_KEY_FILE=/run/atlas/age-key)
  else
    echo "atlas: --decrypt needs SOPS_AGE_KEY_FILE or SOPS_AGE_KEY_CMD (age key); PGP keys are not forwarded into the container" >&2
  fi
fi

# Pull explicitly when the image is not local: a branch that pins an image
# without a build for this machine's architecture (an older tag, before the
# multi-arch images) fails here with "no matching manifest". Say what to do
# instead of letting helmfile crash under emulation.
if ! docker image inspect "$image" >/dev/null 2>&1; then
  if ! pull_output="$(docker pull -q "$image" 2>&1)"; then
    echo "$pull_output" >&2
    if grep -qi 'no matching manifest' <<<"$pull_output"; then
      echo "atlas: the image $image has no build for this machine ($(uname -m)). Your branch pins an older atlas image; merge or rebase onto the default branch to get the current pin, or set ATLAS_IMAGE." >&2
    fi
    exit 125
  fi
fi

# With a key from SOPS_AGE_KEY_CMD the wrapper stays alive to remove the key
# file after the run; otherwise docker replaces it.
if [ -z "$keyfile" ]; then
  exec docker run "${args[@]}" "$image" "$@"
fi
rc=0
docker run "${args[@]}" "$image" "$@" || rc=$?
exit "$rc"
