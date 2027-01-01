class Job < ApplicationRecord
  validates_presence_of :url
  validates_uniqueness_of :id

  scope :status, ->(status) { where(status: status) }

  def self.check_statuses
    Job.where(status: ["queued", "working"]).find_each(&:check_status)
  end

  def self.clean_up
    Job.status(["complete",'error']).where('created_at < ?', 1.day.ago).delete_all
  end

  def check_status
    return if sidekiq_id.blank?
    return if finished?
    update(status: fetch_status)
  end

  def fetch_status
    Sidekiq::Status.status(sidekiq_id).presence || 'pending'
  end

  def in_progress?
    ['pending','queued', 'working'].include?(status)
  end

  def finished?
    ['complete', 'error'].include?(status)
  end

  def sync_issues_async(priority = false, full: false)
    update(sidekiq_id: push_issue_sync(priority, full: full))
  end

  def push_issue_sync(priority, full: false)
    options = full ? [true] : []
    return SyncIssuesWorker.perform_with_priority(id, priority, *options) if priority

    SyncIssuesWorker.perform_async(id, *options)
  end

  def perform_issue_syncing(full = false)
    begin
      results = full ? sync_issues(full: true) : sync_issues
      update!(results: results, status: 'complete')
    rescue Hosts::Gitlab::RateLimited
      raise
    rescue => e
      update(results: {error: e.inspect}, status: 'error')
    end
  end

  def sync_issues(full: false)
    existing_repo = nil
    repo = nil

    # Check if repository already marked as not_found
    parsed_url = Addressable::URI.parse(url)
    domain = parsed_url.host
    path_parts = parsed_url.path.split('/').reject(&:empty?)
    full_name = path_parts.join('/')

    host = Host.find_by_domain(domain)
    if host
      existing_repo = host.repositories.find_by('lower(full_name) = ?', full_name.downcase)
      SyncMemoryMonitor.identify(host, existing_repo) if existing_repo
      if existing_repo&.status == 'not_found'
        raise "Repository #{full_name} is marked as not_found"
      end
    end

    if !full && existing_repo && existing_repo.status.nil? && created_at && existing_repo.last_synced_at&.after?(created_at)
      return existing_repo.as_json
    end

    if full && existing_repo
      existing_repo.reconcile
      return existing_repo.as_json
    end

    host.host_instance.check_cooldown! if host&.kind&.casecmp?('gitlab')

    # TODO don't depend on the repos service being up
    conn = EcosystemsApiClient.client('https://repos.ecosyste.ms')

    response = conn.get("api/v1/repositories/lookup?url=#{CGI.escape(url)}")

    if response.status == 404
      # The lookup 404s for repositories repos hasn't indexed yet and queues them, so check the forge
      # before marking one not_found for good.
      if host&.host_class_defined? && !host.host_instance.repository_missing?(full_name)
        raise "Repository not yet indexed by repos service: #{url}"
      end

      # Mark repository as not_found
      if host
        repo = existing_repo || host.repositories.create(full_name: full_name)
        repo.update(status: 'not_found')
      end
      raise "Repository not found in repos service: #{url}"
    end

    unless response.success?
      existing_repo&.reconciliation&.clear if full
      return nil
    end
    json = response.body

    host = Host.find_by(name: json['host']['name'])
    repo = host.repositories.find_by('lower(full_name) = ?', json['full_name'].downcase)
    repo = host.repositories.create(full_name: json['full_name']) if repo.nil?
    SyncMemoryMonitor.identify(host, repo) unless existing_repo == repo

    if full
      repo.reconcile
    else
      repo.sync_issues
    end

    results = repo.as_json
    return results
  rescue
    reconciled_repository = repo || existing_repo
    reconciled_repository&.reconciliation&.clear if full
    raise
  end
end
