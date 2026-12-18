#!/bin/bash
# 编译通用版（Apple 芯片 + Intel）并打包 DMG
set -e
cd "$(dirname "$0")"
APP_SRC="App.swift Settings.swift FileOps.swift TabModel.swift GitStatus.swift Progress.swift Transfer.swift IconCollection.swift Model.swift Controller.swift FileTable.swift Browse.swift Views.swift SizeAnalysis.swift DirSync.swift Bench.swift Menus.swift Media.swift RichPreview.swift ImageTools.swift BatchRename.swift Shelf.swift Palette.swift FolderPeek.swift Search.swift SearchModal.swift FastSearch.swift ContentSearch.swift NetworkVolumes.swift SmartOrganize.swift"
TEST_SRC="SelfTest.swift SelfTestV06.swift SelfTestV063.swift UITest.swift UITestBasics.swift UITestV06.swift UITestV061.swift"
# 正式构建不包含测试代码；仅在 FB_TESTING=1（由 test.sh 设置）时编入自测与界面测试
if [ -n "${FB_TESTING:-}" ]; then
  SRC="$APP_SRC $TEST_SRC"
  FLAGS="-DFB_TESTING"
else
  SRC="$APP_SRC"
  FLAGS=""
fi
# 兼容 macOS 27 Beta CLT 默认 SDK 缺少 SwiftUIMacros 插件的情况：未显式指定 SDKROOT 时自动回退到同目录的 MacOSX26 SDK
if [ -z "${SDKROOT:-}" ]; then
  DEFAULT_SDK="$(xcrun --show-sdk-path 2>/dev/null || true)"
  if [[ "$DEFAULT_SDK" == */MacOSX.sdk ]]; then
    SDK_REAL="$(readlink "$DEFAULT_SDK" 2>/dev/null || true)"
    SDK_DIR="$(dirname "$DEFAULT_SDK")"
    if [[ "$SDK_REAL" == MacOSX27* ]] && [ -d "$SDK_DIR/MacOSX26.5.sdk" ]; then
      export SDKROOT="$SDK_DIR/MacOSX26.5.sdk"
    elif [[ "$SDK_REAL" == MacOSX27* ]] && [ -d "$SDK_DIR/MacOSX26.sdk" ]; then
      export SDKROOT="$SDK_DIR/MacOSX26.sdk"
    fi
  fi
fi
swiftc -O -parse-as-library -swift-version 5 $FLAGS -target arm64-apple-macos13 $SRC -o fb_arm
swiftc -O -parse-as-library -swift-version 5 $FLAGS -target x86_64-apple-macos13 $SRC -o fb_x86
lipo -create fb_arm fb_x86 -output FileButler; rm -f fb_arm fb_x86
A="build/文件管家.app"; rm -rf build; mkdir -p "$A/Contents/MacOS" "$A/Contents/Resources"
cp FileButler "$A/Contents/MacOS/"; rm -f FileButler; cp AppIcon.icns "$A/Contents/Resources/"; cp Info.plist "$A/Contents/"; mkdir -p "$A/Contents/Resources/zh-Hans.lproj"
# 签名策略（按优先级）：
# 1) 若配置了 FB_DEVELOPER_ID（Apple Developer ID Application 证书），启用 hardened runtime 与时间戳以便公证；
# 2) 否则使用本机固定自签名证书（签名要求每次一致，更新后保留完全磁盘访问等隐私授权）；
# 3) 均不存在时退回临时签名（ad-hoc）。
KC="$HOME/.filebutler-signing/signing.keychain-db"
if [ -n "${FB_DEVELOPER_ID:-}" ]; then
  codesign --force --deep --options runtime --timestamp -s "$FB_DEVELOPER_ID" -i com.yost.filebutler "$A"
elif [ -f "$KC" ] && [ -f "$HOME/.filebutler-signing/pass" ]; then
  security unlock-keychain -p "$(cat "$HOME/.filebutler-signing/pass")" "$KC"
  codesign --force --deep --keychain "$KC" -s "FileButler Local Signing" -i com.yost.filebutler "$A"
else
  codesign --force --deep -s - "$A"
fi
codesign -dr - "$A" 2>&1 | tail -1
[ -n "${NODMG:-}" ] && exit 0
rm -rf build/dmg; mkdir -p build/dmg; cp -R "$A" build/dmg/; ln -s /Applications build/dmg/Applications
# hdiutil 偶尔会卡住（之前留下的临时镜像没卸载、APFS 临时卷挂起）。
# 用 HFS+、带看门狗：超过 180 秒只结束本脚本自己起的 hdiutil，并卸载它留下的临时镜像，再重试一次。
mkdmg() {
  rm -f "build/文件管家.dmg"
  hdiutil create -volname "文件管家" -fs HFS+ -srcfolder build/dmg -ov -format UDZO "build/文件管家.dmg" &
  local P=$! t=0
  while kill -0 $P 2>/dev/null; do sleep 1; t=$((t+1)); [ $t -ge 180 ] && { echo "hdiutil 超时，结束进程 $P"; kill $P; sleep 2; break; }; done
  wait $P 2>/dev/null && [ -s "build/文件管家.dmg" ] && hdiutil verify "build/文件管家.dmg" >/dev/null 2>&1
}
cleanup_imgs() {   # 只卸载没有挂载点、名字是「文件管家」临时卷的镜像
  for d in $(diskutil list | awk '/\(disk image\)/{print $1}'); do
    diskutil list "$d" | grep -q "文件管家" && diskutil eject "$d" >/dev/null 2>&1 || true
  done
}
mkdmg || { cleanup_imgs; echo "重试 DMG 打包"; mkdmg || { echo "DMG 打包失败"; exit 1; }; }
echo "完成：build/文件管家.dmg"
