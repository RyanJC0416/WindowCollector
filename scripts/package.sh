#!/bin/bash
# 构建 WindowCollector.app，并打成 zip 和 dmg，放在 dist/。
#
#   scripts/package.sh                 同时支持 Apple 芯片和 Intel
#   ARCHS=arm64 scripts/package.sh     只构建一种架构，开发时更快
#
# 其他环境变量：
#   VERSION         写入应用的版本号，默认用 Resources/Info.plist 里的
#   SIGN_IDENTITY   钥匙串中代码签名证书的名称，默认使用临时签名。
#                   临时签名每次构建都是新身份，更新后要重新授予辅助功能权限。
set -euo pipefail
cd "$(dirname "$0")/.."

name=WindowCollector
app=dist/$name.app
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

step() { printf '\n\033[1m%s\033[0m\n' "$*"; }

step "编译"
slices=()
for arch in ${ARCHS:-arm64 x86_64}; do
  # 不同架构可能共用输出目录，编译完立即取走。
  swift build --configuration release --arch "$arch" --product "$name"
  slices+=("$scratch/$arch")
  cp "$(swift build --configuration release --arch "$arch" --show-bin-path)/$name" "$scratch/$arch"
done

step "组装 $app"
# 在系统临时目录组装和签名，避免 iCloud Drive 附加扩展属性导致 codesign 报 detritus 错误。
staged="$scratch/$name.app"
install -d "$staged/Contents/MacOS" "$staged/Contents/Resources"
lipo "${slices[@]}" -create -output "$staged/Contents/MacOS/$name"
cp Resources/Info.plist "$staged/Contents/"
if [[ -n ${VERSION:-} ]]; then
  plutil -replace CFBundleShortVersionString -string "$VERSION" "$staged/Contents/Info.plist"
  plutil -replace CFBundleVersion -string "$VERSION" "$staged/Contents/Info.plist"
fi

icons=$scratch/AppIcon.iconset
mkdir "$icons"
for points in 16 32 128 256 512; do
  for factor in 1 2; do
    suffix=$([[ $factor == 2 ]] && echo @2x || true)
    pixels=$((points * factor))
    sips --resampleHeightWidth $pixels $pixels Resources/AppIcon.png \
      --out "$icons/icon_${points}x${points}$suffix.png" > /dev/null
  done
done
iconutil --convert icns --output "$staged/Contents/Resources/AppIcon.icns" "$icons"
xattr -cr "$staged"

step "签名"
identity="${SIGN_IDENTITY:-}"
if [[ -z "$identity" ]]; then
  if security find-identity -p codesigning 2>/dev/null | grep -q '"WindowCollector Dev"'; then
    identity="WindowCollector Dev"
  else
    identity="-"
  fi
fi
echo "使用签名身份：$identity"
codesign --sign "$identity" --force "$staged"
codesign --verify --strict --verbose "$staged"

step "打包"
rm -rf dist
mkdir -p dist
ditto --norsrc "$staged" "$app"
ditto -c -k --norsrc --keepParent "$staged" "dist/$name.zip"
mkdir "$scratch/disk"
ditto --norsrc "$staged" "$scratch/disk/$name.app"
ln -s /Applications "$scratch/disk/"
hdiutil create -quiet -volname "$name" -srcfolder "$scratch/disk" -format UDZO "dist/$name.dmg"

ls -lh dist
