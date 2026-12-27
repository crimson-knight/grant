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

check(CoverageShares.position("1/1") == [0,1], "first position")
check(CoverageShares.position("999/999") == [998,999], "last position")
[nil, "", "1/0", "0/1", "2/1", "1/1000", "01/6", "2/6 "].each do |input|
  refuse("expected K/N with 1 <= K <= N <= 999") { CoverageShares.position(input) }
end
a,b,c,d = %w[spec/a_spec.cr spec/b_spec.cr spec/c_spec.cr spec/d_spec.cr]
table = ["1\t#{a}","2700\t#{b}","8\t#{c} #{d}","9\t#{d} #{c}"]
plan = CoverageShares.new(table)
check(plan.seconds(a) == 1 && plan.seconds(b) == 2700, "timing endpoints")
check(plan.seconds("#{c} #{d}") == 8 && plan.seconds("#{d} #{c}") == 9, "ordered groups keep their own costs")
check(plan.seconds(c) == 1351 && plan.seconds("#{a} #{b}") == 9, "median for a new group of known size")
check(plan.seconds("#{a} #{b} #{c}") == 9, "median for a new size")
[[],[""],["0\t#{a}"],["2701\t#{a}"],["01\t#{a}"],["-1\t#{a}"],["1.0\t#{a}"],["1"],["1\t"],
 ["1\t../src/a.cr"],["1\tspec/../a_spec.cr"],["1\t#{a}\t#{b}"],["1\t#{a}  #{b}"]].each do |lines|
  refuse("invalid timing row 1") { CoverageShares.new(lines) }
end
refuse("invalid timing row 2") { CoverageShares.new([table.first,table.first]) }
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

# Reproduce the scheduling comparison from the public profile. The groups
# are fixed here only. The real input always comes from spec-groups.sh.
rows = File.readlines(CoverageShares::PROFILE, chomp: true)
recorded = rows.map { |row| row.split("\t",2).last }
snapshot = CoverageShares.new(rows)
schedule = snapshot.distribute(recorded,6)
check(schedule.flatten.sort == recorded.sort, "preserve all recorded groups")
totals = schedule.map { |part| part.sum { |group| snapshot.seconds(group) } }
check(totals.max < 1714, "beat the longest original coverage share")
puts "PASS #{recorded.size} groups, six estimated loads #{totals.join(" ")} seconds"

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
  File.write(timing,"0\t#{memberships[0]}\n")
  run.call({}, %w[--share 1/2], 64, "coverage-groups: invalid timing row 1")
  File.unlink(timing)
  run.call({}, %w[--share 1/2], 64, "coverage-groups: cannot read coverage timings or groups")
  run.call({}, [], 0, memberships.join("\n"))
end
puts "PASS actual coverage entry point, explicit weights, malformed and missing timing profile"
