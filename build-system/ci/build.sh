#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."

# Use the same declared number for local/CI builds; never derive it from workflow runs or commits.
build_number="$(python3 build-system/ci/versioning.py)"

# Reference packages use the Xcode 27 toolchain declared in versions.json.
export DEVELOPER_DIR="${DEVELOPER_DIR:-$(xcode-select -p)}"
xcode_details="$(xcodebuild -version)"
xcode_number="$(printf '%s\n' "$xcode_details" | sed -n 's/^Xcode //p')"
xcode_build="$(printf '%s\n' "$xcode_details" | sed -n 's/^Build version //p')"
if [[ "$xcode_number" != 27.* ]]; then
  echo 'This workflow requires the xcode-27 runner with Xcode 27.' >&2
  exit 1
fi
xcode_selector="$xcode_number"
[[ "$xcode_number" == *.*.* ]] || xcode_selector="$xcode_number.0"
xcode_selector="$xcode_selector.$xcode_build"

mkdir -p build-input/ci build/artifacts
read -r bazel_version bazel_sha < <(python3 - <<'PY'
import json
version, checksum = json.load(open('versions.json'))['bazel'].split(':')
print(version, checksum)
PY
)
bazel_path="$PWD/build-input/bazel-$bazel_version-darwin-arm64"
if [[ ! -f "$bazel_path" ]]; then
  curl --fail --location --retry 3 "https://github.com/bazelbuild/bazel/releases/download/$bazel_version/bazel-$bazel_version-darwin-arm64" -o "$bazel_path"
fi
printf '%s  %s\n' "$bazel_sha" "$bazel_path" | shasum -a 256 --check --status
chmod +x "$bazel_path"

python3 build-system/ci/prepare.py --config build-input/ci/configuration.json \
  --output build-input/configuration-repository --bazel "$bazel_path"

git -C build-system/bazel-rules/rules_apple apply --check ../../patches/rules_apple-local.patch
git -C build-system/bazel-rules/rules_apple apply ../../patches/rules_apple-local.patch

# Limit parallel compilation for the standard 7 GB arm64 runner; keep cached build configuration
# and all six extensions. No simulator or personal signing identity is needed.
"$bazel_path" --nohome_rc --host_jvm_args=-Xmx1536m build //Telegram:Reza \
  --ios_signing_cert_name=- --xcode_version="$xcode_selector" \
  --action_env="XCODE_VERSION_OVERRIDE=$DEVELOPER_DIR" \
  --define="buildNumber=$build_number" -c opt --ios_multi_cpus=arm64 \
  --watchos_cpus=armv7k,arm64_32 --apple_generate_dsym --output_groups=+dsyms \
  --features=swift.use_global_module_cache --features=swift.opt_uses_wmo \
  --features=swift.opt_uses_osize --@rules_rust//rust/settings:lto=fat \
  --features=dead_strip --objc_enable_binary_stripping --remote_cache_async \
  --jobs=2 --local_resources=memory=4096 --local_resources=cpu=2 \
  --@build_bazel_rules_swift//swift:copt=-num-threads --@build_bazel_rules_swift//swift:copt=2 \
  --disk_cache="$PWD/build-input/ci-cache" \
  --//Telegram:disableExtensions=false --//Reza/RGAppGroupIdentifier:sandboxOnly=false \
  --//Reza/RGSimpleSettings:mediaLoadingExperimentDefault=true

# mycode ci-cache 未压缩上限 25GiB，构建后保存前裁剪：
# actions/cache 存时 zstd 压缩，GitHub 每仓库 10GB 配额占的是压缩后大小。
# 实测未压缩 28.11GiB 压缩后 9.14GB（约三成），单份再涨过 10GB 会被整份
# 淘汰、下次冷构建。裁到 25GiB 未压缩预计压缩后约 8.1GB，留有余量。
# 不用 --experimental_disk_cache_gc_max_size：它要 server 空闲 5 分钟才跑，
# CI 构建完立刻关 server，触发不了。改在关 server 后按最久未用优先删：
# Bazel 命中缓存会刷新条目访问时间，本次构建用到的排在最后，删的只是
# 长期没命中的旧条目，缺失部分下次重编，不影响本次产物
# （bazel-bin 输出不在 ci-cache 里）。
"$bazel_path" --nohome_rc shutdown || true
python3 - <<'PYEOF'
import os
root = os.path.join(os.getcwd(), 'build-input', 'ci-cache')
limit = 25 * 1024 ** 3
files = []
total = 0
for dirpath, _dirnames, filenames in os.walk(root):
    for name in filenames:
        path = os.path.join(dirpath, name)
        try:
            stat = os.stat(path)
        except OSError:
            continue
        # mycode 最近使用时间取 atime 与 mtime 较大者，相同再按 mtime 旧的先删
        files.append((max(stat.st_atime, stat.st_mtime), stat.st_mtime, stat.st_size, path))
        total += stat.st_size
print(f'mycode ci-cache 裁剪前 {total / 1024 ** 3:.2f} GiB（未压缩）')
if total > limit:
    files.sort()
    removed = 0
    for _used, _mtime, size, path in files:
        if total <= limit:
            break
        try:
            os.remove(path)
            total -= size
            removed += 1
        except OSError:
            pass
    print(f'mycode ci-cache 裁剪后 {total / 1024 ** 3:.2f} GiB（未压缩，删 {removed} 个最久未用条目）')
PYEOF

python3 build-system/ci/package.py --ipa bazel-bin/Telegram/Reza.ipa \
  --symbols bazel-bin/Telegram --output build/artifacts --build-number "$build_number"
