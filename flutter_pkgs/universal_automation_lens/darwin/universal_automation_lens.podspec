#
# To learn more about a Podspec. See http://guides.cocoapods.org/syntax/podspec.html.
# Run `pod lib lint universal_automation_lens.podspec` to validate before installing.
#
Pod::Spec.new do |s|
  s.name             = 'universal_automation_lens'
  s.version          = '0.1.0'
  s.summary          = 'The lens — a native Flutter view of ANY surface agents act on (ADR 0010).'
  s.description      = 'ScreenCaptureKit window streams as Flutter external textures: zero Dart allocations per frame, refcounted one-stream-per-window registry, configurable energy policy, on-demand burst evidence.'
  s.homepage         = 'https://github.com/Arenukvern/universal_automation_ai_device_use'
  s.license          = { :type => 'MIT', :file => '../LICENSE' }
  s.author           = { 'Anton Malofeev (Arenukvern)' => 'anton@xsoulspace.dev' }
  s.source           = { :path => '.' }
  s.source_files     = 'Classes/**/*'
  s.dependency 'FlutterMacOS'

  # ScreenCaptureKit window streams; capturesAudio-free SCStreamConfiguration
  # defaults are macOS 13+. SCScreenshotManager bursts need macOS 14+ and are
  # gated at runtime.
  s.platform         = :osx, '13.0'
  s.swift_version    = '5.5'
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES' }
end
