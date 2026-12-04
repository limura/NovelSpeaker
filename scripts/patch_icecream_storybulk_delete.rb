# Keep a legacy inbound StoryBulk deletion from removing sibling CreamAssets.
require 'digest'
require 'tempfile'

module NovelSpeakerIceCreamStoryBulkDeletePatch
  VERSION = '2.0.4'.freeze
  ORIGINAL_SHA256 = '3814a0a1cac514799651275cda6ec947d021c78c12698bdbb97b6a1fd70bbb9c'.freeze
  OLD = "            CreamAsset.deleteCreamAssetFile(with: recordID.recordName)\n".freeze
  NEW = <<~'SWIFT'.lines.map { |line| "            #{line}" }.join.freeze
    // CreamAsset deletes by substring. Never run it for StoryBulk.
    if T.recordType != "RealmStoryBulk" {
        CreamAsset.deleteCreamAssetFile(with: recordID.recordName)
    }
  SWIFT
  PATCHED_SHA256 = 'ab3c6fdacd9af0a0edb544d6362bade5e2078307971467eceb33ac6f32888561'.freeze

  def self.apply(path, version)
    unless version.to_s == VERSION
      raise "IceCream #{version} is not audited for the StoryBulk delete guard (expected #{VERSION})"
    end

    source = File.binread(path)
    fingerprint = Digest::SHA256.hexdigest(source)
    return :already_patched if [PATCHED_SHA256, 'a7c1fdb768bd6c2cf626e0143f8b861632e9957b2edb6a5884f04aed98e49afb', '7a2035e8aa4291e3825a724a1f675978033d24531f8d6b7c8cb4e2e04abe4baa'].include?(fingerprint)
    unless fingerprint == ORIGINAL_SHA256 && source.scan(OLD).length == 1
      raise 'Unrecognized IceCream SyncObject.swift; review the StoryBulk delete guard before applying'
    end

    result = source.sub(OLD, NEW)
    unless Digest::SHA256.hexdigest(result) == PATCHED_SHA256
      raise 'Unexpected IceCream guard output; original SyncObject.swift unchanged'
    end

    permissions = File.stat(path).mode & 0777
    Tempfile.create(['.IceCream-SyncObject-', '.swift'], File.dirname(path)) do |temporary|
      temporary.binmode
      temporary.write(result)
      temporary.flush
      File.chmod(permissions, temporary.path)
      File.rename(temporary.path, path)
    end
    :patched
  end

  def self.install(installer)
    specs = installer.pod_targets.map(&:root_spec).select { |item| item.name == 'IceCream' }
    versions = specs.map { |spec| spec.version.to_s }.uniq
    unless versions == [VERSION]
      raise "Expected only resolved IceCream #{VERSION}; got #{versions.inspect}"
    end

    apply(installer.sandbox.pod_dir('IceCream').join('IceCream/Classes/SyncObject.swift'), versions.first)
  end
end

if $PROGRAM_NAME == __FILE__
  pods = File.expand_path('../Pods', __dir__)
  versions = File.read(File.join(pods, 'Manifest.lock')).scan(/^  - IceCream \(([0-9]+(?:\.[0-9]+)*)\):?$/).flatten
  abort "Unrecognized installed IceCream version" unless versions == [NovelSpeakerIceCreamStoryBulkDeletePatch::VERSION]
  puts NovelSpeakerIceCreamStoryBulkDeletePatch.apply(
    File.join(pods, 'IceCream/IceCream/Classes/SyncObject.swift'), versions.first
  )
end
