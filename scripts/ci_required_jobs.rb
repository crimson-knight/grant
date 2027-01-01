# frozen_string_literal: true

require "json"
require "open3"
require_relative "ci_matrix"

# A reusable workflow may report success even if a matrix leg was skipped.
# Check the named jobs and the steps shared by multiple database versions.
module RequiredJobs
  SUMMARY = "Required test matrix"
  LINKS = ["Check that the default path links no GMP", "Check that Grant links no libz",
           "Check that a Grant app on Grant's SQLite engine links no libsqlite3",
           "Check that Grant apps link no PCRE2"].freeze

  def self.expected(outputs, full)
    selected = CIMatrix::ALL.select do |key|
      value = outputs[key.to_s]
      raise ArgumentError, "invalid selection for #{key}" unless %w[true false].include?(value)
      raise ArgumentError, "full run omitted #{key}" if full && value != "true"
      value == "true"
    end
    jobs = ["selection", "formatting", "amber-lsp lint", "regex-on-mica", "windows-type-check",
            "preview-mt health monitor specs", "windows-engine"].product([[]]).to_h
    jobs["link-checks"] = LINKS
    %w[sqlite mysql pg].each do |db|
      jobs["minimum-crystal / Type-check spec groups on the Crystal floor (#{db})"] = ["Type-check every database group"]
    end
    mysql = selected.include?(:mysql)
    pg = selected.include?(:pg)
    if selected.include?(:coverage)
      jobs["coverage / Coverage scripts"] = []
      jobs["coverage / Line coverage (kcov, Linux)"] = ["Merge the shares and check the floor"]
    end
    (1..6).each do |i|
      jobs["sqlite-engine-spec (1.21.0, #{i}/6)"] = ["Run tests on Grant's engine"]
      jobs["sqlite-spec (1.21.0, #{i}/6)"] = ["Run tests"] if selected.include?(:sqlite)
      jobs["minimum-crystal / minimum-crystal (#{i}/6)"] = ["Run tests"] if selected.include?(:minimum)
      jobs["coverage / Coverage share #{i}/6"] = ["Measure the share"] if selected.include?(:coverage)
      jobs["mysql-spec (MySQL 9.7.4#{mysql ? ' + 8.4.13' : ''}, #{i}/6)"] =
        ["Run the newest MySQL suite"] + (mysql ? ["Verify and run the same programs on the older MySQL server"] : [])
      jobs["psql-spec (PostgreSQL 19.0#{pg ? ' + 17.12' : ''}, #{i}/6)"] =
        ["Run the newest PostgreSQL suite"] + (pg ? ["Verify and run the same programs on the older PostgreSQL server"] : [])
    end
    jobs
  end

  def self.problem(rows)
    return "missing" if rows.empty?
    return "ambiguous" if rows.length > 1
    row = rows.first
    return row["status"] || "unknown" unless row["status"] == "completed"
    row["conclusion"] || "unknown" unless row["conclusion"] == "success"
  end

  def self.gaps(outputs, full, results)
    jobs = results.group_by { |r| r.fetch("name").delete_prefix("full-matrix / ") }
    errors = []
    expected(outputs, full).each do |name, required|
      rows = jobs.fetch(name, [])
      if reason = problem(rows)
        errors << "#{name}: #{reason}"
        next
      end
      steps = Array(rows.first["steps"]).group_by { |s| s.fetch("name") }
      required.each do |step|
        reason = problem(steps.fetch(step, []))
        errors << "#{name} / #{step}: #{reason}" if reason
      end
    end
    errors
  end
end

if $PROGRAM_NAME == __FILE__
  outputs = JSON.parse(ENV.fetch("SELECTION"))
  full = ENV["GITHUB_EVENT_NAME"] != "pull_request"
  path = "repos/#{ENV.fetch('GITHUB_REPOSITORY')}/actions/runs/#{ENV.fetch('GITHUB_RUN_ID')}/jobs?filter=latest&per_page=100"
  out, status = Open3.capture2("gh", "api", "--paginate", path, "--jq", ".jobs[] | @json")
  abort "cannot read this workflow's jobs" unless status.success?
  results = out.lines.map { |line| JSON.parse(line) }
  begin
    errors = RequiredJobs.gaps(outputs, full, results)
  rescue ArgumentError => error
    abort error.message
  end
  abort errors.join("\n") unless errors.empty?
  puts "All #{RequiredJobs.expected(outputs, full).size} required jobs passed"
  File.open(ENV.fetch("GITHUB_OUTPUT"), "a") { |file| file.puts "verified=true" }
end
