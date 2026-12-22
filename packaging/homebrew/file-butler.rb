cask "file-butler" do
  version "1.3.0"
  sha256 "333c40ba9848d31f2946bdb890fe8cdaa5e287903bbb81e7d25042e2c2700aa4"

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
