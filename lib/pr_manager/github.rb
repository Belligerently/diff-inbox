# frozen_string_literal: true

require "json"
require "net/http"
require "timeout"
require "uri"
require "keyed_coalescer"
require_relative "inbox_filters"
require_relative "merge_readiness"

module PRManager
  class GitHub
    API = URI("https://api.github.com").freeze
    REPOSITORY = %r{\A[a-z0-9][a-z0-9-]*/[a-z0-9_.-]+\z}i
    FILE_LIMIT = 3_000

    THREAD_FIELDS = "id isResolved isOutdated viewerCanReply viewerCanResolve viewerCanUnresolve"
    THREAD_QUERY = <<~GRAPHQL.freeze
      query ReviewThreads($owner: String!, $repo: String!, $number: Int!, $after: String) {
        repository(owner: $owner, name: $repo) {
          pullRequest(number: $number) {
            reviewThreads(first: 100, after: $after) {
              nodes { #{THREAD_FIELDS} comments(first: 1) { nodes { fullDatabaseId } } }
              pageInfo { hasNextPage endCursor }
            }
          }
        }
      }
    GRAPHQL

    REVISION_FIELDS = "state headRefOid baseRefOid"
    MERGE_FIELDS = <<~GRAPHQL.freeze
      #{REVISION_FIELDS} isDraft
      mergeable mergeStateStatus isMergeQueueEnabled isInMergeQueue
    GRAPHQL
    MERGE_METHOD_FIELDS = {"merge" => "mergeCommitAllowed", "squash" => "squashMergeAllowed", "rebase" => "rebaseMergeAllowed"}.freeze
    REPOSITORY_MERGE_FIELDS = (["viewerPermission", "isArchived"] + MERGE_METHOD_FIELDS.values).join(" ").freeze
    WRITABLE_PERMISSIONS = %w[WRITE MAINTAIN ADMIN].freeze

    MERGE_QUERY = <<~GRAPHQL.freeze
      query MergeReadiness($owner: String!, $repo: String!, $number: Int!) {
        repository(owner: $owner, name: $repo) {
          #{REPOSITORY_MERGE_FIELDS}
          pullRequest(number: $number) {
            headRefName baseRefName reviewDecision statusCheckRollup { state }
            #{MERGE_FIELDS}
          }
        }
      }
    GRAPHQL

    INBOX_CI_QUERY = <<~GRAPHQL.freeze
      query InboxCI($ids: [ID!]!) {
        nodes(ids: $ids) {
          ... on PullRequest { id #{REVISION_FIELDS} statusCheckRollup { state } }
        }
      }
    GRAPHQL

    INBOX_READY_QUERY = <<~GRAPHQL.freeze
      query InboxReady($ids: [ID!]!) {
        nodes(ids: $ids) {
          ... on PullRequest { id #{MERGE_FIELDS} repository { #{REPOSITORY_MERGE_FIELDS} } }
        }
      }
    GRAPHQL

    class Error < StandardError; end
    class SubmissionUncertain < Error; end

    NETWORK_ERRORS = [SocketError, SystemCallError, IOError, Timeout::Error, OpenSSL::SSL::SSLError].freeze
    PULLS_PAGE_SIZE = 100
    PULL_CACHE_SIZE = 64
    IDLE_CONNECTION_LIMIT = 4
    KEEP_ALIVE_SECONDS = 30
    PullPage = Data.define(:rows, :links, :etag)

    def self.repositories(input)
      input.split(/[\s,]+/).reject(&:empty?).map do |repo|
        unless REPOSITORY.match?(repo) && !%w[. ..].include?(repo.split("/").last)
          raise ArgumentError, "Use owner/repo for each repository. Invalid entry: #{repo}"
        end

        repo.downcase
      end.uniq
    end

    def initialize(token: nil, token_provider: nil, viewer_login: nil, transport: nil, write_transport: nil, merge_transport: nil)
      @token = token
      @token_provider = token_provider
      @viewer_login = viewer_login
      @transport = transport || method(:send_request)
      @write_transport = write_transport || method(:send_request)
      @merge_transport = merge_transport || ->(uri, payload) { send_request(uri, payload, put: true) }
      @requests = KeyedCoalescer::Group.new
      @pull_pages = {}
      @pull_cache_lock = Mutex.new
      @idle_connections = []
      @connection_lock = Mutex.new
      @closed = false
    end

    def close
      idle = @connection_lock.synchronize do
        @closed = true
        @idle_connections.shift(@idle_connections.length)
      end
      idle.each { |http| finish_connection(http) }
    end

    def accessible_repositories
      raise Error, "Sign in with GitHub to discover repositories." unless review_authenticated?

      owner_id = get(API + "/user").first.fetch("id")
      records = pages("/user/repos", "per_page=100&affiliation=owner,collaborator,organization_member")
      records.filter_map do |repo|
        owned = repo.dig("owner", "id") == owner_id
        writable = repo.dig("permissions", "pull") == true && repo.dig("permissions", "push") == true
        next unless owned || writable

        {"name" => repo.fetch("full_name"), "owned" => owned, "archived" => repo["archived"] == true}
      end.uniq { |repo| repo.fetch("name").downcase }.sort_by { |repo| repo.fetch("name").downcase }
    end

    def merge_readiness(pr)
      raise Error, "Sign in with GitHub to check merge readiness." unless review_authenticated?

      owner, repo = pr.fetch("repo").split("/", 2)
      variables = {"owner" => owner, "repo" => repo, "number" => pr.fetch("number")}
      repository = graphql(MERGE_QUERY, variables).fetch("repository", nil)
      pull = repository&.fetch("pullRequest", nil)
      raise Error, "GitHub did not return merge information for this PR." unless pull

      if pull["state"] == "OPEN" && (pull["headRefOid"] != pr.fetch("head_sha") || pull["baseRefOid"] != pr.fetch("base_sha"))
        raise Error, "The PR head or base changed. Refresh the inbox before merging."
      end

      readiness_for(repository, pull)
    end

    def inbox_filter(mode, prs)
      raise Error, "Sign in with GitHub to use inbox filters." unless review_authenticated?

      return inbox_review_filter(prs) if mode == "my_review"

      query = {"failing_ci" => INBOX_CI_QUERY, "ready" => INBOX_READY_QUERY}.fetch(mode)
      issues = []
      matches = {}
      candidates = prs
      if mode == "ready"
        blocked = repositories_without_merge_access(prs.map { |pr| pr.fetch("repo") }.uniq)
        skipped, candidates = prs.partition { |pr| blocked.include?(pr.fetch("repo")) }
        skipped.each { |pr| matches[InboxFilters.key(pr)] = false }
      end
      candidates.select { |pr| pr["node_id"] }.each_slice(40) do |batch|
        begin
          matches.merge!(inbox_filter_batch(batch, query, mode))
        rescue Error => error
          issues << error.message
        end
      end
      InboxFilters::Result.new(matches, prs.length - matches.size, issues.uniq)
    end

    def merge_pull(pr, method:)
      current = merge_readiness(pr)
      return {"merged" => true, "message" => "GitHub already shows this PR as merged."} if current.merged?

      raise Error, current.status unless current.ready?
      raise Error, "GitHub no longer allows the selected merge method." unless current.methods.include?(method)

      result = write_json(API + "#{pull_path(pr)}/merge", {"sha" => pr.fetch("head_sha"), "merge_method" => method},
                          "the merge", transport: @merge_transport)
      if result.is_a?(Hash)
        return result if result["merged"] == true

        raise Error, result["message"] || "GitHub declined the merge."
      end

      raise SubmissionUncertain, "GitHub returned an unexpected merge response."
    rescue SubmissionUncertain => error
      confirmed = begin
        merge_readiness(pr).merged?
      rescue Error
        false
      end
      return {"merged" => true, "message" => "GitHub confirmed the PR was merged."} if confirmed

      raise SubmissionUncertain, "#{error.message} Check the status again before retrying."
    end

    def pulls(repo)
      path = "/repos/#{repo}/pulls"
      rows = coalesced_read(path) do
        prior = @pull_cache_lock.synchronize { @pull_pages[repo] } || {}
        refreshed = {}
        rows = collect_pages(path, "state=open&per_page=#{PULLS_PAGE_SIZE}") do |uri|
          url = uri.to_s
          page = pull_page(uri, repo, prior[url])
          refreshed[url] = page if page.etag
          [page.rows, page.links]
        end
        @pull_cache_lock.synchronize do
          @pull_pages.delete(repo)
          @pull_pages.shift if @pull_pages.size >= PULL_CACHE_SIZE
          @pull_pages[repo] = refreshed
        end
        rows
      end
      rows.map do |row|
        row.transform_values { |value| value.is_a?(Array) ? value.map(&:dup) : value.dup }
      end
    end

    def files(pr)
      path = pull_path(pr)
      verify_revision(path, pr)
      files = pages("#{path}/files", "per_page=100")
      current = verify_revision(path, pr)
      {
        "files" => files,
        "complete" => current.fetch("changed_files") <= FILE_LIMIT &&
                      files.length == current.fetch("changed_files")
      }
    end

    def checks(pr, fresh: false)
      path = "/repos/#{pr.fetch('repo')}/commits/#{pr.fetch('head_sha')}"
      runs = pages("#{path}/check-runs", "per_page=100", collection: "check_runs", coalesce: !fresh)
      statuses = pages("#{path}/statuses", "per_page=100", coalesce: !fresh).uniq { |status| status.fetch("context") }

      runs.map do |run|
        {
          "name" => run.fetch("name"), "state" => run["conclusion"] || run.fetch("status"),
          "id" => run.fetch("id"), "annotations_count" => run.dig("output", "annotations_count").to_i
        }
      end + statuses.map do |status|
        {"name" => status.fetch("context"), "state" => status.fetch("state")}
      end
    end

    def annotations(pr, check_id)
      repo = pr.fetch("repo")
      pages("/repos/#{repo}/check-runs/#{Integer(check_id)}/annotations", "per_page=100").map do |item|
        {
          "path" => item.fetch("path"), "start_line" => item.fetch("start_line"),
          "end_line" => item.fetch("end_line"), "level" => item.fetch("annotation_level"),
          "title" => item["title"], "message" => item.fetch("message")
        }
      end
    end

    def review_comments(pr, fresh: false)
      path = pull_path(pr)
      verify_revision(path, pr)
      comments = pages("#{path}/comments", "per_page=100&sort=created&direction=asc", coalesce: !fresh)
      comments = comments.map { |comment| normalize_comment(comment) }
      begin
        if review_authenticated? && !comments.empty?
          metadata = review_thread_metadata(pr)
          comments = comments.map { |comment| comment.merge(metadata.fetch(comment.fetch("id").to_s, {})) }
        end
      rescue Error => error
        comments.each { |comment| comment["thread_status_error"] = error.message unless comment["in_reply_to_id"] }
      end
      verify_revision(path, pr)
      comments
    end

    def reply_to_thread(pr, thread, body)
      raise Error, "Sign in with GitHub to reply." unless review_authenticated?
      if thread.root["can_reply"] == false || thread.root["in_reply_to_id"]
        raise Error, "GitHub does not allow a reply to this thread."
      end
      text = body.strip
      raise Error, "Enter a reply first." if text.empty?

      url = API + "#{pull_path(pr)}/comments/#{Integer(thread.root.fetch('id'))}/replies"
      result = write_json(url, {"body" => text}, "reply")
      unless result.is_a?(Hash) && result["id"].is_a?(Integer) && result["body"].is_a?(String)
        raise SubmissionUncertain, "GitHub returned an unexpected reply response."
      end

      normalize_comment(result)
    end

    def set_thread_resolved(_pr, thread, resolved:)
      raise Error, "Sign in with GitHub to change thread status." unless review_authenticated?

      root = thread.root
      permission = resolved ? "can_resolve" : "can_reopen"
      id = root["thread_id"]
      raise Error, "GitHub does not allow this thread status change." unless id && root[permission]

      mutation = resolved ? "resolveReviewThread" : "unresolveReviewThread"
      input = resolved ? "ResolveReviewThreadInput" : "UnresolveReviewThreadInput"
      query = <<~GRAPHQL
        mutation ChangeReviewThread($input: #{input}!) {
          #{mutation}(input: $input) { thread { #{THREAD_FIELDS} } }
        }
      GRAPHQL
      updated = graphql(query, {"input" => {"threadId" => id}}, mutation: true).dig(mutation, "thread")
      unless updated&.fetch("id", nil) == id && updated["isResolved"] == resolved
        raise SubmissionUncertain, "GitHub did not confirm the requested thread status."
      end

      normalize_thread(updated)
    end

    def review_authenticated?
      !!@token_provider || !@token.to_s.empty?
    end

    def submit_review(pr, event:, summary:, drafts:)
      raise Error, "Sign in with a GitHub account that can write to this PR." unless review_authenticated?
      raise Error, "Choose a review type." unless %w[comment approve request_changes].include?(event)
      raise Error, "Save at least one inline draft before submitting." if drafts.empty?

      body = summary.strip
      if event != "approve" && body.empty?
        raise Error, "Enter a review summary for Comment or Request changes."
      end

      path = pull_path(pr)
      current = verify_revision(path, pr, fresh: true)
      raise Error, "The pull request is closed." unless current["state"] == "open"

      comments = drafts.map do |draft|
        draft.anchor.to_h.transform_keys(&:to_s).merge("body" => draft.body)
      end
      request_review(API + "#{path}/reviews", {
        "commit_id" => pr.fetch("head_sha"), "event" => event.upcase, "body" => body, "comments" => comments
      })
    end

    private

    def readiness_for(repository, pull)
      methods = MERGE_METHOD_FIELDS.filter_map { |method, field| method if repository[field] == true }
      writable = WRITABLE_PERMISSIONS.include?(repository["viewerPermission"])
      MergeReadiness.new(pull, writable: writable, methods: methods, archived: repository["isArchived"])
    end

    def repositories_without_merge_access(repositories)
      repositories.each_slice(40).each_with_object(Set.new) do |batch, blocked|
        begin
          blocked.merge(check_repository_merge_access(batch))
        rescue Error
          # The per-PR query can still check permissions if this lookup fails.
        end
      end
    end

    def check_repository_merge_access(batch)
      variables = {}
      arguments = []
      fields = batch.each_with_index.map do |repository, index|
        owner, name = repository.split("/", 2)
        variables["owner#{index}"] = owner
        variables["name#{index}"] = name
        arguments.concat(["$owner#{index}: String!", "$name#{index}: String!"])
        "repo#{index}: repository(owner: $owner#{index}, name: $name#{index}) { #{REPOSITORY_MERGE_FIELDS} }"
      end
      query = "query InboxMergeAccess(#{arguments.join(', ')}) {\n#{fields.join("\n")}\n}"
      data = graphql(query, variables, allow_partial: true)
      batch.each_with_index.filter_map do |repository, index|
        info = data["repo#{index}"]
        next unless info.is_a?(Hash)

        repository if %w[READ TRIAGE].include?(info["viewerPermission"]) || info["isArchived"] == true ||
                      info.values_at(*MERGE_METHOD_FIELDS.values).all?(false)
      end
    end

    def inbox_review_filter(prs)
      matches = {}
      team_requests = []
      prs.each do |pr|
        users = pr["requested_reviewers"]
        teams = pr["requested_team_ids"]
        next unless users && teams

        direct = !pr["draft"] && users.any? { |login| login.casecmp?(inbox_viewer_login) }
        if direct || pr["draft"] || teams.empty?
          matches[InboxFilters.key(pr)] = direct
        else
          team_requests << pr
        end
      end

      issues = []
      unless team_requests.empty?
        begin
          team_ids = pages("/user/teams", "per_page=100").map { |team| team.fetch("id") }.to_set
          team_requests.each do |pr|
            matches[InboxFilters.key(pr)] = pr.fetch("requested_team_ids").any? { |id| team_ids.include?(id) }
          end
        rescue Error
          issues << "GitHub team memberships could not be loaded."
        end
      end
      InboxFilters::Result.new(matches, prs.length - matches.size, issues)
    end

    def inbox_viewer_login
      return @viewer_login if @viewer_login

      login = get(API + "/user").first["login"]
      raise Error, "GitHub did not identify the signed-in user." if login.to_s.empty?

      @viewer_login = login
    end

    def inbox_filter_batch(batch, query, mode)
      data = graphql(query, {"ids" => batch.map { |pr| pr.fetch("node_id") }})
      raise Error, "GitHub did not return inbox filter information." unless data["nodes"].is_a?(Array)

      nodes = data.fetch("nodes").compact.to_h { |pull| [pull["id"], pull] }
      batch.each_with_object({}) do |pr, matches|
        pull = nodes[pr["node_id"]]
        next unless pull && pull["headRefOid"] == pr["head_sha"] && pull["baseRefOid"] == pr["base_sha"]

        matches[InboxFilters.key(pr)] = matches_inbox_filter?(mode, pull)
      end
    end

    def matches_inbox_filter?(mode, pull)
      return false unless pull["state"] == "OPEN"
      return InboxFilters.failing_ci?(pull.dig("statusCheckRollup", "state")) if mode == "failing_ci"

      readiness_for(pull.fetch("repository"), pull).ready?
    end

    def normalize_comment(comment)
      comment.slice("id", "path", "line", "side", "start_line", "start_side", "position",
                    "original_line", "in_reply_to_id", "subject_type", "body", "html_url", "created_at")
             .merge("author" => comment.dig("user", "login") || "Unknown author")
    end

    def review_thread_metadata(pr)
      owner, repo = pr.fetch("repo").split("/", 2)
      variables = {"owner" => owner, "repo" => repo, "number" => pr.fetch("number"), "after" => nil}
      metadata = {}
      cursors = []
      loop do
        data = graphql(THREAD_QUERY, variables)
        page = data.dig("repository", "pullRequest", "reviewThreads")
        raise Error, "GitHub did not return review thread status." unless page

        page.fetch("nodes").compact.each do |thread|
          id = thread.dig("comments", "nodes", 0, "fullDatabaseId")
          metadata[id.to_s] = normalize_thread(thread) if id
        end
        page_info = page.fetch("pageInfo")
        break unless page_info.fetch("hasNextPage")

        cursor = page_info.fetch("endCursor")
        raise Error, "GitHub returned an unexpected review thread cursor." if !cursor || cursors.include?(cursor)

        cursors << cursor
        variables["after"] = cursor
      end
      metadata
    end

    def normalize_thread(thread)
      {
        "thread_id" => thread.fetch("id"), "resolved" => thread.fetch("isResolved"),
        "outdated" => thread.fetch("isOutdated"), "can_reply" => thread.fetch("viewerCanReply"),
        "can_resolve" => thread.fetch("viewerCanResolve"), "can_reopen" => thread.fetch("viewerCanUnresolve")
      }
    end

    def graphql(query, variables, mutation: false, allow_partial: false)
      payload = {"query" => query, "variables" => variables}
      result = write_json(API + "/graphql", payload, "thread status")
      errors = result.is_a?(Hash) ? result["errors"] : nil
      data = result.is_a?(Hash) ? result["data"] : nil
      if errors.is_a?(Array) && !errors.empty? && !(allow_partial && data.is_a?(Hash))
        details = errors.filter_map { |error| error["message"] if error.is_a?(Hash) }
        raise Error, details.empty? ? "GitHub GraphQL returned an error." : details.join(" · ")
      end

      raise SubmissionUncertain, "GitHub did not return thread status." unless data.is_a?(Hash)

      data
    rescue SubmissionUncertain => error
      raise if mutation

      raise Error, error.message
    end

    def pull_path(pr)
      "/repos/#{pr.fetch('repo')}/pulls/#{pr.fetch('number')}"
    end

    def verify_revision(path, pr, fresh: false)
      uri = API + path
      current = (fresh ? request_json(uri) : get(uri)).first
      if current.dig("head", "sha") == pr.fetch("head_sha") &&
         current.dig("base", "sha") == pr.fetch("base_sha")
        return current
      end

      raise Error, "The PR head or base changed. Refresh the inbox to load the new diff."
    end

    def pages(path, query, collection: nil, coalesce: true)
      collect_pages(path, query) do |uri|
        body, links = coalesce ? get(uri) : request_json(uri)
        [collection ? body.fetch(collection) : body, links]
      end
    end

    def collect_pages(path, query)
      uri = API + "#{path}?#{query}"
      visited = {}
      records = []
      while uri
        unless same_api?(uri) && !visited[uri.to_s]
          raise Error, "GitHub returned an unexpected pagination link."
        end

        visited[uri.to_s] = true
        body, links = yield uri
        records.concat(body)
        next_url = next_page_url(links)
        uri = next_url && URI(next_url)
      end
      records
    rescue URI::InvalidURIError
      raise Error, "GitHub returned an invalid pagination link."
    end

    def next_page_url(links)
      links.to_s[/<([^>]+)>\s*;\s*rel="next"/, 1]
    end

    def same_api?(uri)
      uri.scheme == API.scheme && uri.host == API.host && uri.port == API.port &&
        uri.userinfo.nil?
    end

    def get(uri)
      coalesced_read(uri.to_s) { request_json(uri) }
    end

    def coalesced_read(key, &request)
      @requests.call(key.freeze, &request)
    rescue KeyedCoalescer::SharedCallError => error
      original = error.cause
      raise Error, original.message if original.is_a?(Error)

      raise
    end

    def pull_page(uri, repo, prior)
      # An unchanged full last page can gain a successor that a 304 omits.
      etag = prior&.etag unless prior&.rows&.size == PULLS_PAGE_SIZE && !next_page_url(prior.links)
      response = etag ? @transport.call(uri, headers: {"If-None-Match" => etag}) : @transport.call(uri)
      if etag && response.is_a?(Net::HTTPNotModified)
        return PullPage.new(prior.rows, response["link"] || prior.links, response["etag"] || etag)
      end

      body, links = parse_read_response(response)
      PullPage.new(body.map { |pr| normalize_pull(repo, pr) }, links, response["etag"])
    rescue JSON::ParserError, *NETWORK_ERRORS => error
      raise Error, "Could not read the GitHub response (#{error.class})."
    end

    def normalize_pull(repo, pr)
      {
        "repo" => repo, "number" => pr.fetch("number"), "title" => pr.fetch("title"),
        "author" => pr.dig("user", "login"), "draft" => pr.fetch("draft", false),
        "updated_at" => pr.fetch("updated_at"), "head_sha" => pr.fetch("head").fetch("sha"),
        "base_sha" => pr.fetch("base").fetch("sha"), "body" => pr["body"], "node_id" => pr["node_id"],
        "requested_reviewers" => (pr["requested_reviewers"] || []).filter_map { |user| user["login"] },
        "requested_team_ids" => (pr["requested_teams"] || []).filter_map { |team| team["id"] }
      }
    end

    def request_json(uri)
      parse_read_response(@transport.call(uri))
    rescue JSON::ParserError, *NETWORK_ERRORS => error
      raise Error, "Could not read the GitHub response (#{error.class})."
    end

    def parse_read_response(response)
      unless response.is_a?(Net::HTTPSuccess)
        message = error_message(response.body)
        raise Error, "GitHub HTTP #{response.code}#{": #{message}" if message}"
      end

      [JSON.parse(response.body), response["link"]]
    end

    def request_review(uri, payload)
      review = write_json(uri, payload, "review")
      if review.is_a?(Hash) && review["id"].is_a?(Integer) &&
         %w[COMMENTED APPROVED CHANGES_REQUESTED].include?(review["state"])
        return review
      end

      raise SubmissionUncertain, "GitHub returned an unexpected review response."
    end

    def write_json(uri, payload, action, transport: @write_transport)
      response = transport.call(uri, payload)
      return JSON.parse(response.body) if response.is_a?(Net::HTTPSuccess)

      code = response.code.to_i
      message = error_message(response.body, include_fields: true)
      detail = "GitHub HTTP #{code}#{": #{message}" if message}"
      raise Error, detail if (400..499).cover?(code) && code != 408

      raise SubmissionUncertain, detail
    rescue JSON::ParserError, *NETWORK_ERRORS => error
      raise SubmissionUncertain, "GitHub did not confirm #{action} (#{error.class})."
    end

    def error_message(body, include_fields: false)
      parsed = JSON.parse(body.to_s)
      return unless parsed.is_a?(Hash)

      message = parsed["message"]
      errors = parsed["errors"]
      return message unless include_fields && errors.is_a?(Array)

      details = errors.filter_map do |detail|
        case detail
        when Hash then detail["message"] || [detail["field"], detail["code"]].compact.join(" ")
        when String then detail
        end
      end
      ([message] + details).compact.reject(&:empty?).join(" · ")
    rescue JSON::ParserError
      nil
    end

    def send_request(uri, payload = nil, put: false, headers: {})
      request_type = if put
                       Net::HTTP::Put
                     elsif payload
                       Net::HTTP::Post
                     else
                       Net::HTTP::Get
                     end
      request = request_type.new(uri)
      if payload
        request["Content-Type"] = "application/json"
        request.body = JSON.generate(payload)
      end
      request["Accept"] = "application/vnd.github+json"
      request["X-GitHub-Api-Version"] = "2026-03-10"
      request["User-Agent"] = "ruby-gtk-pr-inbox"
      headers.each { |name, value| request[name] = value }
      token = @token_provider ? @token_provider.call : @token
      request["Authorization"] = "Bearer #{token}" if token

      reusable = false
      http = checkout_connection
      http.max_retries = request.is_a?(Net::HTTP::Get) ? 1 : 0
      response = http.request(request)
      reusable = true
      response
    ensure
      release_connection(http, reusable) if http
    end

    def checkout_connection
      idle = @connection_lock.synchronize do
        raise IOError, "The GitHub connection pool is closed." if @closed

        @idle_connections.pop
      end
      idle || Net::HTTP.start(API.host, API.port, use_ssl: true, open_timeout: 5, read_timeout: 15,
                                               keep_alive_timeout: KEEP_ALIVE_SECONDS)
    end

    def release_connection(http, reusable)
      retained = @connection_lock.synchronize do
        @idle_connections.push(http) if reusable && !@closed && @idle_connections.size < IDLE_CONNECTION_LIMIT
      end
      finish_connection(http) unless retained
    end

    def finish_connection(http)
      http.finish if http.started?
    rescue *NETWORK_ERRORS
      nil
    end
  end
end
