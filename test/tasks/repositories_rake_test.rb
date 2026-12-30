require 'test_helper'
require 'rake'

class RepositoriesRakeTest < ActiveSupport::TestCase
  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?('repositories:sync_least_recent')
    @task = Rake::Task['repositories:sync_least_recent']
    @task.reenable
  end

  test 'sync_least_recent queues never-synced repositories first' do
    Sidekiq::Queue.stubs(:new).with('default').returns(stub(size: 0))
    host = create(:host, kind: 'gitlab', name: 'gitlab.com', url: 'https://gitlab.com')
    synced = create(:repository, host: host, full_name: 'group/synced', last_synced_at: 3.days.ago)
    never = create(:repository, host: host, full_name: 'group/never', last_synced_at: nil)

    @task.invoke

    assert_equal [never.html_url, synced.html_url], Job.order(:created_at).pluck(:url)
  end

  test 'only fills the remaining space in the default queue' do
    Sidekiq::Queue.stubs(:new).with('default').returns(stub(size: 2_999))
    host = create(:host, kind: 'gitlab')
    create(:repository, :old_sync, host: host)
    never = create(:repository, :not_synced, host: host)

    @task.invoke

    assert_equal [never.html_url], Job.pluck(:url)
  end

  test 'skips repository selection when the default queue is full' do
    Sidekiq::Queue.stubs(:new).with('default').returns(stub(size: 3_000))
    create(:repository, :not_synced)

    assert_no_queries_match(/FROM "repositories"/) { @task.invoke }
    assert_empty Job.all
  end
end
