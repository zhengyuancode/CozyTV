# Keep this artifact and checksum in sync with iroh_flutter's Package.swift
# and the exact iroh_quic version in pubspec.yaml.
Pod::Spec.new do |s|
  s.name = 'irohdart_ffi'
  s.version = '1.7.0'
  s.summary = 'Native QUIC transport for CozyTV watch rooms.'
  s.homepage = 'https://github.com/snowpinelabs/iroh_dart'
  s.license = { :type => 'Apache-2.0' }
  s.author = 'Snowpine'
  s.source = {
    :http => 'https://github.com/snowpinelabs/iroh_dart/releases/download/xcframework-v1.7.0/irohdart_ffi.xcframework.zip',
    :sha256 => 'd2c5e3cbf347c9a59d30f127c205fc27ca6906ef36145c7f785ed30512426646'
  }
  s.ios.deployment_target = '13.0'
  s.osx.deployment_target = '11.0'
  s.vendored_frameworks = 'irohdart_ffi.xcframework'
end
