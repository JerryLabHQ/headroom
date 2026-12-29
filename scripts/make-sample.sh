#!/bin/zsh
# Makes a pretend home folder on its own disk image, for trying the app without touching real files.
#   scripts/make-sample.sh create    mounts it at /Volumes/HeadroomSample and prints the folder to scan
#   scripts/make-sample.sh remove    unmounts and deletes it
set -euo pipefail
cd "$(dirname "$0")/.."
image="${TMPDIR:-/tmp}/HeadroomSample.sparseimage"
volume="/Volumes/HeadroomSample"

case "${1:-create}" in
create)
  [[ -d "$volume" ]] && { echo "Already there: $volume/home"; exit 0; }
  rm -f "$image"
  hdiutil create -quiet -size 1g -fs APFS -volname HeadroomSample -type SPARSE "$image"
  hdiutil attach -quiet -nobrowse "$image"
  swift build --product HeadroomTests >/dev/null 2>&1
  "$(swift build --show-bin-path 2>/dev/null)/HeadroomTests" --make-sample "$volume/home" 4
  # A stand-in for docker. Each image or volume is a file next to it, and removing one deletes that file.
  mkdir -p "$volume/docker"
  for name in postgres shop pgdata; do mkfile -n 0 "$volume/docker/$name" 2>/dev/null; head -c 20000000 /dev/urandom > "$volume/docker/$name"; done
  cat > "$volume/docker/docker" <<'DOCKER'
#!/bin/sh
here=$(dirname "$0")
case "$*" in
  "system df"*)
    images=""; volumes=""
    [ -f "$here/postgres" ] && images='{"Repository":"postgres","Tag":"16","ID":"sha256:aaa111","Size":"20MB","UniqueSize":"20MB","Containers":"0","CreatedAt":"2025-01-02 10:00:00 +0000 UTC"}'
    [ -f "$here/shop" ] && images="$images${images:+,}"'{"Repository":"shop-website","Tag":"latest","ID":"sha256:bbb222","Size":"20MB","UniqueSize":"20MB","Containers":"0","CreatedAt":"2025-05-02 10:00:00 +0000 UTC"}'
    [ -f "$here/pgdata" ] && volumes='{"Name":"shop_pgdata","Size":"20MB","Links":"0"}'
    echo "{\"Images\":[$images],\"Volumes\":[$volumes],\"BuildCache\":[],\"Containers\":[]}" ;;
  "image inspect"*aaa111) echo 1 ;;
  "image inspect"*) echo 0 ;;
  "image rm -- postgres:16") rm "$here/postgres" ;;
  "image rm -- shop-website:latest") rm "$here/shop" ;;
  "volume rm -- shop_pgdata") rm "$here/pgdata" ;;
  *) echo "unexpected: $*" >&2; exit 1 ;;
esac
DOCKER
  chmod +x "$volume/docker/docker"
  ;;
remove)
  [[ -d "$volume" ]] && hdiutil detach -quiet -force "$volume"
  rm -f "$image"
  ;;
esac
