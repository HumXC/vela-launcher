#!/usr/bin/env bash
# Offline integration tests: bash nix/test_update.sh (requires the updater's tools).
set -euo pipefail
repo=$(git rev-parse --show-toplevel)
export REAL_NIX
REAL_NIX=$(command -v nix)
test_tmp=$(mktemp -d)
trap 'rm -rf -- "$test_tmp"' EXIT
mkdir -p "$test_tmp"/{repo/nix/patches,bin,generator/bin}
cp "$repo/nix/binary.nix" "$test_tmp/original.nix"
cp "$repo/nix/update.sh" "$test_tmp/update.sh"
cd "$test_tmp/repo"
git init -q
printf '    .version = "0.2.0",\n' > build.zig.zon
touch nix/patches/zon2nix-raw-git-checkout.patch
printf '{ version = "old"; }\n' > deps.nix
printf '{\n  version = "0.1.0";\n}\n' > nix/package.nix
export FIXTURE_ROOT=$test_tmp
export PATH="$test_tmp/bin:$PATH"
cat > "$test_tmp/bin/curl" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
url=${!#}
[[ "$TEST_MODE" != download-failure ]] || exit 22
if [[ "$url" == *api.github.com* ]]; then
  for target in linux-x86_64 linux-aarch64 macos-x86_64 macos-aarch64; do
    printf '%s\n' "vela-v1.2.3-$target.tar.gz" "vela-v1.2.3-$target.tar.gz.sha256"
  done | jq -Rn --arg mode "$TEST_MODE" '[inputs | {name: .}] | if $mode == "missing" then .[:-1] else . end | {tag_name:"v1.2.3", draft:false, prerelease:false, assets:.}'
else
  name=${url##*/}
  name=${name%.sha256}
  digest=$(printf '%s' "$name" | sha256sum)
  printf '%s  %s\r\n' "${digest%% *}" "$name"
fi
MOCK
cat > "$test_tmp/bin/nix" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
if [[ "$1" == build ]]; then
  echo "$FIXTURE_ROOT/generator"
elif [[ "$1" == store ]]; then
  url=${!#}
  name=${url##*/}
  digest=$(printf '%s' "$name" | sha256sum)
  [[ "$TEST_MODE" != mismatch ]] || digest=$(printf 'bad' | sha256sum)
  hash=$("$REAL_NIX" hash convert --hash-algo sha256 --to sri "${digest%% *}")
  [[ "$TEST_MODE" != drift ]] || echo '# user edit' >> nix/binary.nix
  jq -n --arg hash "$hash" '{hash:$hash}'
else
  exec "$REAL_NIX" "$@"
fi
MOCK
cat > "$test_tmp/generator/bin/zon2nix" <<'MOCK'
#!/usr/bin/env bash
printf '{ regenerated = true; }\n'
MOCK
chmod +x "$test_tmp/bin/"* "$test_tmp/generator/bin/zon2nix"
export TEST_MODE=ok
cp "$test_tmp/original.nix" nix/binary.nix
bash "$test_tmp/update.sh" binary --dry-run > "$test_tmp/output"
cmp nix/binary.nix "$test_tmp/original.nix"
echo 'PASS: dry-run preserves files'
bash "$test_tmp/update.sh" binary --version v1.2.3 > "$test_tmp/output"
grep -q 'version = "1.2.3"' nix/binary.nix
for target in linux-x86_64 linux-aarch64 macos-x86_64 macos-aarch64; do
  digest=$(printf '%s' "vela-v1.2.3-$target.tar.gz" | sha256sum)
  hash=$("$REAL_NIX" hash convert --hash-algo sha256 --to sri "${digest%% *}")
  grep -Fq "$hash" nix/binary.nix
done
echo 'PASS: version and all four hashes updated'
for TEST_MODE in mismatch missing download-failure; do
  cp "$test_tmp/original.nix" nix/binary.nix
  if bash "$test_tmp/update.sh" binary > "$test_tmp/output" 2>&1; then
    echo "FAIL: $TEST_MODE accepted" >&2; exit 1
  fi
  cmp nix/binary.nix "$test_tmp/original.nix"
  echo "PASS: $TEST_MODE leaves files untouched"
done
TEST_MODE=drift
if bash "$test_tmp/update.sh" binary > "$test_tmp/output" 2>&1; then
  echo 'FAIL: concurrent edit overwritten' >&2; exit 1
fi
grep -q '# user edit' nix/binary.nix
grep -q 'File changed during update' "$test_tmp/output"
echo 'PASS: concurrent edit protected'
TEST_MODE=ok
bash "$test_tmp/update.sh" source > "$test_tmp/output"
grep -q 'version = "0.2.0"' nix/package.nix
grep -q 'regenerated = true' deps.nix
echo 'PASS: source version and dependencies updated'
if bash "$test_tmp/update.sh" binary --version ../latest > "$test_tmp/output" 2>&1; then
  echo 'FAIL: invalid version accepted' >&2; exit 1
fi
echo 'PASS: invalid version rejected'
