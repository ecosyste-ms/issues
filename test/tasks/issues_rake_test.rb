require 'test_helper'
require 'rake'

class IssuesRakeTest < ActiveSupport::TestCase
  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?('issues:reconcile')
    @task = Rake::Task['issues:reconcile']
    @task.reenable
  end

  test 'reconcile performs a full repository reconciliation' do
    host = create_or_find_github_host
    repository = create(:repository, host: host, full_name: 'observablehq/notebook-kit')
    Repository.any_instance.expects(:reconcile).once

    output, = capture_io { @task.invoke('GitHub', repository.full_name) }

    assert_includes output, "Reconciled #{repository.full_name}"
  end

  test 'delete_gharchive_duplicates deletes replaced archive rows' do
    task = Rake::Task['issues:delete_gharchive_duplicates']
    task.reenable
    host = create_or_find_github_host
    repository = create(:repository, host: host)
    duplicate = create(:issue, repository: repository, number: 1, pull_request: true, node_id: nil)
    create(:issue, repository: repository, number: 1, pull_request: true, node_id: 'PR_1')

    output, = capture_io { task.invoke }

    assert_includes output, 'Deleted 1 duplicate pull request rows'
    refute Issue.exists?(duplicate.id)
  end

  test 'delete_misplaced_github_rows reports the deleted count' do
    task = Rake::Task['issues:delete_misplaced_github_rows']
    task.reenable
    host = create_or_find_github_host
    repository = create(:repository, host: host)
    create(:issue, repository: repository, number: 11079, node_id: 'PR_kwDOAiM0fc6p3Oet')
    %w[PR_kwDOAiM0fc6p3Oeu PR_kwDOAiM0fc6p3Oev PR_kwDOAiM0fc6p3Oew PR_kwDOAiM0fc6p3Oex PR_kwDOAiM0fc6p3Oey
       PR_kwDOAiM0fc6p3Oez PR_kwDOAiM0fc6p3Oe0 PR_kwDOAiM0fc6p3Oe1 PR_kwDOAiM0fc6p3Oe2].each_with_index do |node_id, i|
      create(:issue, repository: repository, number: 11463 + i, node_id: node_id)
    end
    misplaced = create(:issue, repository: repository, number: 11079, node_id: 'PR_kwDOC4MXqs5QpOOO')

    output, = capture_io { task.invoke }

    assert_includes output, 'Deleted 1 misplaced rows'
    refute Issue.exists?(misplaced.id)
  end

  test 'backfill_gitlab_merge_request_uuids reports updated rows' do
    task = Rake::Task['issues:backfill_gitlab_merge_request_uuids']
    task.reenable
    host = create(:host, kind: 'gitlab', name: 'gitlab.com', url: 'https://gitlab.com')
    repository = create(:repository, host: host)
    legacy = create(:issue, repository: repository, host: host, uuid: '123', pull_request: true)

    output, = capture_io { task.invoke }

    assert_includes output, 'Updated 1 GitLab merge request uuids, deleted 0 duplicate rows'
    assert_equal 'mr-123', legacy.reload.uuid
  end

  test 'backfill resume cursor applies only to the interrupted host' do
    task = Rake::Task['issues:backfill_gitlab_merge_request_uuids']
    task.reenable
    first_host = create(:host, kind: 'gitlab', name: 'first.example', url: 'https://first.example')
    interrupted_host = create(:host, kind: 'gitlab', name: 'interrupted.example', url: 'https://interrupted.example')
    later_host = create(:host, kind: 'gitlab', name: 'later.example', url: 'https://later.example')
    first_repository = create(:repository, host: first_host)
    later_repository = create(:repository, host: later_host)
    first_row = create(:issue, repository: first_repository, host: first_host, uuid: '123', pull_request: true)
    later_row = create(:issue, repository: later_repository, host: later_host, uuid: '456', pull_request: true)

    capture_io { task.invoke("#{interrupted_host.name}:999999999") }

    assert_equal '123', first_row.reload.uuid
    assert_equal 'mr-456', later_row.reload.uuid
  end

  test 'reconcile aborts without repository arguments' do
    assert_raises(SystemExit) do
      capture_io { @task.invoke }
    end
  end
end
