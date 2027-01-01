require 'test_helper'

class SyncMemoryMonitorTest < ActiveSupport::TestCase
  test 'a tag failure does not turn an already covered sync into an error' do
    repo = create(:repository)
    job = create(:job, url: repo.html_url, created_at: 2.hours.ago)
    Appsignal.expects(:add_tags).raises(RuntimeError)

    SyncIssuesWorker.new.perform(job.id)

    assert_equal 'complete', job.reload.status
    assert_equal repo.id, job.results['id']
  end

  test 'reports in-flight pagination across threads once per threshold and forgets finished jobs' do
    host = create(:host, :github)
    repo = create(:repository, host: host)
    job = create(:job, url: repo.html_url)
    monitor = SyncMemoryMonitor.new
    monitor.stubs(:rss_mib).returns(100, 2100, 2500, 4100)
    Appsignal.expects(:add_tags).with({ host: host.name, repository: repo.full_name, full_sync: true })

    snapshots = []
    transaction = stub(set_namespace: nil, set_action: nil)
    transaction.expects(:add_custom_data).twice.with { |data| snapshots << data }
    Appsignal.expects(:report_error).twice.with(instance_of(SyncMemoryMonitor::HighMemory)).yields(transaction)

    url = "https://api.github.com/repos/#{repo.full_name}/issues"
    issue = { id: 123, number: 1, title: 'Example', user: { login: 'alice' },
              labels: [], assignees: [], state: 'open', locked: false, comments: 0,
              created_at: 1.day.ago.iso8601, updated_at: 1.hour.ago.iso8601 }
    stub_request(:get, url).with(query: hash_including('state' => 'all')).to_return(
      body: [issue].to_json, headers: { 'Content-Type' => 'application/json', 'Link' => %(<#{url}?page=2>; rel="next") }
    )
    stub_request(:get, "#{url}?page=2").to_return do
      Thread.new { 3.times { monitor.sample } }.value
      { body: '[]', headers: { 'Content-Type' => 'application/json' } }
    end

    SyncIssuesWorker.new.perform(job.id, true)
    assert_equal 'complete', job.reload.status, job.results.inspect
    monitor.sample

    assert_equal [2100, 4100], snapshots.map { |snapshot| snapshot[:rss_mib] }
    sync = snapshots.first[:syncs].sole
    assert_equal job.id, sync[:job_id]
    assert_equal repo.full_name, sync[:repository]
    assert_equal 1, sync[:pages]
    assert_equal 1, sync[:issues]
    assert_not_empty sync[:backtrace]
    assert_empty snapshots.last[:syncs]
  end
end
