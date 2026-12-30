require 'test_helper'

class SyncIssuesWorkerTest < ActiveSupport::TestCase
  test 'a GitLab rate limit defers the job without advancing the sync cursor' do
    host = create(:host, kind: 'gitlab', url: 'https://gitlab.example.org')
    repo = create(:repository, :old_sync, host: host, full_name: 'group/project')
    synced_at = repo.last_synced_at
    job = create(:job, url: repo.html_url)
    stub_request(:get, 'https://repos.ecosyste.ms/api/v1/repositories/lookup').with(query: { url: job.url })
      .to_return(body: { host: { name: host.name }, full_name: repo.full_name }.to_json, headers: { 'Content-Type' => 'application/json' })
    request = stub_request(:get, %r{gitlab\.example\.org/api/v4/projects/group%2Fproject/issues})
      .to_return(status: 429, headers: { 'Retry-After' => '3600' })
    worker = SyncIssuesWorker.new
    error = assert_raises(Hosts::Gitlab::RateLimited) { worker.perform(job.id) }
    assert_equal 3600, worker.sidekiq_retry_in_block.call(0, error, {})
    assert_nil repo.reload.status
    assert_equal synced_at, repo.last_synced_at
    assert_not job.reload.finished?

    assert_raises(Hosts::Gitlab::RateLimited) { worker.perform(job.id) }
    assert_requested request, times: 1
  ensure
    REDIS.del('issues:gitlab:rate-limit:https://gitlab.example.org/api/v4')
  end

  test 'perform passes full reconciliation to the job' do
    job = mock
    Job.expects(:find_by_id!).with('job-id').returns(job)
    job.expects(:perform_issue_syncing).with(true)

    SyncIssuesWorker.new.perform('job-id', true)
  end
end
