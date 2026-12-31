require 'test_helper'

class SyncIssuesWorkerTest < ActiveSupport::TestCase
  test 'a later sync satisfies an older incremental job without any requests' do
    repo = create(:repository, full_name: 'Org/Project')
    job = create(:job, url: repo.html_url.downcase, created_at: 2.hours.ago)

    SyncIssuesWorker.new.perform(job.id)

    assert_equal 'complete', job.reload.status
    assert_equal repo.id, job.results['id']
    assert_equal repo.last_synced_at, repo.reload.last_synced_at
    assert_not_requested :get, /.*/
  end

  test 'a newer sync does not replace a requested full reconciliation' do
    repo = create(:repository)
    job = create(:job, url: repo.html_url, created_at: 2.hours.ago)
    Repository.any_instance.expects(:reconcile).once

    SyncIssuesWorker.new.perform(job.id, true)

    assert_equal 'complete', job.reload.status
  end

  test 'a GitLab rate limit defers the job without advancing the sync cursor' do
    host = create(:host, kind: 'gitlab', url: 'https://gitlab.example.org')
    repo = create(:repository, :old_sync, host: host, full_name: 'group/project')
    synced_at = repo.last_synced_at
    job = create(:job, url: repo.html_url)
    lookup = stub_request(:get, 'https://repos.ecosyste.ms/api/v1/repositories/lookup').with(query: { url: job.url })
      .to_return(body: { host: { name: host.name }, full_name: repo.full_name }.to_json, headers: { 'Content-Type' => 'application/json' })
    request = stub_request(:get, %r{gitlab\.example\.org/api/v4/projects/group%2Fproject/issues})
      .to_return(status: 429, headers: { 'Retry-After' => '99999999999999999999' })
    worker = SyncIssuesWorker.new
    message = { 'class' => 'SyncIssuesWorker', 'jid' => job.sidekiq_id, 'args' => [job.id], 'retry_count' => 25 }
    middleware = GitlabRateLimitMiddleware.new
    2.times do
      assert_difference 'SyncIssuesWorker.jobs.size', 1 do
        middleware.call(worker, message, 'high_priority') { worker.perform(job.id) }
      end
      scheduled = SyncIssuesWorker.jobs.pop
      assert_equal message['jid'], scheduled['jid']
      assert_equal message['args'], scheduled['args']
      assert_equal 'high_priority', scheduled['queue']
      assert_equal 25, scheduled['retry_count']
      assert_in_delta 1.hour.from_now.to_f, scheduled['at'], 10
    end
    assert_nil repo.reload.status
    assert_equal synced_at, repo.last_synced_at
    assert_not job.reload.finished?

    assert_requested lookup, times: 1
    assert_requested request, times: 1
  ensure
    REDIS.del('issues:gitlab:rate-limit:https://gitlab.example.org/api/v4')
  end

  test 'a GitLab cooldown still lets an already covered job complete' do
    host = create(:host, kind: 'gitlab', url: 'https://gitlab.example.org')
    repo = create(:repository, host: host, full_name: 'group/project')
    job = create(:job, url: repo.html_url, created_at: 2.hours.ago)
    key = 'issues:gitlab:rate-limit:https://gitlab.example.org/api/v4'
    REDIS.set(key, '1', ex: 60)

    SyncIssuesWorker.new.perform(job.id)

    assert_equal 'complete', job.reload.status
    assert_equal repo.id, job.results['id']
    assert_not_requested :get, /.*/
  ensure
    REDIS.del(key) if key
  end

  test 'an unsuccessful enqueue propagates the rate limit for normal failure handling' do
    Sidekiq::Client.expects(:push).returns(nil)
    assert_raises(Hosts::Gitlab::RateLimited) do
      GitlabRateLimitMiddleware.new.call(SyncIssuesWorker.new, {}, 'default') do
        raise Hosts::Gitlab::RateLimited.new(60)
      end
    end
  end

  test 'perform passes full reconciliation to the job' do
    job = mock
    Job.expects(:find_by_id!).with('job-id').returns(job)
    job.expects(:perform_issue_syncing).with(true)

    SyncIssuesWorker.new.perform('job-id', true)
  end
end
