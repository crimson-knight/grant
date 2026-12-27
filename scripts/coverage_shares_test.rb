# frozen_string_literal: true

require "open3"
require "tmpdir"
require "fileutils"
require_relative "coverage_shares"

def check(condition, rule)
  raise rule unless condition
end

def refuse(reason)
  yield
  raise "accepted: #{reason}"
rescue CoverageShares::Invalid => error
  check(error.message == reason, "expected #{reason}, got #{error.message}")
end

invalid_byte = "\xFF".b.force_encoding(Encoding::UTF_8)
check(CoverageShares.position("1/1".b) == [0,1], "binary first position")
check(CoverageShares.position("1/1") == [0,1], "first position")
check(CoverageShares.position("999/999") == [998,999], "last position")
[nil, 1, "", "1/0", "0/1", "2/1", "1/1000", "01/6", "2/6 ", invalid_byte, invalid_byte.b].each do |input|
  refuse("expected K/N with 1 <= K <= N <= 999") { CoverageShares.position(input) }
end
a,b,c,d = %w[spec/a_spec.cr spec/b_spec.cr spec/c_spec.cr spec/d_spec.cr]
only = CoverageShares.new(["7\t#{a}".b])
check(only.seconds(a) == 7, "a single timing row is valid")
check(only.seconds(b) == 7 && only.seconds("#{a} #{b}") == 7, "both singleton medians")
check(only.distribute([b,a],2) == [[a],[b]], "one-row distribution")
odd = CoverageShares.new(["100\t#{a}", "1\t#{b}", "10\t#{c}", "2000\t#{a} #{c}", "1000\t#{b} #{c}"])
check(odd.seconds(d) == 10, "odd size median uses the middle of 1, 10, 100")
check(odd.seconds("#{a} #{b} #{d}") == 100, "odd overall median differs from the size median")
check(odd.distribute([a,d,b,c],2) == [[a],[c,d,b]], "odd fallback participates in assignment")
table = ["1\t#{a}","2700\t#{b}","8\t#{c} #{d}","9\t#{d} #{c}"]
plan = CoverageShares.new(table)
check(plan.seconds(a) == 1 && plan.seconds(b) == 2700, "timing endpoints")
check(plan.seconds("#{c} #{d}") == 8 && plan.seconds("#{d} #{c}") == 9, "ordered groups keep their own costs")
check(plan.seconds(c) == 1351 && plan.seconds("#{a} #{b}") == 9, "median for a new group of known size")
check(plan.seconds("#{a} #{b} #{c}") == 9, "median for a new size")
[nil,[],[nil],[1],[""],["0\t#{a}"],["2701\t#{a}"],["01\t#{a}"],["-1\t#{a}"],["1.0\t#{a}"],["1"],["1\t"],
 [invalid_byte + "\t#{a}"], ["10\t#{a}" + invalid_byte], ["10\t#{a}".b + invalid_byte.b],
 ["1\t../src/a.cr"],["1\tspec/../a_spec.cr"],["1\t#{a}\t#{b}"],["1\t#{a}  #{b}"]].each do |lines|
  refuse("invalid timing row 1") { CoverageShares.new(lines) }
end
refuse("invalid timing row 2") { CoverageShares.new([table.first,table.first]) }
refuse("invalid timing row 2") { CoverageShares.new([table.first, invalid_byte]) }
refuse("invalid coverage group") { plan.distribute(nil, 1) }
[nil, 1, "", " ", "\t", "\u00a0", "#{a}\0", "#{a}\r", "#{a}\n#{b}", invalid_byte, invalid_byte.b].each do |bad|
  refuse("invalid coverage group") { plan.seconds(bad) }
  refuse("invalid coverage group") { plan.distribute([a,bad], 2) }
end
non_ascii = "spec/caf\u00e9_spec.cr"
binary = non_ascii.b.freeze
check(plan.distribute([binary],1) == [[non_ascii]], "valid UTF-8 bytes in a binary label")
check(binary.encoding == Encoding::BINARY, "keep the caller's encoding")
refuse("duplicate coverage group") { plan.distribute([binary,non_ascii],2) }
[nil, -1, 0, 1000, "6"].each { |n| refuse("expected 1 to 999 shares") { plan.distribute([a], n) } }
refuse("duplicate coverage group") { plan.distribute([a,a], 2) }
check(plan.distribute([],1) == [[]] && plan.distribute([a],999).last.empty?, "empty and excess shares stay empty")
check(plan.distribute([d,c,a,b],2)==[[b,a],[c,d]], "heaviest first then group text and lowest load")
check(plan.distribute([d,c],2)==[[c],[d]], "equal loads go to the lower share")
puts "PASS share bounds, timing bounds, malformed rows, unknown sizes and ties"

# Walk live listings, including groups that have the same size but different
# paths. The reference starts with empty bins and totals them afresh per move.
def edits(items)
  unused = [0,1,2,3] - items.map { |id| id & 3 }
  unused.each { |id| (0..items.size).each { |i| yield :add, items.dup.insert(i,id) } }
  items.each_index do |i|
    rest = items.dup
    item = rest.delete_at(i)
    yield :remove, rest
    yield :replace, rest.dup.insert(i,item ^ 16)
    yield :rename, rest.dup.insert(i,item ^ 4)
    yield :move, rest.dup.insert(i,item ^ 8)
    unused.each { |id| yield :replace, rest.dup.insert(i,id) }
  end
  items.permutation { |list| yield :reorder, list if items != list }
end

paths = (0...32).map do |value|
  name = ("a".ord + (value & 3)).chr
  path = "spec/#{value & 8 == 0 ? "" : "sub/"}#{name}#{value & 4 == 0 ? "" : "_next"}_spec.cr"
  value & 16 == 0 ? path : "#{path} spec/#{name}_other_spec.cr"
end
weights = [41,7,19,31]
profile = weights.each_with_index.map { |seconds, i| "#{seconds}\t#{paths[i]}" }
scheduler = CoverageShares.new(profile)
fresh = {}
verify = lambda do |ids|
  groups = paths.values_at(*ids)
  desired = fresh[ids] ||= begin
    bins = Array.new(3) { [] }
    cost = ->(id) { weights.fetch(id,25) }
    ids.sort_by { |id| [-cost.call(id),paths[id]] }.each do |id|
      destination = bins.each_index.min_by { |i| [bins[i].sum { |key| cost.call(key) },i] }
      bins[destination] << id
    end
    bins.map { |bin| paths.values_at(*bin) }
  end
  actual = scheduler.distribute(groups,3)
  check(actual == desired && actual.flatten.sort == groups.sort, "each current program must appear once on its lightest share")
end
starts = (0..4).flat_map { |n| [0,1,2,3].permutation(n).to_a }
kinds, pairs = Hash.new(0), Hash.new(0)
starts.each do |before|
  verify.call(before)
  edits(before) do |first,during|
    kinds[first] += 1
    verify.call(during)
    edits(during) do |second,after|
      pairs[[first,second]] += 1
      verify.call(after)
      verify.call(during)
    end
    verify.call(before)
  end
end
check(starts.size == 65 && kinds.size == 6 && pairs.size == 36, "every single and paired change")
puts "PASS #{starts.size} starts, #{kinds.values.sum} edits, #{pairs.values.sum} pairs, #{pairs.size} orders"

# Reconstruct the original spec-groups.sh assignment from the same profile.
# Directories with multiple chunks use the literal dir#n tie breaker.
def original_shares(recorded)
  weighted = []
  recorded.sort.group_by { |group| File.dirname(group.split.first) }.each do |dir, groups|
    groups.each_with_index do |group, index|
      label = groups.size == 1 ? dir : "#{dir}##{index+1}"
      weight = 4 + group.split.size * (dir == "spec/grant/associations" ? 3 : 1)
      weighted << [-weight, label, group]
    end
  end
  bins = Array.new(6) { [] }
  loads = Array.new(6, 0)
  weighted.sort.each do |negative, _, group|
    dest = loads.index(loads.min)
    bins[dest] << group
    loads[dest] -= negative
  end
  bins
end

rows = File.readlines(CoverageShares::PROFILE, chomp: true)
recorded = rows.map { |row| row.split("\t",2).last }
snapshot = CoverageShares.new(rows)
schedule = snapshot.distribute(recorded,6)
check(schedule.flatten.sort == recorded.sort, "preserve all recorded groups")
totals = schedule.map { |part| part.sum { |group| snapshot.seconds(group) } }
old = original_shares(recorded)
check(old.flatten.sort == recorded.sort, "the same measured groups in the original plan")
baseline = old.map { |part| part.sum { |group| snapshot.seconds(group) } }
check(totals.max < baseline.max, "beat the longest original coverage share")
puts "PASS #{recorded.size} groups, original #{baseline.join(" ")}, six estimated loads #{totals.join(" ")} seconds"

# The public entry point must actually use timings. The old file-count plan
# gives every row in this example the same weight.
Dir.mktmpdir do |root|
  dir = File.join(root,"scripts")
  Dir.mkdir(dir)
  %w[coverage-groups.sh spec-groups.sh coverage_shares.rb].each do |name|
    FileUtils.cp(File.join(__dir__,name),dir)
  end
  memberships = %w[a b c].map do |name|
    FileUtils.mkdir_p(File.join(root,"spec",name))
    file = "spec/#{name}/one_spec.cr"
    File.write(File.join(root,file),"")
    file
  end
  timing = File.join(dir,"coverage-seconds.tsv")
  File.write(timing, memberships.zip([1,10,2]).map { |file,n| "#{n}\t#{file}" }.join("\n")+"\n")
  run = lambda do |env, args, code, output|
    out, status = Open3.capture2e({"SPEC_GROUP_WEIGHTS"=>nil}.merge(env),"bash","scripts/coverage-groups.sh",*args,chdir:root)
    check(status.exitstatus == code && out == output+"\n", "share route #{args.inspect}: expected #{code} #{output.inspect}, got #{status.exitstatus} #{out.inspect}")
  end
  run.call({}, %w[--share 1/2], 0, memberships[1])
  run.call({}, %w[--share 2/2], 0, [memberships[2],memberships[0]].join("\n"))
  run.call({}, [], 0, memberships.join("\n"))
  run.call({"SPEC_GROUP_WEIGHTS"=>"spec/a=10"}, %w[--share 1/2], 0, memberships[0])
  direct = lambda do |argument, input, reason|
    out, err, status = Open3.capture3("ruby", "--disable-gems", "scripts/coverage_shares.rb",
                                      argument, stdin_data: input, chdir: root)
    check(status.exitstatus == 64 && out.empty? && err == "coverage-groups: #{reason}\n",
          "direct refusal #{reason}: #{[status.exitstatus, out, err].inspect}")
  end
  direct.call("1/2".b + invalid_byte.b, a, "expected K/N with 1 <= K <= N <= 999")
  ["\n", " \t\n", "#{a}\n".b + invalid_byte.b + "\n"].each do |input|
    direct.call("1/2", input, "invalid coverage group")
  end
  File.binwrite(timing, "10\t#{memberships[0]}".b + invalid_byte.b + "\n")
  run.call({}, %w[--share 1/2], 64, "coverage-groups: invalid timing row 1")
  direct.call("1/2", a, "invalid timing row 1")
  File.write(timing,"0\t#{memberships[0]}\n")
  run.call({}, %w[--share 1/2], 64, "coverage-groups: invalid timing row 1")
  File.unlink(timing)
  run.call({}, %w[--share 1/2], 64, "coverage-groups: cannot read coverage timings or groups")
  run.call({}, [], 0, memberships.join("\n"))
end
puts "PASS actual coverage entry point, explicit weights, malformed and missing timing profile"
