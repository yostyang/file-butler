#!/bin/bash
# 发布：必须先通过 test.sh，然后改版本号、重新编译签名、安装、打包、提交、推送、建 GitHub Release
# 用法：./release.sh 0.4.3 "发布说明（中文，可多行）"
set -euo pipefail
cd "$(dirname "$0")"
V="${1:-}"; NOTES="${2:-}"
[[ "$V" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || { echo "版本号格式不对：$V"; exit 1; }
GH="${GH:-$(command -v gh 2>/dev/null || echo "$HOME/.local/bin/gh")}"
[ -x "$GH" ] || { echo "找不到 gh 命令（可通过 GH=/path/to/gh 指定）"; exit 1; }
if [ -n "$(git status --porcelain)" ]; then
  echo "❌ 工作区有未提交的改动，请先提交或清理后再发布"
  git status -s
  exit 1
fi
B=$(( $(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" Info.plist) + 1 ))
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $V" -c "Set :CFBundleVersion $B" Info.plist
FB_REQUIRE_SIGNING=1 ./test.sh || { echo "❌ 测试没通过，停止发布"; git checkout Info.plist; exit 1; }
echo "== 编译正式版（不含测试代码）并打包 DMG =="
./build.sh > build-test/release-build.log 2>&1 || { tail -30 build-test/release-build.log; echo "❌ 正式版编译失败"; git checkout Info.plist; exit 1; }
if [ -n "${FB_DEVELOPER_ID:-}" ]; then
  codesign --verify --deep --strict "build/文件管家.app" || { echo "❌ Developer ID 签名校验失败"; git checkout Info.plist; exit 1; }
  if [ -n "${FB_NOTARY_PROFILE:-}" ]; then
    echo "== 提交 Apple 公证（xcrun notarytool）并装订票据 =="
    xcrun notarytool submit "build/文件管家.dmg" --keychain-profile "$FB_NOTARY_PROFILE" --wait || { echo "❌ Apple 公证失败"; git checkout Info.plist; exit 1; }
    xcrun stapler staple "build/文件管家.dmg" || { echo "❌ DMG 装订公证票据失败"; git checkout Info.plist; exit 1; }
    xcrun stapler validate "build/文件管家.dmg"
  fi
else
  CERT_HASH="${FB_SIGNING_CERT_HASH:-f84b9654f42df2c8bfdd75f7eaf123a7525d060c}"
  grep -q "certificate leaf = H\"$CERT_HASH\"" build-test/release-build.log || { echo "❌ 正式版签名身份不对"; git checkout Info.plist; exit 1; }
fi
pkill -TERM -x FileButler 2>/dev/null || true
for i in $(seq 1 20); do pgrep -x FileButler >/dev/null || break; sleep 0.5; done
pgrep -x FileButler >/dev/null && { echo "文件管家没有正常退出，停止发布"; git checkout Info.plist; exit 1; }
rm -rf "/Applications/文件管家.app" && cp -R "build/文件管家.app" /Applications/
open "/Applications/文件管家.app" 2>/dev/null || { sleep 2; open "/Applications/文件管家.app" 2>/dev/null || echo "⚠️ LaunchServices 暂时无法在锁屏/后台自动拉起应用，已安装至 /Applications/文件管家.app"; }
rm -f ~/Desktop/文件管家-*.dmg; cp "build/文件管家.dmg" ~/Desktop/"文件管家-$V.dmg"; cp "build/文件管家.dmg" "/tmp/File-Butler-$V.dmg"
H1=$(shasum -a 256 "/tmp/File-Butler-$V.dmg" | cut -d' ' -f1)
printf "%s  File-Butler-%s.dmg\n" "$H1" "$V" > "/tmp/SHA256SUMS"
sleep 3; pgrep -x FileButler >/dev/null || echo "ℹ️ 文件管家已安装至 /Applications/文件管家.app（下次解锁/点击即可打开）"
git add Info.plist && git commit -qm "v$V" && git push -q
SUMMARY=$(cat build-test/summary.txt)
"$GH" release create "v$V" "/tmp/File-Butler-$V.dmg" "/tmp/SHA256SUMS" --repo yostyang/file-butler --title "文件管家 $V" --notes "$NOTES

---
SHA-256 校验（\`SHA256SUMS\`）：
\`\`\`
$H1  File-Butler-$V.dmg
\`\`\`

---
自动化测试（发布前通过）：
$SUMMARY"
H2=$(curl -sL "https://github.com/yostyang/file-butler/releases/download/v$V/File-Butler-$V.dmg" | shasum -a 256 | cut -d' ' -f1)
rm -f "/tmp/File-Butler-$V.dmg" "/tmp/SHA256SUMS"
[ "$H1" = "$H2" ] && echo "✅ 发布完成，下载校验一致 ${H1}（已附带 SHA256SUMS）" || { echo "下载校验不一致"; exit 1; }
if [ -x "./scripts/update-homebrew-tap.sh" ]; then
  ./scripts/update-homebrew-tap.sh "$V" "$H1" || echo "⚠️ Homebrew Tap 自动同步失败，可稍后手动执行 ./scripts/update-homebrew-tap.sh $V $H1"
fi
