require 'test_helper'

class IssueSyncBacklogTest < ActiveSupport::TestCase
  test 'counts only incremental jobs covered by a later successful sync' do
    repo = create(:repository)
    failed = create(:repository, :with_error, host: repo.host)
    old = create(:job, url: repo.html_url.downcase, created_at: 2.hours.ago)
    recent = create(:job, url: repo.html_url)
    error = create(:job, url: failed.html_url, created_at: 2.hours.ago)
    messages = [[old.id], [recent.id], [error.id], [old.id, true], [SecureRandom.uuid]].map do |args|
      { class: 'SyncIssuesWorker', args: args }.to_json
    end
    messages << { class: 'OtherWorker', args: [old.id] }.to_json
    redis = mock
    redis.expects(:lrange).with('queue:default', -1000, -1).returns(messages)
    Sidekiq.expects(:redis).yields(redis).returns(messages)

    assert_equal({ sampled: 6, incremental: 4, resolved: 3, repeated: 1, covered: 1 }, IssueSyncBacklog.report)
    assert_equal 'pending', old.reload.status
  end
end
