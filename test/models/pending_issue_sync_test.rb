require 'test_helper'

class PendingIssueSyncTest < ActiveSupport::TestCase
  test 'a priority request bypasses the default queue and subsequent requests share it' do
    repo = create(:repository, :old_sync)
    assert_difference 'SyncIssuesWorker.jobs.size', 2 do
      repo.sync_async
      urgent = repo.host.sync_repository_async(repo.full_name, '127.0.0.1', true)
      assert_equal 'high_priority', SyncIssuesWorker.jobs.last['queue']
      assert_equal SyncIssuesWorker.jobs.last['jid'], urgent.sidekiq_id
      assert_equal urgent, repo.sync_async
      assert_equal urgent, repo.sync_async('127.0.0.1', true)
    end
  end

  test 'polling a retrying sync keeps its reservation' do
    repo = create(:repository, :old_sync)
    job = repo.sync_async
    Sidekiq::Status.expects(:status).with(job.sidekiq_id).returns(:retrying)
    job.check_status

    assert_equal 'retrying', job.reload.status
    assert_equal job, repo.sync_async
  end

  test 'a failed JID write keeps the queued job pending' do
    repo = create(:repository, :old_sync)
    Job.any_instance.expects(:update!).with(sidekiq_id: 'queued').raises(ActiveRecord::StatementInvalid)
    SyncIssuesWorker.expects(:perform_async).once.returns('queued')
    assert_raises(ActiveRecord::StatementInvalid) { repo.sync_async }

    job = Job.find_by!(url: repo.html_url)
    assert_equal 'pending', job.status
    assert_equal job, repo.sync_async
  end

  test 'failed pushes do not block later requests' do
    repo = create(:repository, :old_sync)
    SyncIssuesWorker.expects(:perform_async).twice.raises(Redis::CannotConnectError).then.returns('replacement')
    assert_raises(Redis::CannotConnectError) { repo.sync_async }
    assert_equal 'replacement', repo.sync_async.sidekiq_id
  end
end
