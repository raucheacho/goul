Pod::Spec.new do |s|
  s.name           = 'GoulAudio'
  s.version        = '1.1.0'
  s.summary        = "Goul's push-to-talk audio engine for Expo: capture, playback and routing around the shared core."
  s.license        = 'MIT'
  s.author         = 'raucheacho'
  s.homepage       = 'https://github.com/raucheacho/goul'
  s.platforms      = { :ios => '15.1' }
  s.swift_version  = '5.9'
  s.source         = { git: '' }
  s.static_framework = true

  s.dependency 'ExpoModulesCore'

  # GoulAudioCore.xcframework is the core built by this repository for the same
  # version, copied here by the release workflow. Locally: ./scripts/copy-binaries.sh
  # after `make -C core ios`.
  s.vendored_frameworks = 'GoulAudioCore.xcframework'

  s.source_files = '**/*.{h,m,swift}'
end
