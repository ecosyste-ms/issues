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

  test 'failed pushes do not block later requests' do
    repo = create(:repository, :old_sync)
    SyncIssuesWorker.expects(:perform_async).twice.raises(Redis::CannotConnectError).then.returns('replacement')
    assert_raises(Redis::CannotConnectError) { repo.sync_async }
    assert_equal 'replacement', repo.sync_async.sidekiq_id
  end
end
