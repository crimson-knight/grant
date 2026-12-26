# frozen_string_literal: true

# CI only. The same ordered spec files run twice in the same workspace on
# different server versions. The adapter is compiled in. The URLs are read
# at process start. Each group still gets the runner's private TMPDIR.
require "digest"
require "tempfile"
require "fileutils"

def refuse(message)
  warn message
  exit 2
end

mode = ENV["SPEC_GROUP_PROGRAM"]
adapter = ENV["CURRENT_ADAPTER"]
compiler = ENV.fetch("CRYSTAL")
files = ARGV.dup
flags = files.first.to_s.start_with?("--link-flags=") ? [files.shift] : []
refuse("invalid spec program mode") unless %w[save reuse check].include?(mode)
refuse("invalid spec adapter") unless %w[mysql pg sqlite].include?(adapter)
refuse("invalid spec group") if files.empty?
valid = files.all? do |path|
  path.match?(%r{\Aspec/[a-zA-Z0-9_./-]+_spec\.cr\z}) && !path.include?("..") && File.file?(path)
end
refuse("invalid spec group") unless valid

ENV["CRYSTAL_SPEC_COMPILER_BIN"] ||= compiler
unless mode == "check"
  root = ENV["SPEC_GROUP_PROGRAM_DIR"].to_s
  refuse("missing program directory") if root.empty?
  sources = files.flat_map { |file| [file, Digest::SHA256.file(file).hexdigest] }
  key = Digest::SHA256.hexdigest([ENV["GITHUB_SHA"], adapter, compiler, *flags, *sources].join("\0"))
  program = File.join(root, "#{key}.bin")
  receipt = program + ".sha256"
end

unless mode == "reuse"
  Tempfile.create([".grant-spec-", ".cr"], Dir.pwd) do |entry|
    files.each { |path| entry.puts %(require "./#{path}") }
    entry.close
    if mode == "check"
      exit(system(compiler, "build", "--no-codegen", entry.path) ? 0 : 1)
    end
    FileUtils.mkdir_p(root, mode: 0o700)
    refuse("spec program already exists") if File.exist?(program) || File.exist?(receipt)
    exit 1 unless system(compiler, "build", *flags, "-o", program, entry.path)
    File.write(receipt, Digest::SHA256.file(program).hexdigest)
  end
end
unless File.file?(program) && File.executable?(program) && File.file?(receipt) &&
       File.read(receipt) == Digest::SHA256.file(program).hexdigest
  refuse("missing or changed spec program")
end
exec(program, "--no-color")
