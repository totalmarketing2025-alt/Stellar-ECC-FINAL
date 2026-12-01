#!/usr/bin/env ruby
# Adds the native share target to Flutter's generated Runner project.
require 'xcodeproj'

root = File.expand_path('..', __dir__)
project_path = File.join(root, 'ios', 'Runner.xcodeproj')
share_dir = File.join(root, 'ios', 'ShareExtension')
unless File.directory?(project_path)
  abort "Missing #{project_path}; run tool/prepare_ios_project.sh first."
end

project = Xcodeproj::Project.open(project_path)
runner = project.targets.find { |target| target.name == 'Runner' }
abort 'Runner target was not generated.' unless runner

target = project.targets.find { |item| item.name == 'StellarShareExtension' }
unless target
  target = project.new_target(:app_extension, 'StellarShareExtension', :ios, '15.0')
end

share_group = project.main_group.find_subpath('ShareExtension', true)
# Xcodeproj may create this child group without a filesystem path. Set it
# explicitly so source references resolve under ios/ShareExtension/.
share_group.set_path('ShareExtension')
source = share_group.files.find { |file| file.path == 'ShareViewController.swift' } ||
  share_group.new_file('ShareViewController.swift')
target.source_build_phase.add_file_reference(source) unless
  target.source_build_phase.files_references.include?(source)

%w[Info.plist ShareExtension.entitlements].each do |name|
  file = File.join(share_dir, name)
  abort "Missing #{file}" unless File.file?(file)
  share_group.files.find { |item| item.path == name } || share_group.new_file(name)
end

target.build_configurations.each do |configuration|
  settings = configuration.build_settings
  settings['PRODUCT_BUNDLE_IDENTIFIER'] = 'ecc.stellar.app.share'
  settings['PRODUCT_NAME'] = 'StellarShareExtension'
  settings['INFOPLIST_FILE'] = 'ShareExtension/Info.plist'
  settings['CODE_SIGN_ENTITLEMENTS'] = 'ShareExtension/ShareExtension.entitlements'
  settings['IPHONEOS_DEPLOYMENT_TARGET'] = '15.0'
  settings['SWIFT_VERSION'] = '5.0'
  settings['APPLICATION_EXTENSION_API_ONLY'] = 'YES'
  settings['SKIP_INSTALL'] = 'YES'
  settings['TARGETED_DEVICE_FAMILY'] = '1,2'
  settings['GENERATE_INFOPLIST_FILE'] = 'NO'
  settings['LD_RUNPATH_SEARCH_PATHS'] = [
    '$(inherited)',
    '@executable_path/Frameworks',
    '@executable_path/../../Frameworks',
  ]
end

unless runner.dependencies.any? { |dependency| dependency.target == target }
  runner.add_dependency(target)
end

embed = runner.copy_files_build_phases.find do |phase|
  phase.dst_subfolder_spec == '13'
end || runner.new_copy_files_build_phase('Embed App Extensions')
embed.dst_subfolder_spec = '13'
unless embed.files_references.include?(target.product_reference)
  build_file = embed.add_file_reference(target.product_reference, true)
  build_file.settings = { 'ATTRIBUTES' => ['CodeSignOnCopy', 'RemoveHeadersOnCopy'] }
end

project.save
puts 'Generated StellarShareExtension target with the shared App Group.'
