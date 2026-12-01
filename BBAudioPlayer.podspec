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

  s.pod_target_xcconfig = {
    "HEADER_SEARCH_PATHS" => [
      "${PODS_ROOT}/RCT-Folly",
    ],
    "GCC_PREPROCESSOR_DEFINITIONS" => "$(inherited) FOLLY_NO_CONFIG FOLLY_CFG_NO_COROUTINES",
    "OTHER_CPLUSPLUSFLAGS" => "-DFOLLY_NO_CONFIG -DFOLLY_MOBILE=1 -DFOLLY_USE_LIBCPP=1",
  }

  s.dependency "React-jsi"
  s.dependency "React-callinvoker"

  load "nitrogen/generated/ios/BBAudioPlayer+autolinking.rb"
  add_nitrogen_files(s)

  install_modules_dependencies(s)
end
