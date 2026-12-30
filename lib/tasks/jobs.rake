namespace :jobs do
  desc "Check status of in-progress jobs"
  task check_status: :environment do
    Job.check_statuses
  end

  desc 'clean up old jobs'
  task clean_up: :environment do
    Job.clean_up
  end

  desc 'Count repeated and already covered syncs among the oldest 1,000 default jobs'
  task sync_backlog: :environment do
    puts IssueSyncBacklog.report.to_json
  end
end
