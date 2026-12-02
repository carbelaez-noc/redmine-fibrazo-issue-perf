# frozen_string_literal: true

# Blindaje anti-colapso para exports pesados (CSV/XLSX issues + XLS plugin).
#
# Mecanismo: admision con contador atomico en Redis. Solo los exports
# PESADOS (mas de MIN_ROWS filas) toman cupo; los livianos pasan directo.
# Si ya hay MAX concurrentes, se responde 429 + Retry-After en ms, sin
# amarrar un worker Puma minutos (ese era el colapso: 3 exports de 79k
# filas x 42 cols dejaban sin hilos al resto).
#
# Fail-open: sin Redis o ante cualquier error, se permite (nunca se rompe
# un export por el guardian). TTL de seguridad por si un proceso muere sin
# liberar. Todo sintonizable por ENV sin reiniciar codigo.
module FibrazoIssuePerf
  module ExportAdmission
    KEY = 'fibrazo/export/heavy_inflight/v1'.freeze
    TTL_S = 600
    RETRY_AFTER_S = 30
    MAX_DEFAULT = 2
    MAX_MIN = 1
    MAX_MAX = 8
    MIN_ROWS_DEFAULT = 1000

    LUA_ACQUIRE = <<~LUA.freeze
      local cur = tonumber(redis.call('get', KEYS[1]) or '0')
      local limit = tonumber(ARGV[1])
      if cur >= limit then
        return 0
      end
      redis.call('incr', KEYS[1])
      redis.call('pexpire', KEYS[1], tonumber(ARGV[2]))
      return 1
    LUA

    class << self
      def max_concurrent
        n = Integer(ENV.fetch('FIBRAZO_EXPORT_MAX_CONCURRENT', MAX_DEFAULT)) rescue MAX_DEFAULT
        [[n, MAX_MIN].max, MAX_MAX].min
      end

      def min_rows
        n = Integer(ENV.fetch('FIBRAZO_EXPORT_GUARD_MIN_ROWS', MIN_ROWS_DEFAULT)) rescue MIN_ROWS_DEFAULT
        n < 0 ? MIN_ROWS_DEFAULT : n
      end

      def retry_after
        RETRY_AFTER_S
      end

      def inflight
        with_redis(0) { |r| r.get(KEY).to_i }
      end

      # true = hay cupo (toma el slot); false = saturado. Fail-open: true.
      def acquire!
        with_redis(true) do |r|
          r.eval(LUA_ACQUIRE, keys: [KEY], argv: [max_concurrent, TTL_S * 1000]) == 1
        end
      end

      def release!
        with_redis(nil) do |r|
          v = r.decr(KEY).to_i
          r.del(KEY) if v <= 0
          nil
        end
      end

      def deny!(controller, count)
        controller.response.headers['Retry-After'] = RETRY_AFTER_S.to_s
        controller.render(
          plain: "Exportacion pesada (#{count} filas) en cola: ya hay " \
                 "#{max_concurrent} exportaciones en curso. Reintente en " \
                 "#{RETRY_AFTER_S}s o reduzca el filtro.",
          status: :too_many_requests
        )
        false
      end

      private

      def redis
        Thread.current[:fibrazo_export_redis] ||= begin
          require 'redis'
          ::Redis.new(
            url: ENV.fetch('REDIS_URL', 'redis://127.0.0.1:6379/0'),
            connect_timeout: 1, read_timeout: 1, write_timeout: 1
          )
        end
      end

      def with_redis(fallback = nil)
        r = redis
        return fallback if r.nil?

        yield(r)
      rescue ::Redis::BaseConnectionError, ::Redis::CannotConnectError,
             ::Redis::TimeoutError, ::Redis::BaseError,
             Errno::ECONNREFUSED, Errno::EHOSTUNREACH, Errno::ETIMEDOUT,
             IOError, SocketError => e
        Thread.current[:fibrazo_export_redis] = nil
        Rails.logger.warn("[fibrazo_issue_perf] export_admission redis caido: #{e.class}") rescue nil
        fallback
      rescue StandardError
        fallback
      end
    end
  end
end
