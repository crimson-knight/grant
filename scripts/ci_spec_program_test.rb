# frozen_string_literal: true

require "open3"
require "tmpdir"
require "fileutils"

scripts = __dir__
Dir.mktmpdir do |dir|
  Dir.chdir(dir) do
    FileUtils.mkdir_p(%w[scripts spec/cases scratch])
    FileUtils.cp(File.join(scripts, "spec-groups.sh"), "scripts/")
    FileUtils.cp(File.join(scripts, "ci_spec_program.rb"), "scripts/")
    files = %w[spec/cases/a_spec.cr spec/cases/b_spec.cr]
    files.each { |file| File.write(file, "# fixture\n") }
    File.write("compiler", <<~'COMPILER')
      #!/usr/bin/env ruby
      abort "expected build" unless ARGV.shift == "build"
      entry = File.read(ARGV.last)
      abort "missing entry" unless entry.include?("require")
      File.open("calls", "a") { |log| log.puts [ENV["CURRENT_ADAPTER"],ARGV.include?("--no-codegen"),entry.lines.size].join(" ") }
      exit 8 if ENV["FAIL_BUILD"]
      exit if ARGV.include?("--no-codegen")
      output = ARGV[ARGV.index("-o")+1]
      File.write(output, <<~'PROGRAM')
        #!/usr/bin/env ruby
        abort "used the wrong server" unless ENV["SERVER"]
        File.open("executions", "a") { |log| log.puts ENV["SERVER"] }
        File.write(File.join(ENV.fetch("TMPDIR"),"left"),"x") if ENV["LEAVE"]
        exit 9 if ENV["FAIL_SPEC"]
        puts "2 examples, 0 failures, 0 errors, 0 pending"
      PROGRAM
      File.chmod(0o755,output)
    COMPILER
    File.chmod(0o755,"compiler")
    run = lambda do |mode, adapter, extra = {}, paths = files|
      env = { "CRYSTAL"=>"./compiler", "CURRENT_ADAPTER"=>adapter, "SPEC_GROUP_PROGRAM"=>mode,
              "SPEC_GROUP_PROGRAM_DIR"=>File.join(dir,"scratch"), "SERVER"=>mode }
      Open3.capture3(env.merge(extra), RbConfig.ruby, "scripts/ci_spec_program.rb", *paths)
    end
    bad_copy = lambda do |adapter, paths, extra = {}|
      _, err, status = run.call("reuse",adapter,extra,paths)
      raise "expected refusal" unless status.exitstatus == 2 && err.strip == "missing or changed spec program"
    end
    bad_copy.call("mysql",files)
    raise if File.exist?("executions")
    raise unless run.call("save","mysql").last.success?
    raise unless File.readlines("executions",chomp:true) == ["save"]
    raise unless run.call("reuse","mysql").last.success?
    raise unless File.readlines("executions",chomp:true) == ["save","reuse"] && File.readlines("calls").size == 1
    bad_copy.call("pg",files)
    bad_copy.call("mysql",files.reverse)
    # Other linker flags, another commit and another compiler are other programs.
    FileUtils.cp("compiler", "compiler2")
    bad_copy.call("mysql",["--link-flags=-lz",*files])
    bad_copy.call("mysql",files,"GITHUB_SHA"=>"b"*40)
    bad_copy.call("mysql",files,"CRYSTAL"=>"./compiler2")
    # A program is written once, whichever of its two files is there.
    FileUtils.mkdir_p("twice")
    twice = {"SPEC_GROUP_PROGRAM_DIR"=>File.join(dir,"twice")}
    raise unless run.call("save","mysql",twice,["--link-flags=-lz",*files]).last.success?
    bad_copy.call("mysql",["--link-flags=-lm",*files],twice)
    bad_copy.call("mysql",files,twice)
    raise unless run.call("reuse","mysql",twice,["--link-flags=-lz",*files]).last.success?
    [/\.sha256\z/, /\.bin\z/, nil].each do |lost|
      saved = Dir["twice/*"].to_h { |path| [path, File.binread(path)] }
      saved.each_key { |path| File.delete(path) if lost && path.match?(lost) }
      builds = File.readlines("calls").size
      _, err, status = run.call("save","mysql",twice,["--link-flags=-lz",*files])
      raise "written twice" unless status.exitstatus == 2 && err.strip == "spec program already exists" && File.readlines("calls").size == builds
      saved.each { |path, bytes| File.binwrite(path, bytes); File.chmod(0o755, path) }
    end
    # Input that is refused before anything is built.
    FileUtils.mkdir_p("spec/cases/deep")
    File.write("spec/cases/plain.cr", "")
    File.write("other_spec.cr", "")
    File.write("spec/a b_spec.cr", "")
    builds = File.readlines("calls").size
    {
      "invalid spec program mode" => [["unknown","mysql"], ["","mysql"]],
      "invalid spec adapter" => [["check","oracle"], ["save","MYSQL"], ["check",""]],
      "invalid spec group" => [["check","pg",{},[]], ["save","pg",{},["--link-flags=-lz"]], ["check","pg",{},["spec/cases/gone_spec.cr"]],
                               ["check","pg",{},["spec/cases/plain.cr"]], ["check","pg",{},["other_spec.cr"]],
                               ["check","pg",{},["spec/a b_spec.cr"]], ["check","pg",{},["spec/cases/deep/../a_spec.cr"]],
                               ["check","pg",{},[files[0],"spec/cases/gone_spec.cr"]]],
      "missing program directory" => [["save","pg",{"SPEC_GROUP_PROGRAM_DIR"=>""}]],
    }.each do |reason, calls|
      calls.each do |call|
        out, err, status = run.call(*call)
        raise "#{call}: #{err}" unless status.exitstatus == 2 && err.strip == reason && out.empty?
      end
    end
    raise "built a refused group" unless File.readlines("calls").size == builds
    ["spec/cases/deep", "spec/cases/plain.cr", "other_spec.cr", "spec/a b_spec.cr"].each { |path| FileUtils.rm_r(path) }
    raise unless run.call("reuse","mysql",{"FAIL_SPEC"=>"1"}).last.exitstatus == 9
    File.write(files.last, "# changed source\n")
    bad_copy.call("mysql",files)
    File.write(files.last, "# fixture\n")
    file = Dir["scratch/*.bin"].fetch(0)
    File.open(file,"a") { |f| f << "changed" }
    bad_copy.call("mysql",files)
    raise if run.call("save","pg",{"FAIL_BUILD"=>"1"}).last.success?
    %w[sqlite mysql pg].each { |db| raise unless run.call("check",db).last.success? }
    raise unless File.readlines("calls",chomp:true).last(3) == ["sqlite true 2","mysql true 2","pg true 2"]
    raise if run.call("check","pg",{"FAIL_BUILD"=>"1"}).last.success?
    raise if run.call("check","pg",{},[]).last.success?
    raise if run.call("unknown","mysql").last.success?

    # The existing grouping runner owns temporary files and retry splits.
    group = lambda do |mode, extra = {}|
      env={"CRYSTAL"=>"./compiler", "SPEC_GROUP_INCREMENTAL"=>"0", "SPEC_GROUP_LINK_FLAGS"=>"",
           "SPEC_GROUP_PROGRAM"=>mode,"SPEC_GROUP_PROGRAM_DIR"=>File.join(dir,"group-bin"),"SERVER"=>mode}
      Open3.capture3(env.merge(extra),"bash","scripts/spec-groups.sh","mysql")
    end
    Dir.mkdir("group-bin")
    raise unless group.call("save").last.success?
    raise unless group.call("reuse").last.success?
    out, _, status = group.call("reuse", "LEAVE"=>"1")
    raise "leftover passed" unless !status.success? && out.include?("left in the temp folder")

    # Simulate an earlier split at the two-file boundary. Check that the
    # matching child programs each run once, including the second one.
    split = File.join(dir,"group-bin","split-spec_cases")
    File.write(split,"")
    before = File.readlines("executions").size
    raise "missing children accepted" if group.call("reuse").last.success?
    files.each do |path|
      result=run.call("save","mysql",{"SPEC_GROUP_PROGRAM_DIR"=>File.join(dir,"group-bin")},[path])
      raise result[1] unless result.last.success?
    end
    raise "children did not run" unless group.call("reuse").last.success?
    raise unless File.readlines("executions",chomp:true).drop(before) == %w[save save reuse reuse]
    File.unlink(split)
    raise "ordinary replay lost" unless group.call("reuse").last.success?
  end
end
puts "Spec program identity, type checks, failures and cleanup passed"
