cask "file-butler" do
  version "1.0.0"
  sha256 :no_check # 发布后请替换为 GitHub Release 中 SHA256SUMS 里的真实值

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
