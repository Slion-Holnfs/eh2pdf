#!/usr/bin/env bash
# AppImage 打包(镜像 JHenTai CI 的 appimage-builder 方案):
#   flutter build linux --release → 组装 AppDir(.desktop + 512 图标) →
#   appimage-builder(AppImageCrafters v1.1.0) → 改名带版本号。
set -euo pipefail

APP_ROOT="$(cd "$(dirname "$0")/../app" && pwd)"
VERSION="$(grep -E '^version:' "$APP_ROOT/pubspec.yaml" | awk '{print $2}' | cut -d+ -f1)"
OUT_NAME="EH-To-PDF-${VERSION}-Linux-x86_64.AppImage"

cd "$APP_ROOT"
flutter build linux --release

cd build/linux
rm -rf AppDir
mkdir AppDir
cp -r x64/release/bundle/* AppDir
mkdir -p AppDir/usr/share/icons/hicolor/{512x512,scalable}/apps
mkdir -p AppDir/usr/share/applications
cp ../../linux/assets/eh2pdf.desktop \
  AppDir/usr/share/applications/org.slion.eh2pdf.desktop
cp ../../assets/icons/app.svg AppDir/usr/share/icons/hicolor/scalable/apps/eh2pdf.svg
cp ../../linux/assets/eh2pdf.png AppDir/usr/share/icons/hicolor/512x512/apps/eh2pdf.png

builder_sha256=4b4f99cae9291d78ba12dbdabca7c0a67c72aa61eb2e5d424089171a9485e96f
check_builder() {
  printf '%s  %s\n' "$builder_sha256" "$1" | sha256sum --check --status
}
if [ ! -f appimage-builder ] || ! check_builder appimage-builder; then
  builder_download=$(mktemp ./appimage-builder.XXXXXXXX)
  trap 'rm -f -- "$builder_download"' EXIT
  curl --fail --location --proto '=https' --proto-redir '=https' \
    --output "$builder_download" \
    https://github.com/AppImageCrafters/appimage-builder/releases/download/v1.1.0/appimage-builder-1.1.0-x86_64.AppImage
  check_builder "$builder_download"
  mv -- "$builder_download" appimage-builder
fi
chmod u+x appimage-builder

# 无 FUSE 环境(如容器)用提取运行模式
export APPIMAGE_EXTRACT_AND_RUN=1
./appimage-builder --recipe ../../linux/assets/AppImageBuilder.yml

# appimage-builder 按 app_info.name+version 命名(如 "EH To PDF-1.7.0-x86_64.AppImage"),
# 统一改为带平台标识的规范名
ls -la
mv "EH To PDF-${VERSION}-x86_64.AppImage" "$OUT_NAME"
echo "==> AppImage: build/linux/$OUT_NAME"
