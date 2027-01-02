require 'test_helper'

class SyncIssuesWorkerTest < ActiveSupport::TestCase
  test 'overlapping incremental jobs share a successful forge sync' do
    host = create(:host, kind: 'gitea')
    repo = create(:repository, host: host, full_name: 'Org/Project')
    first = create(:job, url: repo.html_url)
    second = create(:job, url: repo.html_url.downcase)
    stub_request(:get, %r{repos\.ecosyste\.ms/api/v1/repositories/lookup})
      .to_return(body: { host: { name: host.name }, full_name: repo.full_name }.to_json, headers: { 'Content-Type' => 'application/json' })
    message = { 'class' => 'SyncIssuesWorker', 'jid' => second.sidekiq_id, 'args' => [second.id] }
    worker = SyncIssuesWorker.new
    calls = 0
    forge = stub_request(:get, %r{/api/v1/repos/Org/Project/issues}).to_return do
      calls += 1
      if calls == 1
        IssueSyncDeferralMiddleware.new.call(worker, message, 'high_priority') { worker.perform(second.id) }
      end
      { body: '[]', headers: { 'Content-Type' => 'application/json' } }
    end

    assert_difference 'SyncIssuesWorker.jobs.size', 1 do
      worker.perform(first.id)
    end
    assert_equal 'complete', first.reload.status
    assert_not second.reload.finished?
    scheduled = SyncIssuesWorker.jobs.pop
    assert_equal second.sidekiq_id, scheduled['jid']
    assert_equal 'high_priority', scheduled['queue']
    assert_operator scheduled['at'], :>, Time.now.to_f

    worker.perform(*scheduled['args'])
    assert_equal 'complete', second.reload.status
    assert_equal repo.id, second.results['id']
    assert_requested forge, times: 1
  end

  test 'a full sync keeps its reservation and runs after a failed incremental sync' do
    repo = create(:repository, host: create_or_find_github_host)
    first = create(:job, url: repo.html_url)
    full = create(:job, url: repo.html_url)
    reservation = repo.reconciliation
    assert reservation.acquire_slot(full.id)
    worker = SyncIssuesWorker.new
    message = { 'class' => 'SyncIssuesWorker', 'jid' => full.sidekiq_id, 'args' => [full.id, true] }
    stub_request(:get, %r{repos\.ecosyste\.ms/api/v1/repositories/lookup})
      .to_return(body: { host: { name: repo.host.name }, full_name: repo.full_name }.to_json, headers: { 'Content-Type' => 'application/json' })
    Hosts::Github.any_instance.stubs(:fetch_random_token).returns('token')
    stub_request(:get, %r{api\.github\.com/repos/.*/issues\?.*since=}).to_return do
      IssueSyncDeferralMiddleware.new.call(worker, message, 'default') { worker.perform(full.id, true) }
      { status: 500 }
    end
    refresh = stub_request(:get, %r{api\.github\.com/repos/.*/issues\?.*sort=created_at})
      .to_return(body: '[]', headers: { 'Content-Type' => 'application/json' })

    assert_difference 'SyncIssuesWorker.jobs.size', 1 do
      worker.perform(first.id)
    end
    assert_equal 'error', first.reload.status
    assert_equal 'pending', REDIS.get(reservation.key)
    scheduled = SyncIssuesWorker.jobs.pop
    assert_equal [full.id, true], scheduled['args']

    worker.perform(*scheduled['args'])
    assert_equal 'complete', full.reload.status
    assert_requested refresh, times: 1
  ensure
    reservation&.clear
    REDIS.del(reservation.source_key(full.id)) if reservation
  end

  test 'a queued sync checks for a disabled API even when the worker cached the host' do
    host = create(:host, kind: 'gitea', status: nil, url: 'https://Forge.example.org')
    repo = create(:repository, host: host)
    job = create(:job, url: repo.html_url.downcase)
    Host.find_by_domain(host.domain)
    host.update_column(:can_crawl_api, false)

    SyncIssuesWorker.new.perform(job.id)

    assert_equal 'error', job.reload.status
    assert_match /API crawling disabled/, job.results['error']
    assert_nil host.sync_repository_async('another/project')
    assert_not_requested :get, /.*/
  end

  test 'an explicit denial from Repos prevents a forge request when local policy is unknown' do
    host = create(:host, kind: 'gitea', can_crawl_api: nil)
    job = create(:job, url: "#{host.url}/org/project")
    lookup = stub_request(:get, 'https://repos.ecosyste.ms/api/v1/repositories/lookup').with(query: { url: job.url })
      .to_return(body: { host: { name: host.name, can_crawl_api: false }, full_name: 'org/project' }.to_json,
                 headers: { 'Content-Type' => 'application/json' })

    SyncIssuesWorker.new.perform(job.id)

    assert_requested lookup, times: 1
    assert_equal 'error', job.reload.status
    assert_match /API crawling disabled/, job.results['error']
    assert_empty host.repositories
  end

  test 'a full sync blocked by host policy releases the reconciliation slot' do
    host = create(:host, kind: 'github', can_crawl_api: false)
    repo = create(:repository, host: host)
    job = create(:job, url: repo.html_url)
    reconciliation = mock
    Repository.any_instance.expects(:reconciliation).returns(reconciliation)
    reconciliation.expects(:clear).once

    SyncIssuesWorker.new.perform(job.id, true)

    assert_equal 'error', job.reload.status
    assert_match /API crawling disabled/, job.results['error']
    assert_not_requested :get, /.*/
  end

  test 'a cached host removed since enqueue cannot trigger a forge check on a Repos miss' do
    host = create(:host, kind: 'gitea')
    job = create(:job, url: "#{host.url}/org/project")
    Host.find_by_domain(host.domain)
    host.delete
    stub_request(:get, 'https://repos.ecosyste.ms/api/v1/repositories/lookup').with(query: { url: job.url })
      .to_return(status: 404)

    SyncIssuesWorker.new.perform(job.id)

    assert_equal 'error', job.reload.status
    assert_not_requested :get, %r{^#{Regexp.escape(host.url)}/}
  end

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
    middleware = IssueSyncDeferralMiddleware.new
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
      IssueSyncDeferralMiddleware.new.call(SyncIssuesWorker.new, {}, 'default') do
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
