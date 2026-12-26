# frozen_string_literal: true

require "json"
require "open3"

# Commit statuses attach to a SHA. Recompute each distinct open main head
# from the current issue and PR lists, even for events delivered out of order.
class MainRepair
  REPO = "crimson-knight/grant"
  CONTEXT = "Main branch repair"
  MATRIX = "Required test matrix"
  class Unreadable < StandardError; end

  class GitHub
    # GitHub resolves closing references. A manually linked issue or a
    # mention in prose does not qualify a pull request as the repair.
    QUERY = <<~'QUERY'
      query($endCursor: String) {
        repository(owner:"crimson-knight", name:"grant") {
          pullRequests(states:OPEN, baseRefName:"main", first:100, after:$endCursor) {
            pageInfo { hasNextPage endCursor }
            nodes {
              number headRefOid
              closingIssuesReferences(first:2, excludeUserLinked:true) {
                totalCount nodes { number repository { nameWithOwner } }
              }
              commits(last:1) {
                nodes { commit { oid status { context(name:"Main branch repair") { state description } } } }
              }
            }
          }
        }
      }
    QUERY

    def request(*args)
      text, _, status = Open3.capture3("gh", "api", *args)
      raise Unreadable unless status.success?
      JSON.parse(text)
    rescue JSON::ParserError, SystemCallError
      raise Unreadable
    end

    def pages(*args)
      pages = request(*args, "--paginate", "--slurp")
      raise Unreadable unless pages.is_a?(Array) && !pages.empty?
      pages
    end

    def pulls
      pages("graphql","-f","query=#{QUERY}").flat_map do |page|
        raise Unreadable if page["errors"]
        page.fetch("data").fetch("repository").fetch("pullRequests").fetch("nodes").map do |pr|
          commit = pr.fetch("commits").fetch("nodes").fetch(0).fetch("commit")
          sha = pr.fetch("headRefOid")
          raise Unreadable unless sha.match?(/\A[0-9a-f]{40}\z/) && commit.fetch("oid") == sha
          [sha,pr["closingIssuesReferences"],commit.dig("status","context")]
        end
      end
    end

    def incidents
      pages("repos/#{REPO}/issues?state=open&labels=main-red&per_page=100").flat_map do |page|
        raise Unreadable unless page.is_a?(Array)
        page.map do |issue|
          raise Unreadable unless issue.is_a?(Hash)
          next if issue["pull_request"]
          number = issue["number"]
          raise Unreadable unless number.is_a?(Integer) && number.positive?
          number
        end.compact
      end.uniq.sort
    end

    def matrix(sha)
      data = pages("repos/#{REPO}/commits/#{sha}/check-runs?check_name=Required%20test%20matrix&filter=latest&per_page=100")
      rows = data.flat_map do |p|
        raise Unreadable unless p.is_a?(Hash) && p["check_runs"].is_a?(Array)
        p["check_runs"]
      end
      raise Unreadable unless data.all? { |p| p["total_count"] == rows.size }
      rows
    end

    def publish(sha, state, description)
      request("--method","POST","repos/#{REPO}/statuses/#{sha}",
              "-f","context=#{CONTEXT}","-f","state=#{state}","-f","description=#{description}")
    end
  end

  def initialize(api)
    @api = api
  end

  def refresh(report)
    pulls = @api.pulls.group_by(&:first)
    incidents = begin
      @api.incidents
    rescue Unreadable
      nil
    end
    failed = []
    pulls.each do |sha, heads|
      state, message = decide(report, incidents, sha, heads)
      previous = heads.first.last
      next if previous && previous["state"] == state.upcase && previous["description"] == message
      begin
        @api.publish(sha, state, message)
        puts "#{sha} #{state}: #{message}"
      rescue Unreadable
        failed << sha
      end
    end
    raise Unreadable, "Cannot write #{CONTEXT} on #{failed.join(', ')}" unless failed.empty?
    raise Unreadable, "Cannot read main-red issues" unless incidents
  end

  private

  def decide(report, incidents, sha, heads)
    return ["failure","Cannot read main-red issues"] unless incidents
    return ["failure","Main test report did not finish"] unless %w[success skipped].include?(report)
    return ["success","No open main-red incident"] if incidents.empty?
    number = incidents.first
    return ["failure","Multiple main-red issues: ##{number}, ##{incidents[1]}"] if incidents.size > 1

    refs = heads.first[1]
    expected = {"totalCount"=>1,"nodes"=>[{"number"=>number,"repository"=>{"nameWithOwner"=>REPO}}]}
    unless heads.size == 1 && refs == expected
      return ["failure","Only a verified repair of main-red ##{number} may merge"]
    end

    checks = @api.matrix(sha)
    job = checks.first
    if checks.size == 1 && job.is_a?(Hash) && job["name"] == MATRIX && job["head_sha"] == sha &&
       job["status"] == "completed" && job["conclusion"] == "success" &&
       job["app"].is_a?(Hash) && job["app"]["slug"] == "github-actions"
      ["success","Verified repair of main-red ##{number}"]
    else
      ["failure","main-red ##{number} needs one successful #{MATRIX} on this head"]
    end
  rescue Unreadable
    ["failure","Cannot read #{MATRIX} for main-red ##{number}"]
  end
end

if $PROGRAM_NAME == __FILE__
  abort "expected the Grant default branch" unless ENV["GITHUB_REPOSITORY"] == MainRepair::REPO &&
                                                 ENV["GITHUB_REF"] == "refs/heads/main"
  MainRepair.new(MainRepair::GitHub.new).refresh(ENV.fetch("REPORT_RESULT"))
end
