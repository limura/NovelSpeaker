# Keep pending local assets safe during a private pull.
require 'digest'
require 'open3'
require 'pathname'
require 'tmpdir'

module NovelSpeakerIceCreamLocalAssetReceiveFence
  VERSION = '2.0.4'.freeze
  PATCH = File.join(__dir__, 'IceCream_2_0_4_LocalAssetReceiveFence.patch').freeze
  FILES = [
    %w[Syncable.swift f5645a59d64e0036a6b9c3bb1c094911dabd4acea5b7025658be44aca9ce4af1 41c5a2106d2920a89c2f34c43406b4a83085263c9d3797a6ae85527408906980],
    %w[SyncObject.swift 7a2035e8aa4291e3825a724a1f675978033d24531f8d6b7c8cb4e2e04abe4baa a7c1fdb768bd6c2cf626e0143f8b861632e9957b2edb6a5884f04aed98e49afb],
    %w[CreamAsset.swift 8d0ff2c02533aa84779db2c81f43eb9ec9ad27e83192ffbf3a55a75d17ea7609 bd317d379992eb3819c37452763f76a739ade02094f18c0ded8c8be34601ac0e],
    %w[CKRecordConvertible.swift dc5a6366413ebf00ec3a8b896b8a02fdabfc35ada386dc9c6be42943be84edae 2c4bc6293c754822713f8d2589ad3f76e3a69c051a39a4b6cb36d921a6c2ce81],
    %w[DatabaseManagerProtocol.swift f1119d8e11dd079c968c049c413729e89683b0fae1d5df3f089e3aa67bd9528b ff2996185c5bc5620308fb5b93bd2c725d4bbc391a25c3430e1284b9481afec8],
    %w[PrivateDatabaseManager.swift f755bb54428199022fbdd7237ee491116f0929517cd741f12b590196876dd7b7 b0685374b3cb3dbc7fa6bded7367f67e3f4145eace57b23a6fee9a9b0199394e],
  ].freeze

  def self.apply(directory, version)
    raise "IceCream #{version.inspect} not audited" unless version.to_s == VERSION
    root = Pathname.new(directory).join('IceCream/Classes')
    inputs = FILES.map do |name, before, after|
      file = root.join(name)
      digest = Digest::SHA256.file(file).hexdigest
      raise "Unrecognized IceCream #{name}; original unchanged" unless [before, after].include?(digest)
      [file, after] if digest == before
    end.compact
    return :already_patched if inputs.empty?

    blocks = File.binread(PATCH).split(/(?=^--- IceCream\/Classes\/)/m)
    Dir.mktmpdir('.icecream-asset-receive-fence-', root) do |temp|
      inputs.each do |file, after|
        staged = Pathname.new(temp).join(file.basename)
        File.write(staged, File.binread(file))
        diff = blocks.find { |block| block.start_with?("--- IceCream/Classes/#{file.basename}\n") }
        raise "Missing patch for #{file.basename}" unless diff
        stdout, stderr, result = Open3.capture3('/usr/bin/patch', '-f', '-s', staged.to_s, stdin_data: diff)
        raise "Asset receive fence patch failed: #{stdout} #{stderr}" unless result.success?
        raise "Mismatched asset receive fence result" unless Digest::SHA256.file(staged).hexdigest == after
        File.chmod(File.stat(file).mode & 0o777, staged)
      end
      inputs.each { |file, _| File.rename(Pathname.new(temp).join(file.basename), file) }
    end
    :patched
  end

  def self.install(installer)
    versions = installer.pod_targets.map(&:root_spec).select { |spec| spec.name == 'IceCream' }.map { |spec| spec.version.to_s }.uniq
    raise "Expected IceCream #{VERSION}; got #{versions.inspect}" unless versions == [VERSION]
    apply(installer.sandbox.pod_dir('IceCream'), versions.first)
  end
end

if $PROGRAM_NAME == __FILE__
  pods = File.expand_path('../Pods', __dir__)
  versions = File.read(File.join(pods, 'Manifest.lock')).scan(/^  - IceCream \(([0-9]+(?:\.[0-9]+)*)\):?$/).flatten
  abort "Unrecognized installed IceCream version: #{versions.inspect}" unless versions == [NovelSpeakerIceCreamLocalAssetReceiveFence::VERSION]
  puts NovelSpeakerIceCreamLocalAssetReceiveFence.apply(File.join(pods, 'IceCream'), versions.first)
end
