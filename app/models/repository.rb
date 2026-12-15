class Repository < ApplicationRecord
  def self.sortable_columns
    {
      'last_synced_at' => 'last_synced_at',
      'issues_count' => 'issues_count',
      'pull_requests_count' => 'pull_requests_count',
      'created_at' => 'created_at',
      'updated_at' => 'updated_at',
      'full_name' => 'full_name',
    }
  end

  belongs_to :host

  has_many :issues, dependent: :delete_all

  validates :full_name, presence: true

  scope :active, -> { where(status: nil) }
  scope :visible, -> { active.where.not(last_synced_at: nil) }
  scope :created_after, ->(date) { where('created_at > ?', date) }
  scope :updated_after, ->(date) { where('updated_at > ?', date) }
  scope :owner, ->(owner) { where(owner: owner) }
  scope :with_issues, -> { where('issues_count > 0 OR pull_requests_count > 0') }

  def self.sync_least_recently_synced
    github_host = Host.find_by(name: 'GitHub')
    scope = Repository.active
    scope = scope.where.not(host_id: github_host.id) if github_host
    scope.order(Arel.sql('last_synced_at ASC NULLS FIRST')).limit(3000).each(&:sync_async)
  end

  def to_s
    full_name
  end

  def to_param
    full_name
  end

  def subgroups
    return [] if full_name.split('/').size < 3
    full_name.split('/')[1..-2]
  end

  def project_slug
    full_name.split('/').last
  end

  def project_name
    full_name.split('/')[1..-1].join('/')
  end

  def owner
    read_attribute(:owner) || full_name.split('/').first
  end

  def sync_async(remote_ip = '0.0.0.0', priority = false)
    return if last_synced_at && last_synced_at > 1.day.ago

    job = Job.new(url: html_url, status: 'pending', ip: remote_ip)
    if job.save
      job.sync_issues_async(priority)
    end
  end

  def reconcile_async(remote_ip = '0.0.0.0', priority = false)
    reconciliation.enqueue(remote_ip, priority)
  end

  def reconcile
    reconciliation.perform
  end

  def reconciliation
    Repository::Reconciliation.new(self)
  end

  def github?
    host.kind.casecmp?('github')
  end

  def gitlab?
    host.kind.casecmp?('gitlab')
  end

  def sync_details
    conn = EcosystemsApiClient.client(repos_api_url)
    response = conn.get
    if response.status == 404
      self.status = 'not_found'
      self.save
      return
    end
    return if response.status != 200
    json = response.body

    self.owner = json['owner']
    self.status = json['status']
    self.default_branch = json['default_branch']
    self.save    
  end

  def repos_url
    "https://repos.ecosyste.ms/hosts/#{host.name}/repositories/#{full_name}"
  end

  def repos_api_url
    "https://repos.ecosyste.ms/api/v1/hosts/#{host.name}/repositories/#{full_name}"
  end

  def html_url
    "#{host.url}/#{full_name}"
  end

  def issue_labels_count
    issues.where(pull_request: false).labels_with_counts
  end

  def pull_request_labels_count
    issues.where(pull_request: true).labels_with_counts
  end

  def past_year_issue_labels_count
    issues.where(pull_request: false).past_year.labels_with_counts
  end

  def past_year_pull_request_labels_count
    issues.where(pull_request: true).past_year.labels_with_counts
  end

  def issue_author_associations_count
    issues.where(pull_request: false).with_author_association.group(:author_association).count.sort_by{|k,v| -v }
  end

  def pull_request_author_associations_count
    issues.where(pull_request: true).with_author_association.group(:author_association).count.sort_by{|k,v| -v }
  end

  def past_year_issue_author_associations_count
    issues.where(pull_request: false).past_year.with_author_association.group(:author_association).count.sort_by{|k,v| -v }
  end

  def past_year_pull_request_author_associations_count
    issues.where(pull_request: true).past_year.with_author_association.group(:author_association).count.sort_by{|k,v| -v }
  end

  def visible_issues
    @hidden_logins ||= host.hidden_logins
    issues.not_by(@hidden_logins)
  end

  def issue_authors
    visible_issues.where(pull_request: false).group(:user).count.sort_by{|k,v| -v }
  end

  def pull_request_authors
    visible_issues.where(pull_request: true).group(:user).count.sort_by{|k,v| -v }
  end

  def past_year_issue_authors
    visible_issues.where(pull_request: false).past_year.group(:user).count.sort_by{|k,v| -v }
  end

  def past_year_pull_request_authors
    visible_issues.where(pull_request: true).past_year.group(:user).count.sort_by{|k,v| -v }
  end

  def sync_issues(full: false)
    full_reconciliation = full || (github? && last_synced_at.blank?)
    # Taken before fetching so issues updated mid-sync fall inside the next since window.
    started_at = Time.now
    # GitHub and type-prefixed GitLab uuids identify one item across the host,
    # so a match can repair a row previously attached to the wrong repository.
    reassignable = github? || gitlab? ? [:repository_id] : []
    reassigned_repository_ids = []
    process_page = proc do |data|
      next if data.empty?
      
      issues_data = data.map do |issue|
        time_to_close = if issue[:closed_at].present? && issue[:created_at].present?
          issue[:closed_at] - issue[:created_at]
        else
          nil
        end
        
        # Start with a copy of the issue data
        issue_attrs = issue.dup
        
        # Add/update the necessary fields
        issue_attrs[:host_id] = host.id
        issue_attrs[:repository_id] = id
        issue_attrs[:time_to_close] = time_to_close
        
        issue_attrs
      end
      
      if reassignable.any?
        reassigned_repository_ids |= Issue.where(host_id: host.id, uuid: issues_data.map { |issue| issue[:uuid] })
          .where.not(repository_id: id)
          .distinct
          .pluck(:repository_id)
      end

      Issue.upsert_all(
        issues_data,
        unique_by: [:host_id, :uuid],
        update_only: reassignable + [:number, :state, :title, :locked, :comments_count,
                      :user, :author_association, :created_at, :updated_at, :closed_at, :merged_at,
                      :labels, :assignees, :time_to_close, :node_id, :pull_request, :state_reason],
        record_timestamps: false
      )

      # GH Archive stored PRs under their pull id with no node_id; the REST row above supersedes them.
      if github?
        pulls = issues_data.select { |i| i[:pull_request] }
        if pulls.any?
          issues.where(pull_request: true, node_id: nil, number: pulls.map { |i| i[:number] })
                .where.not(uuid: pulls.map { |i| i[:uuid].to_s })
                .delete_all
        end
      end
    end

    host_loader = host.host_instance
    if full
      host_loader.load_issues(self, full: true, &process_page)
    else
      host_loader.load_issues(self, &process_page)
    end

    issues.reset
    Repository.where(id: reassigned_repository_ids).find_each(&:update_issue_counts)
    update_issue_counts
    update(last_synced_at: started_at, status: nil)
    reconciliation.complete if full_reconciliation
  rescue => e
    reconciliation.clear if full_reconciliation
    begin
      Repository.where(id: reassigned_repository_ids).find_each(&:update_issue_counts)
      update_issue_counts
    rescue StandardError
      # Preserve the original sync error when the database is unavailable.
    end
    self.status = 'error'
    self.save
    raise e
  end

  def update_issue_counts
    self.issues_count = issues.where(pull_request: false).count
    self.pull_requests_count = issues.where(pull_request: true).count

    self.avg_time_to_close_issue = issues.where(pull_request: false).average(:time_to_close)
    self.avg_time_to_close_pull_request = issues.where(pull_request: true).average(:time_to_close)
    self.issues_closed_count = issues.where(pull_request: false, state: 'closed').count
    self.pull_requests_closed_count = issues.where(pull_request: true, state: 'closed').count
    self.pull_request_authors_count = issues.where(pull_request: true).distinct.count(:user)
    self.issue_authors_count = issues.where(pull_request: false).distinct.count(:user)
    self.avg_comments_per_issue = issues.where(pull_request: false).average(:comments_count)
    self.avg_comments_per_pull_request = issues.where(pull_request: true).average(:comments_count)
    self.bot_issues_count = issues.where(pull_request: false).bot.count
    self.bot_pull_requests_count = issues.where(pull_request: true).bot.count
    self.merged_pull_requests_count = issues.where(pull_request: true).merged.count

    self.past_year_issues_count = issues.where(pull_request: false).past_year.count
    self.past_year_pull_requests_count = issues.where(pull_request: true).past_year.count

    self.past_year_avg_time_to_close_issue = issues.where(pull_request: false).past_year.average(:time_to_close)
    self.past_year_avg_time_to_close_pull_request = issues.where(pull_request: true).past_year.average(:time_to_close)
    self.past_year_issues_closed_count = issues.where(pull_request: false, state: 'closed').past_year.count
    self.past_year_pull_requests_closed_count = issues.where(pull_request: true, state: 'closed').past_year.count
    self.past_year_pull_request_authors_count = issues.where(pull_request: true).past_year.distinct.count(:user)
    self.past_year_issue_authors_count = issues.where(pull_request: false).past_year.distinct.count(:user)
    self.past_year_avg_comments_per_issue = issues.where(pull_request: false).past_year.average(:comments_count)
    self.past_year_avg_comments_per_pull_request = issues.where(pull_request: true).past_year.average(:comments_count)
    self.past_year_bot_issues_count = issues.where(pull_request: false).past_year.bot.count
    self.past_year_bot_pull_requests_count = issues.where(pull_request: true).past_year.bot.count
    self.past_year_merged_pull_requests_count = issues.where(pull_request: true).past_year.merged.count

    self.save
  end

  def latest_issue_number
    issues.maximum(:number)
  end
end
