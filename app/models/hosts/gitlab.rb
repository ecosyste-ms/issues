module Hosts
  class Gitlab < Base
    IGNORABLE_EXCEPTIONS = [::Gitlab::Error::NotFound,
                            ::Gitlab::Error::Forbidden,
                            ::Gitlab::Error::Unauthorized,
                            ::Gitlab::Error::InternalServerError,
                            ::Gitlab::Error::Parsing]

    def self.api_missing_error_class
      ::Gitlab::Error::NotFound
    end

    def issue_url(repository, issue)
      "#{repository.host.url}/#{repository.full_name}/-/#{issue.pull_request ? 'merge_requests' : 'issues'}/#{issue.number}"
    end

    def load_issues(repository)
      options = {state: 'all', order_by: 'updated_at', sort: 'desc', per_page: 100}
      options[:updated_after] = repository.last_synced_at if repository.last_synced_at.present?

      each_page_if_enabled(-> { api_client.issues(repository.full_name, options) }) do |issues|
        mapped_issues = issues.map do |issue|
          {
            uuid: issue.id,
            number: issue.iid,
            title: issue.title,
            state: issue.state,
            locked: issue.discussion_locked,
            comments_count: issue.user_notes_count,
            created_at: parse_time(issue.created_at),
            updated_at: parse_time(issue.updated_at),
            closed_at: parse_time(issue.closed_at),
            user: issue.author.username,
            labels: issue.labels,
            assignees: issue.assignees.map(&:username),
            pull_request: false,
          }
        end

        yield mapped_issues
      end

      each_page_if_enabled(-> { api_client.merge_requests(repository.full_name, options) }) do |merge_requests|
        mapped_merge_requests = merge_requests.map do |merge_request|
          {
            uuid: merge_request.id,
            number: merge_request.iid,
            title: merge_request.title,
            state: merge_request.state,
            locked: merge_request.discussion_locked,
            comments_count: merge_request.user_notes_count,
            created_at: parse_time(merge_request.created_at),
            updated_at: parse_time(merge_request.updated_at),
            # GitLab leaves closed_at empty on merged MRs; GitHub sets it, and time_to_close relies on it.
            closed_at: parse_time(merge_request.closed_at || merge_request.merged_at),
            merged_at: parse_time(merge_request.merged_at),
            user: merge_request.author.username,
            labels: merge_request.labels,
            assignees: merge_request.assignees.map(&:username),
            pull_request: true,
          }
        end

        yield mapped_merge_requests
      end
    end

    # Projects can disable issues or merge requests, which fails the first request. Errors on later
    # pages raise so the sync cursor stays put.
    def each_page_if_enabled(request, &block)
      first_page = begin
        request.call
      rescue ::Gitlab::Error::NotFound, ::Gitlab::Error::Forbidden
        return
      end
      first_page.each_page(&block)
    end

    def repository_missing?(full_name)
      api_client.project(full_name)
      false
    rescue ::Gitlab::Error::NotFound
      true
    end

    class RateLimited < StandardError
      attr_reader :retry_after

      def initialize(retry_after)
        @retry_after = retry_after
        super("GitLab rate limited for #{retry_after} seconds")
      end
    end

    class Client < ::Gitlab::Client
      MAX_COOLDOWN = 1.hour.to_i

      def self.cooldown_key(endpoint)
        "issues:gitlab:rate-limit:#{endpoint}"
      end

      def self.check_cooldown!(endpoint)
        remaining = REDIS.ttl(cooldown_key(endpoint))
        raise RateLimited.new(remaining) if remaining.positive?
      end

      def get(...)
        self.class.check_cooldown!(endpoint)
        super
      end

      # Intercept 429 before the gem sleeps and retries on the worker thread.
      def validate(response)
        return super unless response.code == 429

        delay = retry_delay(response.headers['Retry-After'].to_s)
        REDIS.set(self.class.cooldown_key(endpoint), '1', ex: delay)
        raise RateLimited.new(delay)
      end

      def retry_delay(header)
        seconds = header.match?(/\A\d+\z/) ? header.to_i : (Time.httpdate(header) - Time.now).ceil
        seconds.positive? ? [seconds, MAX_COOLDOWN].min : 60
      rescue ArgumentError, RangeError
        60
      end
    end

    # The gem refuses to send requests without a token, but public projects don't need one.
    class AnonymousClient < Client
      def authorization_header
        {}
      end
    end

    def api_endpoint
      "#{@host.url}/api/v4"
    end

    def check_cooldown!
      Client.check_cooldown!(api_endpoint)
    end

    def api_client
      token = REDIS.get("gitlab_token:#{@host.id}")
      client = token.present? ? Client : AnonymousClient
      options = (::Gitlab.httparty || {}).merge(open_timeout: 3, read_timeout: 10, max_retries: 0)
      client.new(endpoint: api_endpoint, private_token: token, httparty: options)
    end
  end
end
