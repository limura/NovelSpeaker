# Uncomment the next line to define a global platform for your project
platform :ios, '15.0'

require_relative 'scripts/patch_icecream_storybulk_delete'
require_relative 'scripts/patch_icecream_worker_startup'
require_relative 'scripts/patch_icecream_private_receive_ack'
require_relative 'scripts/patch_icecream_storybulk_transport_diagnostics'
require_relative 'scripts/patch_icecream_local_asset_receive_fence'

post_install do |installer|
    NovelSpeakerIceCreamWorkerStartupPatch.install(installer)
    NovelSpeakerIceCreamStoryBulkDeletePatch.install(installer)
    NovelSpeakerIceCreamPrivateReceiveACK.install(installer)
    NovelSpeakerIceCreamStoryBulkTransportDiagnostics.install(installer)
    NovelSpeakerIceCreamLocalAssetReceiveFence.install(installer)
    installer.generated_projects.each do |project|
          project.targets.each do |target|
              target.build_configurations.each do |config|
                  config.build_settings['IPHONEOS_DEPLOYMENT_TARGET'] = '15.0'
               end
          end
   end
end

target 'NovelSpeaker' do
  # Comment the next line if you're not using Swift and don't want to use dynamic frameworks
  use_frameworks!

  # Pods for NovelSpeaker
  pod 'SZTextView'
  pod 'Eureka'

  source 'https://github.com/CocoaPods/Specs.git'
  pod 'FTLinearActivityIndicator'
  pod 'SSZipArchive'

  #pod 'IceCream', :git => 'https://github.com/caiyue1993/IceCream.git'
  #pod 'Realm', "<= 10.7.7"
  pod 'IceCream', '2.0.4'
  pod 'Kanna'
  pod 'Erik'
  pod 'DataCompression'

  target 'NovelSpeakerTests' do
    inherit! :search_paths
    # Pods for testing
  end

end

#target 'NovelSpeakerURLDownloadExtension' do
#  # Comment the next line if you're not using Swift and don't want to use dynamic frameworks
#  use_frameworks!
#
#  # Pods for NovelSpeakerURLDownloadExtension
#
#end
