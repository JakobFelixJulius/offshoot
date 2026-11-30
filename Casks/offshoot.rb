cask "offshoot" do
  version "0.3.2"
  sha256 "0d4361c04dd90fce0b30cbdfaabbe40080314224b300584e15cf4b63acd8acb2"

  url "https://github.com/JakobFelixJulius/offshoot/releases/download/v#{version}/Offshoot-#{version}.zip"
  name "Offshoot"
  desc "Menu bar app to switch branches and pull local git repositories"
  homepage "https://github.com/JakobFelixJulius/offshoot"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on macos: :sonoma

  app "Offshoot.app"

  uninstall quit: "io.github.jakobfelixjulius.offshoot"

  zap trash: "~/Library/Preferences/io.github.jakobfelixjulius.offshoot.plist"
end
