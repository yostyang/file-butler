#!/bin/bash
# 自动更新本地 packaging/homebrew/file-butler.rb 并同步推送到 yostyang/homebrew-tap
# 用法：./scripts/update-homebrew-tap.sh <版本号> <SHA256>
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
V="${1:-}"
SHA="${2:-}"
[[ "$V" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || { echo "❌ 版本号格式不对：$V"; exit 1; }
[[ "$SHA" =~ ^[0-9a-fA-F]{64}$ ]] || { echo "❌ SHA-256 格式不对：$SHA"; exit 1; }

GH="${GH:-$(command -v gh 2>/dev/null || echo "$HOME/.local/bin/gh")}"
[ -x "$GH" ] || { echo "❌ 找不到 gh 命令"; exit 1; }

TAP_REPO="${FB_HOMEBREW_TAP_REPO:-yostyang/homebrew-tap}"
LOCAL_CASK="$REPO_DIR/packaging/homebrew/file-butler.rb"

cat > "$LOCAL_CASK" <<EOF
cask "file-butler" do
  version "$V"
  sha256 "$SHA"

  repo = "https://github.com/yostyang/file-butler"
  url "#{repo}/releases/download/v#{version}/File-Butler-#{version}.dmg"
  name "文件管家"
  name "File Butler"
  desc "原生 macOS 双栏文件管理器，零第三方依赖、纯离线运行"
  homepage "https://yostyang.github.io/file-butler/"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on macos: ">= :ventura"

  app "文件管家.app"

  zap trash: [
    "~/Library/Preferences/com.yost.filebutler.plist",
  ]
end
EOF

# 若远端 homebrew-tap 仓库尚不存在则自动创建公开仓库
if ! "$GH" repo view "$TAP_REPO" >/dev/null 2>&1; then
  echo "== 创建公开仓库 $TAP_REPO =="
  "$GH" repo create "$TAP_REPO" --public --description "Homebrew Tap for File Butler (文件管家) and macOS utilities" --add-readme
fi

TMP_TAP="$(mktemp -d /tmp/fb-homebrew-tap.XXXXXX)"
trap 'rm -rf "$TMP_TAP"' EXIT

"$GH" repo clone "$TAP_REPO" "$TMP_TAP" -- --depth 1
mkdir -p "$TMP_TAP/Casks"
cp "$LOCAL_CASK" "$TMP_TAP/Casks/file-butler.rb"

if [ ! -f "$TMP_TAP/README.md" ] || ! grep -q "file-butler" "$TMP_TAP/README.md" 2>/dev/null; then
  cat > "$TMP_TAP/README.md" <<'EOF'
# yostyang/homebrew-tap

Homebrew Cask tap for [文件管家 (File Butler)](https://github.com/yostyang/file-butler).

## Install

```bash
brew tap yostyang/tap
brew install --cask file-butler
```

Or in one command:

```bash
brew install --cask yostyang/tap/file-butler
```
EOF
fi

cd "$TMP_TAP"
if [ -n "$(git status --porcelain)" ]; then
  git add Casks/file-butler.rb README.md
  git commit -m "chore: update file-butler cask to v$V"
  git push
  echo "✅ 已推送 $TAP_REPO (Casks/file-butler.rb -> v$V / $SHA)"
else
  echo "✅ $TAP_REPO 已是最新 v$V"
fi
