#!/usr/bin/env bash
set -euo pipefail

fail() { printf 'Update failed: %s\n' "$*" >&2; exit 1; }
fetch() { curl -fsSL --retry 2 --connect-timeout 30 --max-time 300 "$1"; }
usage() {
  echo 'Usage: nix/update.sh [all|source|binary] [--version VERSION] [--dry-run]'
  echo 'Source: sync build.zig.zon version and regenerate deps.nix.'
  echo 'Binary: update all four Nix targets from a stable GitHub release (default: latest).'
}
scope=all
requested=
dry_run=false
while (($#)); do
  case "$1" in
    all|source|binary) scope=$1; shift ;;
    --version) (($# >= 2)) || fail '--version needs a value'; requested=${2#v}; shift 2 ;;
    --dry-run) dry_run=true; shift ;;
    -h|--help) usage; exit 0 ;;
    *) fail "Unknown argument: $1" ;;
  esac
done
[[ -z "$requested" || "$requested" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail 'Invalid stable version'
[[ "$scope" != source || -z "$requested" ]] || fail '--version only applies to binary releases'
root=$(git rev-parse --show-toplevel)
cd "$root"
[[ -f nix/patches/zon2nix-raw-git-checkout.patch ]] || fail 'Run inside the Vela repository'

# Stage on the same filesystem; failed downloads never truncate live files.
update_tmp=$(mktemp -d "$root/nix/.update.XXXXXXXX")
trap 'rm -rf -- "$update_tmp"' EXIT
mkdir -p "$update_tmp"/{old,new}/nix
files=(build.zig.zon)
[[ "$scope" == binary ]] || files+=(nix/package.nix deps.nix)
[[ "$scope" == source ]] || files+=(nix/binary.nix)
for file in "${files[@]}"; do
  cp -p "$file" "$update_tmp/old/$file"
  cp -p "$file" "$update_tmp/new/$file"
done
set_version() {
  local file=$1 version=$2
  [[ $(grep -c '^  version = "[^"]*";$' "$file") == 1 ]] || fail "Ambiguous version in $file"
  sed -i -E "s/^(  version = )\"[^\"]*\";/\1\"$version\";/" "$file"
}
if [[ "$scope" != binary ]]; then
  version=$(sed -nE 's/^    \.version = "([^"]+)",$/\1/p' "$update_tmp/old/build.zig.zon")
  [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+([+-][a-zA-Z0-9.+-]+)?$ ]] || fail 'Cannot read source version'
  set_version "$update_tmp/new/nix/package.nix" "$version"
  generator=$(nix build .#dependency-generator --no-link --print-out-paths --no-update-lock-file)
  "$generator/bin/zon2nix" "$root/build.zig.zon" > "$update_tmp/new/deps.nix"
  [[ -s "$update_tmp/new/deps.nix" ]] || fail 'Dependency generator returned empty output'
fi
if [[ "$scope" != source ]]; then
  endpoint=latest
  [[ -z "$requested" ]] || endpoint="tags/v$requested"
  fetch "https://api.github.com/repos/HumXC/vela-launcher/releases/$endpoint" > "$update_tmp/release.json"
  tag=$(jq -er 'select(.draft == false and .prerelease == false) | .tag_name' "$update_tmp/release.json")
  [[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail 'Expected a stable release tag'
  [[ -z "$requested" || "$tag" == "v$requested" ]] || fail 'Release tag does not match requested version'
  systems=(x86_64-linux aarch64-linux x86_64-darwin aarch64-darwin)
  archives=(linux-x86_64 linux-aarch64 macos-x86_64 macos-aarch64)
  # Check completeness before downloading any archive.
  for archive in "${archives[@]}"; do
    name="vela-$tag-$archive.tar.gz"
    jq -e --arg name "$name" '[.assets[].name] | index($name) != null and index($name + ".sha256") != null' \
      "$update_tmp/release.json" > /dev/null || fail "Release is incomplete: $name"
  done
  for index in "${!systems[@]}"; do
    system=${systems[$index]}
    name="vela-$tag-${archives[$index]}.tar.gz"
    url="https://github.com/HumXC/vela-launcher/releases/download/$tag/$name"
    checksum=$(fetch "$url.sha256" | tr -d '\r')
    read -r expected filename extra <<< "$checksum"
    [[ "$expected" =~ ^[0-9a-fA-F]{64}$ && "${filename#\*}" == "$name" && -z "$extra" && "$checksum" != *$'\n'* ]] \
      || fail "Invalid checksum file for $name"
    printf 'Verifying %s...\n' "$name" >&2
    hash=$(nix store prefetch-file --json --hash-type sha256 "$url" | jq -er .hash)
    actual=$(nix hash convert --hash-algo sha256 --to base16 "$hash")
    [[ "$actual" == "${expected,,}" ]] || fail "Published checksum does not match downloaded $name"
    awk -v platform_id="$system" -v hash="$hash" '
      $0 == "    " platform_id " = {" { inside = 1 }
      inside && /hash = "/ { sub(/hash = "[^"]*"/, "hash = \"" hash "\""); count++ }
      /^    };$/ { inside = 0 }
      { print }
      END { if (count != 1) exit 1 }
    ' "$update_tmp/new/nix/binary.nix" > "$update_tmp/binary.next" || fail "Ambiguous hash for $system"
    cat "$update_tmp/binary.next" > "$update_tmp/new/nix/binary.nix"
  done
  set_version "$update_tmp/new/nix/binary.nix" "${tag#v}"
fi
changed=()
for file in "${files[@]}"; do
  [[ "$file" != *.nix ]] || nix-instantiate --parse "$update_tmp/new/$file" > /dev/null
  cmp -s "$file" "$update_tmp/old/$file" || fail "File changed during update: $file"
  if ! cmp -s "$file" "$update_tmp/new/$file"; then
    changed+=("$file")
    diff -u --label "$file" --label "$file" "$file" "$update_tmp/new/$file" || [[ $? == 1 ]]
  fi
done
if "$dry_run"; then
  echo 'Dry run; no files changed.'
else
  for file in "${changed[@]}"; do
    mv -- "$update_tmp/new/$file" "$file"
    printf 'Updated: %s\n' "$file"
  done
  ((${#changed[@]})) || echo 'Already up to date.'
fi
