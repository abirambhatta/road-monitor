Pod::Spec.new do |s|
  s.name           = 'RoadDetector'
  s.version        = '0.1.0'
  s.summary        = 'On-device road damage detection, camera and ride recording'
  s.description    = 'Runs the bundled Core ML detector on the live camera, draws its boxes and records rides.'
  s.author         = ''
  s.homepage       = 'https://github.com/abirambhatta/road-monitor'
  s.license        = { :type => 'UNLICENSED' }
  s.platforms      = { :ios => '16.4' }
  s.source         = { :git => '' }
  s.static_framework = true
  s.swift_version  = '5.9'

  s.dependency 'ExpoModulesCore'
  s.frameworks = 'AVFoundation', 'CoreML', 'Vision', 'Photos', 'CoreText', 'CoreImage', 'ARKit', 'SceneKit'

  s.pod_target_xcconfig = {
    'DEFINES_MODULE' => 'YES',
    'SWIFT_COMPILATION_MODE' => 'wholemodule'
  }

  s.source_files = '*.{swift,h,c}'   # RoadParallax.c/.h: depth from video, plain C
  # The compiled model (RoadDetector.mlmodelc) is placed in Models/ by the CI build
  # (it is not stored in git). Without it the app still builds and says "no model".
  s.resources = Dir.glob(File.join(__dir__, 'Models', '*.{mlmodelc,mlpackage}')).map { |p| "Models/#{File.basename(p)}" }
end
