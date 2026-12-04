# Add diagnostic hooks on top of the audited private receive ACK patch.
require 'digest'
require 'open3'
require 'pathname'
require 'tmpdir'

module NovelSpeakerIceCreamStoryBulkTransportDiagnostics
  VERSION = '2.0.4'.freeze
  PATCH = File.join(__dir__, 'IceCream_2_0_4_StoryBulkTransportDiagnostics.patch').freeze
  FILES = [
    %w[DatabaseManagerProtocol.swift 0d45ce3bea2a2e36de017bb7cb4bfad700e1d56bd6d30c730773608ac3484be9 f1119d8e11dd079c968c049c413729e89683b0fae1d5df3f089e3aa67bd9528b],
    %w[PrivateDatabaseManager.swift 2a1e47d8de9cc26f72038a146b8934a40cb72bb12261baf0b3103df3713ddd71 f755bb54428199022fbdd7237ee491116f0929517cd741f12b590196876dd7b7],
  ].freeze

  ASSET_FENCE = {
    'DatabaseManagerProtocol.swift' => 'ff2996185c5bc5620308fb5b93bd2c725d4bbc391a25c3430e1284b9481afec8',
    'PrivateDatabaseManager.swift' => 'b0685374b3cb3dbc7fa6bded7367f67e3f4145eace57b23a6fee9a9b0199394e',
  }.freeze

  def self.apply(directory, version)
    raise "IceCream #{version.inspect} not audited" unless version.to_s == VERSION
    root = Pathname.new(directory).join('IceCream/Classes')
    inputs = FILES.map do |name, before, after|
      file = root.join(name)
      digest = Digest::SHA256.file(file).hexdigest
      next if ASSET_FENCE[name] == digest
      raise "Unrecognized IceCream #{name}; original unchanged" unless [before, after].include?(digest)
      [file, after] if digest == before
    end.compact
    return :already_patched if inputs.empty?

    blocks = File.binread(PATCH).split(/(?=^--- IceCream\/Classes\/)/m)
    Dir.mktmpdir('.icecream-storybulk-transport-', root) do |temp|
      inputs.each do |file, after|
        staged = Pathname.new(temp).join(file.basename)
        File.write(staged, File.binread(file))
        diff = blocks.find { |block| block.start_with?("--- IceCream/Classes/#{file.basename}\n") }
        raise "Missing patch for #{file.basename}" unless diff
        stdout, stderr, result = Open3.capture3('/usr/bin/patch', '-f', '-s', staged.to_s, stdin_data: diff)
        raise "Transport diagnostics patch failed: #{stdout} #{stderr}" unless result.success?
        raise "Mismatched transport diagnostics result" unless Digest::SHA256.file(staged).hexdigest == after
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
  abort "Unrecognized installed IceCream version: #{versions.inspect}" unless versions == [NovelSpeakerIceCreamStoryBulkTransportDiagnostics::VERSION]
  puts NovelSpeakerIceCreamStoryBulkTransportDiagnostics.apply(File.join(pods, 'IceCream'), versions.first)
end
