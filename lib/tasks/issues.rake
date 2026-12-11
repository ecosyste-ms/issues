namespace :issues do
  desc 'Fully reconcile a GitHub repository from the issues API'
  task :reconcile, [:host_name, :full_name] => :environment do |_task, args|
    unless args[:host_name].present? && args[:full_name].present?
      abort 'Usage: bin/rails issues:reconcile[GitHub,owner/repository]'
    end

    host = Host.find_by_name!(args[:host_name])
    repository = host.repositories.find_by!('lower(full_name) = ?', args[:full_name].downcase)
    repository.reconcile

    puts "Reconciled #{repository.full_name}: #{repository.issues_count} issues, #{repository.pull_requests_count} pull requests"
  end

  desc 'Delete GH Archive pull request rows that the issues API has replaced; pass a start id to resume'
  task :delete_gharchive_duplicates, [:from_id] => :environment do |_task, args|
    host = Host.find_by_name!('GitHub')
    from_id = args[:from_id].to_i
    deleted = Issue.delete_gharchive_duplicates(host, from_id: from_id) do |next_id, total|
      puts "next id #{next_id}: #{total} deleted" if (next_id - from_id) % 1_000_000 == 0
    end
    puts "Deleted #{deleted} duplicate pull request rows"
  end

  desc 'Delete GitHub rows attached to the wrong repository by a uuid collision; pass a start id to resume'
  task :delete_misplaced_github_rows, [:from_id] => :environment do |_task, args|
    host = Host.find_by_name!('GitHub')
    from_id = args[:from_id].to_i
    deleted = Issue.delete_misplaced_github_rows(host, from_id: from_id) do |next_id, total|
      puts "next id #{next_id}: #{total} deleted" if (next_id - from_id) % 1_000_000 == 0
    end
    puts "Deleted #{deleted} misplaced rows"
  end

  desc 'Prefix legacy GitLab merge request uuids; pass host:start_id to resume'
  task :backfill_gitlab_merge_request_uuids, [:cursor] => :environment do |_task, args|
    cursor = args[:cursor].to_s
    abort 'Resume cursor must be host:start_id' if cursor.present? && !cursor.include?(':')
    cursor_host, cursor_id = cursor.split(':', 2)
    resume_host_found = cursor_host.blank?
    totals = Hash.new(0)
    Host.where('lower(kind) = ?', 'gitlab').find_each do |host|
      from_id = 0
      unless resume_host_found
        next unless host.name == cursor_host
        resume_host_found = true
        from_id = cursor_id.to_i
      end

      result = Issue.backfill_gitlab_merge_request_uuids(host, from_id: from_id) do |next_id, updated, deleted|
        puts "#{host.name}: next cursor #{host.name}:#{next_id}: #{updated} updated, #{deleted} duplicates deleted" if (next_id - from_id) % 1_000_000 == 0
      end
      totals[:updated] += result[:updated]
      totals[:deleted] += result[:deleted]
      puts "#{host.name}: updated #{result[:updated]} merge request uuids, deleted #{result[:deleted]} duplicate rows"
    end
    abort "GitLab host not found in resume cursor: #{cursor_host}" unless resume_host_found
    puts "Updated #{totals[:updated]} GitLab merge request uuids, deleted #{totals[:deleted]} duplicate rows"
  end
end
