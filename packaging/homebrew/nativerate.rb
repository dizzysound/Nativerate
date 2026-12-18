cask "nativerate" do
  version "0.30"
  sha256 "4684058e4328e9e4f6fca07ae087037dad731abf5af34d458cd461b6bc9f66e0"

  url "https://github.com/dizzysound/Nativerate/releases/download/v#{version}/Nativerate-#{version}.dmg"
  name "Nativerate"
  desc "Menu bar app that matches the DAC sample rate to Apple Music tracks"
  homepage "https://github.com/dizzysound/Nativerate"

  depends_on macos: ">= :sequoia"

  app "Nativerate.app"

  zap trash: [
    "~/Library/Preferences/com.dizzysound.Nativerate.plist",
  ]
end
