require 'test_helper'

class GharchiveImporterTest < ActiveSupport::TestCase
  def setup
    @host = create(:host, :github)
    @importer = GharchiveImporter.new(@host)
  end

  test "OpenDigger imports PR issue snapshots alongside GH Archive and ignores older updates" do
    date = Date.new(2024, 1, 1)
    Import.create!(filename: Import.filename_for(date, 12), success: true)
    issue, pull = sample_events
    comment = issue.deep_dup
    comment['type'] = 'IssueCommentEvent'
    comment['repo']['name'] = 'Test-Owner/Test-Repo'
    merged = '2024-01-01T12:15:00Z'
    comment['payload']['issue'].merge!(
      'id' => 3, 'number' => 456, 'state' => 'closed', 'closed_at' => merged,
      'updated_at' => merged, 'pull_request' => { 'merged_at' => merged }
    )
    url = 'https://gharchive.open-digger.net/2024-01-01-12.json.gz'
    stub_request(:get, url).to_return(body: create_gzip_data([issue, pull, comment]))
    assert @importer.import_hour(date, 12, source: :opendigger)
    assert_equal 1, Repository.count
    assert_equal 1, Issue.issue.count
    pr = Issue.pull_request.sole
    assert_equal '3', pr.uuid
    assert_equal Time.iso8601(merged), pr.merged_at
    assert_equal 1, pr.repository.pull_requests_count
    assert_equal url, Import.find_by!(pull_requests_count: 1).url
    assert @importer.import_hour(date, 12, source: :opendigger)
    assert_requested :get, url, times: 1

    comment['payload']['issue'].merge!('updated_at' => '2024-01-01T12:10:00Z', 'state' => 'open')
    stub_request(:get, url.sub('-12.', '-13.')).to_return(body: create_gzip_data([comment]))
    assert @importer.import_hour(date, 13, source: :opendigger)
    assert_equal 'closed', pr.reload.state
    assert_equal 0, @importer.import_stats[:updated_count]
  end

  test "newer OpenDigger PR comments retain the stored author association when omitted" do
    comment = sample_events.first
    comment['type'] = 'IssueCommentEvent'
    snapshot = comment['payload']['issue']
    snapshot.merge!('pull_request' => { 'merged_at' => nil }, 'author_association' => 'MEMBER')
    date = Date.new(2024, 1, 1)
    stub_request(:get, 'https://gharchive.open-digger.net/2024-01-01-12.json.gz')
      .to_return(body: create_gzip_data([comment]))
    assert @importer.import_hour(date, 12, source: :opendigger)

    snapshot.delete('author_association')
    snapshot.merge!('updated_at' => '2024-01-01T13:00:00Z', 'comments' => 7)
    stub_request(:get, 'https://gharchive.open-digger.net/2024-01-01-13.json.gz')
      .to_return(body: create_gzip_data([comment]))
    assert @importer.import_hour(date, 13, source: :opendigger)
    pr = Issue.pull_request.sole
    assert_equal 7, pr.comments_count
    assert_equal 'MEMBER', pr.author_association
  end

  test "equal timestamps keep the first OpenDigger snapshot within and across batches" do
    first = sample_events.first
    second = first.deep_dup
    second['payload']['issue']['title'] = 'Second title'
    events = [first] + [second] * 1_000
    stub_request(:get, 'https://gharchive.open-digger.net/2024-01-01-12.json.gz')
      .to_return(body: create_gzip_data(events))
    assert @importer.import_hour(Date.new(2024, 1, 1), 12, source: :opendigger)
    assert_equal 'Test Issue', Issue.sole.title
    assert_equal 0, @importer.import_stats[:updated_count]
  end

  test "a truncated OpenDigger hour can be retried from the same source" do
    body = create_gzip_data(sample_events)
    stub_request(:get, 'https://gharchive.open-digger.net/2024-01-01-9.json.gz')
      .to_return({ body: body[0...-4] }, { body: body })
    assert_not @importer.import_hour(Date.new(2024, 1, 1), 9, source: :opendigger)
    assert Import.failed.sole.retry!
    assert_equal 1, Import.successful.count
    assert_equal 1, Issue.count
  end

  test "GH Archive retries and forced reruns retain earlier committed writes" do
    date = Date.new(2024, 1, 1)
    issue = sample_events.first
    newer = issue.deep_dup
    newer['payload']['issue']['updated_at'] = '2024-01-01T13:00:00Z'
    first = create_gzip_data([issue])
    full = create_gzip_data([issue, newer])
    stub_request(:get, 'https://data.gharchive.org/2024-01-01-12.json.gz')
      .to_return({ body: first + 'tail' }, { body: first }, { body: full + 'tail' }, { body: full })

    stub_const(GharchiveImporter, :MAX_BATCH_BYTES, 1) do
      refute @importer.import_hour(date, 12)
      import = Import.failed.sole
      assert import.retry!
      assert_equal 1, import.reload.created_count

      refute @importer.import_hour(date, 12, skip_if_imported: false)
      assert import.reload.success?
      assert_nil import.error_message
      assert_equal 1, import.created_count
      assert_equal 1, import.updated_count

      assert @importer.import_hour(date, 12, skip_if_imported: false)
      assert_equal 2, import.reload.issues_count
      assert_equal 1, import.created_count
      assert_equal 1, import.updated_count
    end
  end

  test "failed batches count once across repeated OpenDigger retries" do
    date = Date.new(2024, 1, 1)
    issue = sample_events.first
    pull = issue.deep_dup
    pull['type'] = 'IssueCommentEvent'
    pull['payload']['issue'].merge!('id' => 2, 'number' => 456, 'pull_request' => { 'merged_at' => nil })
    newer = issue.deep_dup
    newer['payload']['issue']['updated_at'] = '2024-01-01T13:00:00Z'
    first = create_gzip_data([issue, pull])
    full = create_gzip_data([issue, pull, newer])
    stub_request(:get, 'https://gharchive.open-digger.net/2024-01-01-12.json.gz')
      .to_return({ body: first + 'tail' }, { body: full + 'tail' }, { body: full })
    other = Import.create!(filename: Import.filename_for(date, 12), success: false, created_count: 8)

    stub_const(GharchiveImporter, :MAX_BATCH_BYTES, 1) do
      refute @importer.import_hour(date, 12, source: :opendigger)
      import = Import.find_by!(filename: Import.filename_for(date, 12, source: :opendigger))
      assert_equal 2, import.created_count
      refute import.retry!
      assert_equal 1, import.reload.updated_count
      assert import.retry!
      assert import.reload.success?
      assert_nil import.error_message
      assert_equal [2, 1, 2, 1], [import.issues_count, import.pull_requests_count, import.created_count, import.updated_count]
      assert_equal 8, other.reload.created_count
    end
  end

  test "import_hour imports issue events and ignores pull request events" do
    date = Date.parse('2024-01-01')
    hour = 12

    compressed_data = create_gzip_data(sample_events)
    stub_request(:get, 'https://data.gharchive.org/2024-01-01-12.json.gz').to_return(body: compressed_data)

    assert_difference 'Issue.count', 1 do
      assert_difference 'Repository.count', 1 do
        @importer.import_hour(date, hour)
      end
    end

    issue = Issue.find_by(number: 123)
    assert_equal 'Test Issue', issue.title
    assert_equal false, issue.pull_request
    assert_nil Issue.find_by(number: 456)

    repo = Repository.find_by(full_name: 'test-owner/test-repo')
    assert_equal 'test-owner', repo.owner
    assert_equal 1, repo.issues_count
  end

  test "test mode stops at 100 matching events across byte-limited batches" do
    events = (1..101).map do |number|
      event = sample_events.first
      event['payload']['issue'].merge!('id' => number, 'number' => number)
      event
    end
    stub_request(:get, 'https://data.gharchive.org/2024-01-01-12.json.gz').to_return(body: create_gzip_data(events))
    stub_const(GharchiveImporter, :MAX_BATCH_BYTES, 4096) do
      assert @importer.import_hour(Date.new(2024, 1, 1), 12, test_mode: true)
    end
    assert_equal 100, Issue.count
    refute Issue.exists?(number: 101)
  end

  test "a late archive failure refreshes counts for committed batches" do
    body = create_gzip_data(sample_events) + 'trailing'
    stub_request(:get, 'https://data.gharchive.org/2024-01-01-12.json.gz').to_return(body: body)
    stub_const(GharchiveImporter, :MAX_BATCH_BYTES, 1) do
      refute @importer.import_hour(Date.new(2024, 1, 1), 12)
    end
    assert_equal 1, Issue.count
    assert_equal 1, Repository.sole.issues_count
    assert_equal 1, @host.reload.authors_count
    assert_empty Import.successful
  end

  test "import_hour leaves the repository sync cursor alone" do
    last_synced_at = 2.days.ago.change(usec: 0)
    repository = create(:repository, host: @host, full_name: 'test-owner/test-repo', last_synced_at: last_synced_at)
    stub_request(:get, 'https://data.gharchive.org/2024-01-01-12.json.gz').to_return(body: create_gzip_data(sample_events))

    @importer.import_hour(Date.parse('2024-01-01'), 12)

    repository.reload
    assert_equal last_synced_at, repository.last_synced_at
    assert_equal 1, repository.issues_count
  end

  test "import_hour skips already imported hours" do
    date = Date.parse('2024-01-01')
    hour = 12
    
    Import.create!(
      filename: Import.filename_for(date, hour),
      imported_at: Time.current,
      success: true
    )
    
    assert_no_difference 'Issue.count' do
      result = @importer.import_hour(date, hour)
      assert result
    end
  end

  test "import_hour handles download failures" do
    date = Date.parse('2024-01-01')
    hour = 12
    
    stub_request(:get, 'https://data.gharchive.org/2024-01-01-12.json.gz').to_return(status: 503)
    
    assert_no_difference 'Issue.count' do
      result = @importer.import_hour(date, hour)
      assert_not result
    end
  end

  test "import_date_range calls import_hour for each hour" do
    start_date = Date.parse('2024-01-01')
    end_date = Date.parse('2024-01-02')
    
    expected_calls = 48 # 24 hours * 2 days
    @importer.expects(:import_hour).times(expected_calls)
    
    @importer.import_date_range(start_date, end_date)
  end

  test "batch_upsert_repositories creates repositories in batch" do
    repo_names = ['owner1/repo1', 'owner2/repo2', 'owner1/repo3']
    
    assert_difference 'Repository.count', 3 do
      result = @importer.send(:batch_upsert_repositories, repo_names)
      
      assert_equal 3, result.size
      assert result.all? { |_name, repo| repo.is_a?(Repository) }
      assert_equal repo_names.sort, result.keys.sort
    end
  end

  test "batch_upsert_repositories handles existing repositories" do
    existing_repo = Repository.create!(
      host: @host,
      full_name: 'owner1/repo1',
      owner: 'owner1'
    )
    
    repo_names = ['owner1/repo1', 'owner2/repo2']
    
    assert_difference 'Repository.count', 1 do
      result = @importer.send(:batch_upsert_repositories, repo_names)
      
      assert_equal 2, result.size
      assert_equal existing_repo.id, result['owner1/repo1'].id
    end
  end

  test "batch_upsert_repositories handles case-insensitive matching" do
    # Create a repository with lowercase name
    existing_repo = Repository.create!(
      host: @host,
      full_name: 'shahadatanik/bwt-frontend',
      owner: 'shahadatanik'
    )
    
    # Try to upsert with different case
    repo_names = ['ShahadatAnik/BWT-FRONTEND', 'LibreCodeCoop/site']
    
    assert_difference 'Repository.count', 1 do
      result = @importer.send(:batch_upsert_repositories, repo_names)
      
      # Should find the existing repo despite case difference
      assert_equal 2, result.size
      assert result.key?('ShahadatAnik/BWT-FRONTEND'), "Should have key with original case"
      assert_equal existing_repo.id, result['ShahadatAnik/BWT-FRONTEND'].id
      assert_equal 'shahadatanik/bwt-frontend', result['ShahadatAnik/BWT-FRONTEND'].full_name
    end
  end

  test "batch_upsert_repositories handles invalid repository names" do
    invalid_names = ['invalid', '', 'owner1/repo1']
    
    assert_difference 'Repository.count', 1 do
      result = @importer.send(:batch_upsert_repositories, invalid_names)
      
      assert_equal 1, result.size
      assert result.key?('owner1/repo1')
    end
  end

  test "bulk_upsert_issues creates issues in batch" do
    repository = create(:repository, :rails, host: @host)
    
    issues_data = [
      build_issue_data(1, repository, 'Issue 1', false),
      build_issue_data(2, repository, 'PR 1', true)
    ]
    
    assert_difference 'Issue.count', 2 do
      @importer.send(:bulk_upsert_issues, issues_data)
    end
    
    stats = @importer.import_stats
    assert_equal 1, stats[:issues_count]
    assert_equal 1, stats[:pull_requests_count]
    assert_equal 2, stats[:created_count]
    assert_equal 0, stats[:updated_count]
  end

  test "bulk_upsert_issues deduplicates issues with same uuid" do
    repository = create(:repository, :rails, host: @host)
    
    duplicate_issues_data = [
      build_issue_data(12345, repository, 'First title', false),
      build_issue_data(12345, repository, 'Updated title', false, comments_count: 1)
    ]
    
    assert_difference 'Issue.count', 1 do
      @importer.send(:bulk_upsert_issues, duplicate_issues_data)
    end
    
    created_issue = Issue.find_by(uuid: 12345)
    assert_equal 'Updated title', created_issue.title
    assert_equal 1, created_issue.comments_count
  end

  test "bulk_upsert_issues updates existing issues" do
    repository = create(:repository, :rails, host: @host)
    existing_issue = Issue.create!(
      uuid: 123,
      host: @host,
      repository: repository,
      number: 1,
      title: 'Old Title',
      state: 'open',
      pull_request: false,
      user: 'user1',
      created_at: Time.current,
      updated_at: Time.current
    )
    
    updated_data = [build_issue_data(123, repository, 'Updated Title', false, 
                                   state: 'closed', comments_count: 5)]
    
    assert_no_difference 'Issue.count' do
      @importer.send(:bulk_upsert_issues, updated_data)
    end
    
    existing_issue.reload
    assert_equal 'Updated Title', existing_issue.title
    assert_equal 'closed', existing_issue.state
    assert_equal 5, existing_issue.comments_count
    
    stats = @importer.import_stats
    assert_equal 0, stats[:created_count]
    assert_equal 1, stats[:updated_count]
  end

  test "bulk_upsert_issues processes large batches" do
    repository = create(:repository, :rails, host: @host)
    
    large_data = 1500.times.map do |i|
      build_issue_data(i, repository, "Issue #{i}", false)
    end
    
    assert_difference 'Issue.count', 1500 do
      @importer.send(:bulk_upsert_issues, large_data)
    end
    
    stats = @importer.import_stats
    assert_equal 1500, stats[:issues_count]
    assert_equal 0, stats[:pull_requests_count]
    assert_equal 1500, stats[:created_count]
  end

  test "bulk_upsert_issues handles empty data" do
    assert_no_difference 'Issue.count' do
      @importer.send(:bulk_upsert_issues, [])
    end
  end

  test "process_events uses batch operations" do
    events = sample_events
    
    repository = create(:repository, :rails, host: @host)
    @importer.expects(:batch_upsert_repositories).with(['test-owner/test-repo']).returns({
      'test-owner/test-repo' => repository
    })
    
    @importer.expects(:bulk_upsert_issues).with do |issues_data|
      issues_data.size == 1 && issues_data.none? { |issue| issue[:pull_request] }
    end
    
    @importer.send(:process_events, events)
  end

  test "find_or_create_repository creates repository when not exists" do
    repo_name = 'newowner/newrepo'
    
    assert_difference 'Repository.count', 1 do
      result = @importer.send(:find_or_create_repository, repo_name)
      
      assert_equal repo_name, result.full_name
      assert_equal 'newowner', result.owner
      assert_equal @host.id, result.host_id
    end
  end

  test "find_or_create_repository returns existing repository" do
    existing_repo = create(:repository, :rails, host: @host)
    
    assert_no_difference 'Repository.count' do
      result = @importer.send(:find_or_create_repository, existing_repo.full_name)
      
      assert_equal existing_repo.id, result.id
    end
  end

  test "find_or_create_repository handles invalid names" do
    assert_nil @importer.send(:find_or_create_repository, 'invalid')
    assert_nil @importer.send(:find_or_create_repository, '')
    assert_nil @importer.send(:find_or_create_repository, nil)
  end

  test "map_issue_event extracts correct data" do
    event = {
      'type' => 'IssuesEvent',
      'payload' => {
        'issue' => {
          'id' => 123,
          'number' => 456,
          'state' => 'open',
          'title' => 'Test Issue',
          'locked' => false,
          'comments' => 5,
          'user' => { 'login' => 'testuser' },
          'author_association' => 'CONTRIBUTOR',
          'created_at' => '2024-01-01T12:00:00Z',
          'updated_at' => '2024-01-01T12:00:00Z',
          'closed_at' => nil,
          'labels' => [{ 'name' => 'bug' }],
          'assignees' => [{ 'login' => 'assignee1' }]
        }
      }
    }
    
    repository = create(:repository, :rails, host: @host)
    result = @importer.send(:map_issue_event, event, repository)
    
    assert_equal 123, result[:uuid]
    assert_equal 456, result[:number]
    assert_equal 'open', result[:state]
    assert_equal 'Test Issue', result[:title]
    assert_equal false, result[:pull_request]
    assert_equal 5, result[:comments_count]
    assert_equal 'testuser', result[:user]
    assert_equal ['bug'], result[:labels]
    assert_equal ['assignee1'], result[:assignees]
  end

  private

  def build_issue_data(uuid, repository, title, pull_request, **options)
    {
      uuid: uuid,
      host_id: @host.id,
      repository_id: repository.id,
      number: options[:number] || 1,
      state: options[:state] || 'open',
      title: title,
      locked: false,
      comments_count: options[:comments_count] || 0,
      user: options[:user] || 'user1',
      author_association: options[:author_association] || 'CONTRIBUTOR',
      pull_request: pull_request,
      created_at: options[:created_at] || Time.current,
      updated_at: options[:updated_at] || Time.current,
      closed_at: options[:closed_at],
      merged_at: options[:merged_at],
      labels: options[:labels] || [],
      assignees: options[:assignees] || [],
      time_to_close: options[:time_to_close]
    }
  end

  def sample_events
    [
      {
        'type' => 'IssuesEvent',
        'repo' => { 'name' => 'test-owner/test-repo' },
        'payload' => {
          'issue' => {
            'id' => 1,
            'number' => 123,
            'state' => 'open',
            'title' => 'Test Issue',
            'locked' => false,
            'comments' => 5,
            'user' => { 'login' => 'testuser' },
            'author_association' => 'CONTRIBUTOR',
            'created_at' => '2024-01-01T12:00:00Z',
            'updated_at' => '2024-01-01T12:00:00Z',
            'closed_at' => nil,
            'labels' => [{ 'name' => 'bug' }],
            'assignees' => []
          }
        }
      },
      {
        'type' => 'PullRequestEvent',
        'repo' => { 'name' => 'test-owner/test-repo' },
        'payload' => {
          'action' => 'closed',
          'number' => 456,
          'pull_request' => {
            'id' => 2,
            'number' => 456,
            'url' => 'https://api.github.com/repos/test-owner/test-repo/pulls/456',
            'base' => { 'ref' => 'main' },
            'head' => { 'ref' => 'feature' }
          }
        }
      },
      {
        'type' => 'WatchEvent',
        'repo' => { 'name' => 'test-owner/test-repo' },
        'payload' => {}
      }
    ]
  end

  def create_gzip_data(events)
    io = StringIO.new
    gz = Zlib::GzipWriter.new(io)
    events.each { |event| gz.puts(event.to_json) }
    gz.close
    io.string
  end
end
