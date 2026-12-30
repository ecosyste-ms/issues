class PendingIssueSync
  def initialize(url)
    @url = url
    canonical = url.to_s
    canonical = canonical.downcase.chomp('/') if canonical.match?(%r{\Ahttps?://[^@/?#]+/[^?#]+\z}i)
    @digest = Digest::SHA256.hexdigest(canonical)
  end

  def enqueue(ip, priority = false)
    key = queue_key(priority)
    3.times do
      pending = lookup(queue_key(true))
      pending ||= lookup(key) unless priority
      return pending if pending

      job = Job.create(url: @url, status: 'pending', ip: ip)
      return job unless job.persisted?

      begin
        unless REDIS.set(key, job.id, nx: true, ex: 1.day.to_i)
          job.delete
          next
        end

        job.sync_issues_async(priority)
        raise 'Failed to enqueue issue sync' if job.sidekiq_id.blank?
      rescue StandardError
        job.update!(status: 'error')
        release(key, job.id)
        raise
      end
      return job
    end
    raise 'Issue sync reservation changed repeatedly'
  end

  def lookup(key)
    id = REDIS.get(key)
    return unless id

    job = Job.find_by(id: id)
    return job if job&.in_progress?

    release(key, id)
    nil
  end

  def release(key, id)
    REDIS.eval("if redis.call('GET', KEYS[1]) == ARGV[1] then return redis.call('DEL', KEYS[1]) end", keys: [key], argv: [id])
  end

  def queue_key(priority)
    "issues:#{Rails.env}:pending:#{priority ? 'high_priority' : 'default'}:#{@digest}"
  end
end
