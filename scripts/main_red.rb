# frozen_string_literal: true

require "json"
require "open3"

# Pushes and scheduled runs can finish out of order. A newer main commit
# supersedes a failure only after its full suite has actually passed.
module MainRed
  def self.eligible?(source, branch, repo, source_repo, sha)
    %w[push schedule].include?(source) && branch == "main" && repo == source_repo &&
      sha.match?(/\A[0-9a-f]{40}\z/)
  end

  class GitHub
    def request(method, path, data = nil)
      args = ["gh", "api", "-X", method, "repos/#{ENV.fetch('GITHUB_REPOSITORY')}/#{path}"]
      if data
        args.concat(["--input", "-"])
      else
        args.concat(["--paginate", "--jq", "(if type == \"array\" then .[] else (.jobs // .workflow_runs)[] end) | @json"])
      end
      out, err, status = Open3.capture3(*args, stdin_data: data ? JSON.generate(data) : "")
      abort "GitHub #{method} #{path} failed: #{err}" unless status.success?
      out.lines.map { |line| JSON.parse(line) } unless data
    end

    def newer(sha, current)
      # The trusted reporter checkout has main's history. A missing commit
      # gives no proof of a newer pass, so conservatively keep the failure.
      out, status = Open3.capture2("git", "rev-list", "--first-parent", current, err: File::NULL)
      return [] unless status.success?
      commits = out.lines.map(&:strip)
      index = commits.index(sha)
      index ? commits.take(index) : []
    end
  end

  def self.superseded?(api, sha, current)
    later = api.newer(sha, current)
    return false if later.empty?
    runs = api.request("GET", "actions/workflows/spec.yml/runs?branch=main&status=success&per_page=100")
    runs.any? do |run|
      next unless later.include?(run["head_sha"]) && run["head_branch"] == "main" &&
                  %w[push schedule].include?(run["event"]) && run["conclusion"] == "success"
      api.request("GET", "actions/runs/#{run.fetch('id')}/jobs?filter=latest&per_page=100").any? do |job|
        job["name"] == "Required test matrix" && job["conclusion"] == "success"
      end
    end
  end

  def self.report(api, repo, sha, id, result, current: sha, attempt: nil)
    # A run can also end before its jobs start, or at its time limit.
    return unless %w[success failure startup_failure timed_out].include?(result)
    return if sha != current && (result == "success" || superseded?(api, sha, current))
    issue = api.request("GET", "issues?state=open&labels=main-red&per_page=100").find { |r| !r["pull_request"] }
    link = "https://github.com/#{repo}/actions/runs/#{id}"
    if result == "success"
      if issue
        api.request("PATCH", "issues/#{issue.fetch('number')}", "state" => "closed")
        puts "Full main run passed at #{sha}. Closed #{issue['html_url']}"
      end
      return
    end

    endpoint = attempt ? "attempts/#{attempt}/jobs?" : "jobs?filter=latest&"
    jobs = api.request("GET", "actions/runs/#{id}/#{endpoint}per_page=100")
    # GitHub records a job that reached its time limit as cancelled. The probe
    # below the Crystal floor is informational.
    names = jobs.select { |job| %w[failure timed_out action_required cancelled].include?(job["conclusion"]) }
    names.reject! { |job| job["name"] == "below-minimum" }
    names = [{"name"=>"spec workflow (failed before a job reported)"}] if names.empty?
    body = "Commit "+sha+"\n\n[Full run](#{link})\n\n"+names.map { |job| "- "+job.fetch("name") }.join("\n")
    if issue
      api.request("POST", "issues/#{issue.fetch('number')}/comments", "body" => body)
    else
      unless api.request("GET", "labels?per_page=100").any? { |label| label["name"] == "main-red" }
        api.request("POST", "labels", "name" => "main-red", "color" => "b60205")
      end
      api.request("POST", "issues", "title"=>"Full test run failed on main", "body"=>body,
                  "labels"=>["main-red"], "assignees"=>[repo.split("/").first])
    end
  end
end

if $PROGRAM_NAME == __FILE__
  repo = ENV.fetch("GITHUB_REPOSITORY")
  sha = ENV.fetch("SOURCE_SHA")
  exit unless MainRed.eligible?(ENV["SOURCE_EVENT"], ENV["SOURCE_BRANCH"], repo, ENV["SOURCE_REPO"], sha)
  current, status = Open3.capture2("gh", "api", "repos/#{repo}/commits/main", "--jq", ".sha")
  abort "cannot confirm the main head" unless status.success? && !current.strip.empty?
  MainRed.report(MainRed::GitHub.new, repo, sha, ENV.fetch("SOURCE_ID"), ENV.fetch("FULL_RESULT"),
                 current: current.strip, attempt: ENV.fetch("SOURCE_ATTEMPT"))
end
