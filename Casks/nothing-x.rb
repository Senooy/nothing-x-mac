cask "nothing-x" do
  version "0.5.0"
  sha256 "10f53f5a275cfb838bbb8f8d629689bd78c6b7d61a26086a271e7220e4495a11"

  url "https://github.com/Senooy/nothing-x-mac/releases/download/v#{version}/NothingX-#{version}.dmg"
  name "Nothing X"
  desc "Unofficial controller for the Nothing Headphone (1) and (1) Pro"
  homepage "https://github.com/Senooy/nothing-x-mac"

  livecheck do
    url :url
    strategy :github_latest
  end

  auto_updates true
  depends_on macos: :sonoma

  app "Nothing X.app"

  zap trash: [
    "~/Library/Caches/dev.younes.NothingX",
    "~/Library/HTTPStorages/dev.younes.NothingX",
    "~/Library/Preferences/dev.younes.NothingX.plist",
    "~/Library/Saved Application State/dev.younes.NothingX.savedState",
  ]

  caveats "Requires macOS 14.2 or later."
end
