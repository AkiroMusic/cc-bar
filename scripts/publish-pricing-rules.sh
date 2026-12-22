#!/bin/bash
#
# publish-pricing-rules.sh — 本地签名并发布价格规则，等价于 pricing-rules workflow。
#
# GitHub 的 macOS runner 容量不足时，用本机完成同一套流程：校验 revision →
# EdDSA 签名 → 验签 → 上传到固定 tag `pricing-rules` 的 prerelease。
# 与 CI 的唯一差别是私钥来源：CI 从 secret 读，本机默认从登录钥匙串
# （generate_keys 账号 cc-bar）导出，经临时文件交给 sign_update，
# 脚本退出即删、全程不打印私钥。
#
# 用法:
#   scripts/publish-pricing-rules.sh                # 发布 Resources/pricing-rules.json
#   scripts/publish-pricing-rules.sh path/to/rules.json
#   SPARKLE_PRIVATE_ED_KEY="私钥" scripts/publish-pricing-rules.sh
#                               # 与 CI 相同地从环境变量取私钥（不经钥匙串）
#
# 依赖: gh（已登录）、xcrun swiftc；sign_update / generate_keys 取自 SPM artifact，
#       缺失时脚本先跑一次 xcodebuild -resolvePackageDependencies。
set -euo pipefail

cd "$(dirname "$0")/.."

RULES_TAG="pricing-rules"
RULES_PATH="${1:-Resources/pricing-rules.json}"
[[ -f "$RULES_PATH" ]] || { echo "规则文件不存在: $RULES_PATH" >&2; exit 1; }

# 公钥以 App 内嵌的构建配置为准（与 release workflow 的最终校验是同一把）。
PUB="${SPARKLE_PUBLIC_ED_KEY:-$(sed -n 's/.*SPARKLE_PUBLIC_ED_KEY = "\([^"]*\)".*/\1/p' \
    ccbar.xcodeproj/project.pbxproj | head -1)}"
[[ -n "$PUB" ]] || { echo "取不到 SPARKLE_PUBLIC_ED_KEY（工程配置或环境变量）" >&2; exit 1; }

mkdir -p build dist
xcrun swiftc -parse-as-library Core/Pricing/PricingRules.swift scripts/pricing-rules-tool.swift \
    -o build/pricing-rules-tool
revision=$(build/pricing-rules-tool "$RULES_PATH")
echo "本地规则 revision=$revision"

# 与 CI 相同的护栏：内容相同跳过；revision 不比已发布的大就拒绝，提示加 revision。
published_revision=0
rm -rf build/published
if gh release download "$RULES_TAG" --pattern pricing-rules.json --dir build/published 2>/dev/null; then
    if cmp -s "$RULES_PATH" build/published/pricing-rules.json; then
        echo "已发布的规则文件与本次相同，跳过上传。"
        exit 0
    fi
    if published_revision=$(build/pricing-rules-tool build/published/pricing-rules.json); then
        echo "已发布规则 revision=$published_revision"
    else
        echo "已发布的规则文件无法通过校验，本次覆盖它。" >&2
        published_revision=0
    fi
fi
if (( revision <= published_revision )); then
    echo "规则内容有变化，但 revision=$revision 不大于已发布的 $published_revision；App 不会采纳。请把 revision 加 1。" >&2
    exit 1
fi
cp "$RULES_PATH" dist/pricing-rules.json

# sign_update / generate_keys 来自 SPM artifact，与 App 锁定的 Sparkle 版本相同。
sign_update="build/SourcePackages/artifacts/sparkle/Sparkle/bin/sign_update"
if [[ ! -x "$sign_update" ]]; then
    xcodebuild -resolvePackageDependencies -project ccbar.xcodeproj \
        -clonedSourcePackagesDirPath build/SourcePackages > /dev/null
fi
[[ -x "$sign_update" ]] || { echo "找不到 Sparkle sign_update；请检查 SPM artifact。" >&2; exit 1; }

# 私钥只经 stdin 交给 sign_update；临时密钥文件退出即删，任何路径都不打印私钥。
# 密钥用 mktemp -d 的目录里一个尚不存在的路径：generate_keys -x 拒绝覆盖已存在的文件。
umask 077
keydir="$(mktemp -d -t ccbar-ed)"
keyfile="$keydir/key"
trap 'rm -rf "$keydir"' EXIT
if [[ -n "${SPARKLE_PRIVATE_ED_KEY:-}" ]]; then
    signature=$(printf '%s\n' "$SPARKLE_PRIVATE_ED_KEY" \
        | env -u SPARKLE_PRIVATE_ED_KEY "$sign_update" --ed-key-file - --disable-signing-warning -p dist/pricing-rules.json)
else
    generate_keys="build/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_keys"
    [[ -x "$generate_keys" ]] || { echo "找不到 Sparkle generate_keys；请检查 SPM artifact。" >&2; exit 1; }
    "$generate_keys" --account cc-bar -x "$keyfile" > /dev/null
    signature=$(printf '%s\n' "$(cat "$keyfile")" \
        | env -u SPARKLE_PRIVATE_ED_KEY "$sign_update" --ed-key-file - --disable-signing-warning -p dist/pricing-rules.json)
fi
printf '%s\n' "$signature" > dist/pricing-rules.json.sig

# 用 App 内置的同一把公钥验签，避免公私钥配置不匹配。
xcrun swift scripts/verify-update-signature.swift "$PUB" "$signature" dist/pricing-rules.json
echo "签名已通过 App 内置公钥验签。"

# 固定 tag 不以 v 开头，不触发 release.yml；prerelease 不会成为 latest，不影响 appcast。
if ! gh release view "$RULES_TAG" > /dev/null 2>&1; then
    gh release create "$RULES_TAG" --target "$(git rev-parse HEAD)" --prerelease \
        --title "价格规则" \
        --notes "CCBar 自动拉取的价格规则文件，由 pricing-rules workflow 维护，请勿手动修改。"
fi
gh release upload "$RULES_TAG" --clobber dist/pricing-rules.json dist/pricing-rules.json.sig
echo "已发布: $(gh release view "$RULES_TAG" --json url -q .url)"
