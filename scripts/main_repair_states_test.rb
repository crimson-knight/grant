# frozen_string_literal: true

# Compare the last published status with a new calculation for every open
# head. Each element has an identity, a closing reference and a commit.
require_relative "main_repair"

class PublicationHistory < MainRepair::GitHub
  attr_accessor :rows, :partial, :outage
  attr_reader :saved, :writes

  def initialize(saved = {})
    @saved = saved.dup
    @writes = []
  end

  def self.sha(item)
    ((item & 7) + 1).to_s(16).rjust(40, "0")
  end

  def request(*arguments)
    raise "read" unless arguments.first == "graphql"

    nodes = rows.map do |item|
      sha = PublicationHistory.sha(item)
      record = { "oid" => sha, "status" => { "context" => saved[sha] } }
      number = (item.even? ^ (item & 8 != 0)) ? 42 : 99
      ref = { "number" => number, "repository" => { "nameWithOwner" => MainRepair::REPO } }
      { "headRefOid" => sha, "commits" => { "nodes" => [{ "commit" => record }] },
        "closingIssuesReferences" => { "totalCount" => 1, "nodes" => [ref] } }
    end
    page = { "nodes" => nodes, "pageInfo" => { "hasNextPage" => !!partial, "endCursor" => "p" } }
    [{ "data" => { "repository" => { "pullRequests" => page } } }]
  end

  def incidents
    raise MainRepair::Unreadable if outage

    [42]
  end

  def matrix(sha)
    [{ "head_sha" => sha, "name" => MainRepair::MATRIX, "app" => { "slug" => "github-actions" },
       "status" => "completed", "conclusion" => "success" }]
  end

  def publish(sha, state, description)
    writes << sha
    saved[sha] = { "state" => state.upcase, "description" => description }
  end

  def compute(items)
    self.rows = items
    MainRepair.new(self).refresh("success")
  end
end

def changes(items)
  positions = items.each_index.to_a
  missing = [0, 1, 2, 3] - items.map { |item| item & 3 }
  missing.each do |new_item|
    (0..items.size).each { |at| yield :add, items.dup.insert(at, new_item) }
  end
  positions.each do |i|
    rest = items.dup
    prior = rest.delete_at(i)
    yield :remove, rest
    yield :rename, rest.dup.insert(i, prior ^ 4)
    yield :replace, rest.dup.insert(i, prior ^ 8)
    missing.each { |id| yield :replace, rest.dup.insert(i, id) }
    (positions - [i]).each { |j| yield :move, rest.dup.insert(j, prior) }
  end
  items.permutation { |row| yield :reorder, row if row != items }
end

def compare(saved, items)
  fresh = PublicationHistory.new
  fresh.compute(items)
  old = PublicationHistory.new(saved)
  old.compute(items)
  active = items.map { |item| PublicationHistory.sha(item) }
  unless old.saved.slice(*active) == fresh.saved
    raise "rule broken (fresh decision matches saved status): stale #{items}"
  end

  expected = active.select { |sha| saved[sha] != fresh.saved.fetch(sha) }
  unless old.writes == expected && old.saved == saved.merge(fresh.saved)
    raise "rule broken (exact writes and untouched absent heads): wrong writes #{items}"
  end

  old.saved
end

initial = (0..4).flat_map { |n| [0, 1, 2, 3].permutation(n).to_a }
raise "space" unless initial.size == 65

edits = Hash.new(0)
pairs = Hash.new(0)
output = $stdout
begin
  $stdout = File.open(File::NULL, "w")
  initial.rotate(1).each do |before|
    saved = compare({}, before)
    compare(saved, before)
    changes(before) do |kind, during|
      changed = compare(saved, during)
      edits[kind] += 1
      changes(during) do |second, after|
        final = compare(changed, after)
        compare(final, before)
        pairs[[kind, second]] += 1
      end
    end
    # A partial read must fail before changing even the first saved head.
    partial = PublicationHistory.new(saved)
    partial.partial = true
    begin
      partial.compute(before.map { |item| item ^ 8 })
      raise "rule broken (refuse partial page chain): published from an incomplete page chain"
    rescue MainRepair::Unreadable => error
      unless error.message == "Cannot read open main pull requests" &&
             partial.writes.empty? && partial.saved == saved
        raise "rule broken (refuse partial page chain): #{error.message}"
      end
    end
    failed = PublicationHistory.new(saved)
    failed.outage = true
    begin
      failed.compute(before)
      raise "rule broken (fail closed on incident outage): silent incident outage"
    rescue MainRepair::Unreadable => error
      unless error.message == "Cannot read main-red issues" &&
             failed.saved.values.all? { |v| v == { "state" => "FAILURE", "description" => "Cannot read main-red issues" } }
        raise "rule broken (fail closed on incident outage): #{error.message}"
      end
    end
    compare(failed.saved, before)
    compare(saved.transform_values { nil }, before)
  end
ensure
  $stdout.close
  $stdout = output
end
raise "missing edit" unless edits.size == 6 && pairs.size == 36

puts "PASS 65 initial lists, #{edits.values.sum} edits #{edits}, #{pairs.values.sum} pairs covering all 36 orders"
puts "PASS partial snapshot, unknown decisions, missing saved status and recovery on 65 lists"
