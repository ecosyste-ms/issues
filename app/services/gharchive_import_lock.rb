class GharchiveImportLock
  KEY = "issues:#{Rails.env}:gharchive:import_recent"
  TTL = 15.minutes.to_i
  RENEW = "if redis.call('GET', KEYS[1]) == ARGV[1] then return redis.call('EXPIRE', KEYS[1], ARGV[2]) end"
  RELEASE = "if redis.call('GET', KEYS[1]) == ARGV[1] then return redis.call('DEL', KEYS[1]) end"

  def initialize
    @token = SecureRandom.hex(16)
  end

  def synchronize
    acquired = REDIS.set(KEY, @token, nx: true, ex: TTL)
    return puts 'Skipping gharchive:import_recent because another import is running' unless acquired

    # One host count can take longer than the lease.
    stop = Queue.new
    heartbeat = Thread.new do
      until stop.pop(timeout: 60)
        begin
          break unless renew
        rescue Redis::BaseError => error
          Rails.logger.warn("Could not renew archive lock: #{error.class}")
        end
      end
    end
    yield self
  ensure
    if acquired
      stop << true
      heartbeat&.join
      REDIS.eval(RELEASE, keys: [KEY], argv: [@token])
    end
  end

  def renew
    REDIS.eval(RENEW, keys: [KEY], argv: [@token, TTL]) == 1
  end

  def verify!
    raise 'Lost gharchive:import_recent lock' unless renew
  end
end
