require "json"

package = JSON.parse(File.read(File.join(__dir__, "package.json")))

# In-house audio player (Nitro module), autolinked from the app's
# node_modules. Modelled on react-native-nitro-cookies.
Pod::Spec.new do |s|
  s.name         = "BBAudioPlayer"
  s.version      = package["version"]
  s.summary      = package["description"]
  s.homepage     = "https://www.buddyboss.com"
  s.license      = "UNLICENSED"
  s.authors      = "BuddyBoss"

  s.platforms    = { :ios => min_ios_version_supported }
  s.source       = { :git => "https://github.com/buddyboss/audio.git", :tag => "v#{s.version}" }

  s.source_files = [
    "ios/**/*.{swift}",
  ]

  s.frameworks = "AVFoundation", "MediaPlayer"

  load "nitrogen/generated/ios/BBAudioPlayer+autolinking.rb"
  add_nitrogen_files(s)

  # New Architecture only: React Native's own dependencies and flags
  install_modules_dependencies(s)
end
