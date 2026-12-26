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
      text, err, status = Open3.capture3("gh", "api", *args)
      unless status.success?
        # Keep the diagnostic in the workflow log. Public statuses retain
        # their fixed descriptions even when the service returns a long error.
        detail = err.scrub.lines.first.to_s.strip[0, 240]
        warn "gh api failed (#{status.exitstatus || "signal"}): #{detail}"
        raise Unreadable
      end
      JSON.parse(text)
    rescue JSON::ParserError
      raise Unreadable
    rescue SystemCallError => error
      warn "gh api unavailable: #{error.class}"
      raise Unreadable
    end

    def pages(*args)
      pages = request(*args, "--paginate", "--slurp")
      raise Unreadable unless pages.is_a?(Array) && !pages.empty?
      pages
    end

    def pulls
      result = pages("graphql","-f","query=#{QUERY}")
      result.each_with_index.flat_map do |page, index|
        raise Unreadable unless page.is_a?(Hash) && !page["errors"]
        list = page.dig("data", "repository", "pullRequests")
        raise Unreadable unless list.is_a?(Hash) && list["nodes"].is_a?(Array)
        info = list["pageInfo"]
        more = index + 1 < result.size
        raise Unreadable unless info.is_a?(Hash) && info["hasNextPage"] == more
        if more
          cursor = info["endCursor"]
          raise Unreadable unless cursor.is_a?(String) && !cursor.empty?
        end
        list["nodes"].map { |pr| pull_record(pr) }
      end
    rescue Unreadable, TypeError
      raise Unreadable, "Cannot read open main pull requests"
    end

    def pull_record(pr)
      raise Unreadable unless pr.is_a?(Hash)
      sha = pr["headRefOid"]
      nodes = pr.dig("commits", "nodes")
      raise Unreadable unless nodes.is_a?(Array) && nodes.size == 1 && nodes.first.is_a?(Hash)
      commit = nodes.first["commit"]
      raise Unreadable unless sha.is_a?(String) && sha.match?(/\A[0-9a-f]{40}\z/) &&
                              commit.is_a?(Hash) && commit["oid"] == sha
      previous = commit.dig("status", "context")
      raise Unreadable unless previous.nil? || previous.is_a?(Hash)
      [sha, pr["closingIssuesReferences"], previous]
    end
    private :pull_record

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
  begin
    MainRepair.new(MainRepair::GitHub.new).refresh(ENV["REPORT_RESULT"])
  rescue MainRepair::Unreadable => error
    abort "#{error.class}: #{error.message}"
  end
end
