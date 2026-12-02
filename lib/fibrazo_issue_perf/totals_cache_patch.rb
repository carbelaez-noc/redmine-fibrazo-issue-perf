# frozen_string_literal: true

# Cache corto de los totales del pie de /issues (Query#total_with_scope) con
# degradacion ACOTADA a timeouts recuperables.
#
# Causa raiz: cada render de /issues calcula 2 SUM sobre la tabla gigante
# (custom_values ~6M filas + time_entries) ADEMAS del COUNT y la query
# paginada. En PROD con PG/RDS bajo carga cada agregado cuesta ~0.5s y los
# hilos Puma se saturan (p95 17.8s). Las FILAS devueltas nunca dependen de los
# totales, asi que cachearlos no cambia ningun resultado: solo los valores del
# pie pueden ir hasta TTL por detras (60s por defecto).
#
# P4 (2026-11-09): la version anterior degradaba CUALQUIER
# ActiveRecord::StatementInvalid a nil, lo que podia ocultar defectos de
# esquema, permisos o sintaxis. Ahora solo se degradan los errores de
# cancelacion por timeout (SQLSTATE 57014 / PG::QueryCanceled /
# ActiveRecord::QueryCanceled); el resto se propaga sin cambios.
# El pie muestra entonces "n/d" (estado explicito de total no disponible),
# nunca un total incompleto presentado como correcto.
#
# P4-R1 (2026-11-09): se RESTAURA el fallback de cache que tenia PROD 0.3.2.
# Sin el, un fallo de Redis (Redis::CannotConnectError) propagaba y convertia
# /issues en un 500. Ahora cualquier fallo de la capa de cache devuelve
# `super` (calculo sin cache, que es el comportamiento previo) y abre un
# cortacircuitos corto para no encadenar timeouts de Redis columna a columna.
# Deliberadamente NO se captura StandardError: solo los errores de transporte
# de Redis y los de socket, para no ocultar defectos funcionales.
module FibrazoIssuePerf
  module TotalsCachePatch
    DEFAULT_TTL = 60
    # Un total no disponible se recuerda muy poco: evita repetir el timeout de
    # 45s en cada columna y en cada request seguido, sin mentir sobre el valor.
    UNAVAILABLE_TTL = 15
    TIMEOUT_SQLSTATES = %w[57014].freeze
    # Ventana del cortacircuitos de cache: durante este tiempo no se vuelve a
    # intentar Redis y se calcula directo (comportamiento de PROD 0.3.2).
    CACHE_DOWN_S = 30

    # Errores de TRANSPORTE de la capa de cache. Se enumeran uno a uno a
    # proposito: nada de `rescue StandardError`, que ocultaria errores reales.
    CACHE_ERRORS = [].tap do |list|
      %w[
        Redis::BaseError
        Redis::BaseConnectionError
        Redis::CannotConnectError
        Redis::TimeoutError
        Redis::ConnectionError
      ].each do |name|
        begin
          list << Object.const_get(name)
        rescue NameError
          nil
        end
      end
      list << Errno::ECONNREFUSED
      list << Errno::ECONNRESET
      list << Errno::ETIMEDOUT
      list << Errno::EHOSTUNREACH
      list << IOError
    end.uniq.freeze

    # Marcador explicito devuelto por total_with_scope cuando el calculo se
    # cancela por timeout. Es "hash-like" para no romper los totales agrupados.
    class TotalUnavailable
      attr_reader :column_key, :sqlstate, :elapsed_ms

      def initialize(column_key, sqlstate: nil, elapsed_ms: nil)
        @column_key = column_key
        @sqlstate = sqlstate
        @elapsed_ms = elapsed_ms
      end

      def [](_key) = self
      def keys = []
      def each; end
      def to_h = {}
      def empty? = true
      def to_s = ''

      def as_json(*)
        { 'unavailable' => true, 'column' => column_key.to_s, 'reason' => 'statement_timeout' }
      end
    end

    def self.ttl
      Integer(ENV.fetch('FIBRAZO_TOTALS_CACHE_TTL', DEFAULT_TTL.to_s))
    rescue StandardError
      DEFAULT_TTL
    end

    # --- cortacircuitos de cache (estado por proceso, compartido por hilos) ---
    @cache_down_until = nil

    def self.cache_down?
      t = @cache_down_until
      return false if t.nil?

      Process.clock_gettime(Process::CLOCK_MONOTONIC) < t
    end

    def self.cache_failed!(error, op)
      @cache_down_until = Process.clock_gettime(Process::CLOCK_MONOTONIC) + CACHE_DOWN_S
      Rails.logger.warn(
        "[fibrazo_issue_perf] cache no disponible op=#{op} " \
        "#{error.class}: #{error.message.to_s[0, 90]} (sin cache por #{CACHE_DOWN_S}s)"
      )
    rescue StandardError
      nil
    end

    def self.cache_ok!
      @cache_down_until = nil
    end

    # True solo si el fallo es una cancelacion por timeout del motor.
    def self.recoverable_timeout?(error)
      seen = []
      current = error
      while current && !seen.include?(current.object_id) && seen.size < 5
        seen << current.object_id
        return true if defined?(::PG::QueryCanceled) && current.is_a?(::PG::QueryCanceled)
        return true if defined?(::ActiveRecord::QueryCanceled) && current.is_a?(::ActiveRecord::QueryCanceled)

        sqlstate =
          if current.respond_to?(:result) && current.result.respond_to?(:error_field)
            begin
              current.result.error_field(::PG::PG_DIAG_SQLSTATE)
            rescue StandardError
              nil
            end
          end
        return true if sqlstate && TIMEOUT_SQLSTATES.include?(sqlstate.to_s)

        message = current.message.to_s
        return true if message.include?('statement timeout')
        return true if message.include?('canceling statement due to statement timeout')
        return true if message.include?('query canceled')
        return true if message.include?('cancelled on user request')

        current = current.respond_to?(:cause) ? current.cause : nil
      end
      false
    end

    def self.sqlstate_of(error)
      current = error
      5.times do
        break unless current
        if current.respond_to?(:result) && current.result.respond_to?(:error_field)
          begin
            state = current.result.error_field(::PG::PG_DIAG_SQLSTATE)
            return state if state
          rescue StandardError
            nil
          end
        end
        current = current.respond_to?(:cause) ? current.cause : nil
      end
      nil
    end

    def total_with_scope(column, scope)
      ttl = FibrazoIssuePerf::TotalsCachePatch.ttl
      return super if ttl <= 0

      col_key = column_key_for(column)

      # Cortacircuitos: con el cache caido no se reintenta Redis en cada
      # columna; se calcula sin cache (comportamiento de PROD 0.3.2).
      return super if FibrazoIssuePerf::TotalsCachePatch.cache_down?

      fp = Digest::MD5.hexdigest("#{User.current&.id}/#{col_key}/#{scope.to_sql}")
      key = "fibrazo_issue_perf/issue_total/#{fp}/u#{User.current&.id}"
      unavailable_key = "#{key}/unavailable"
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      begin
        if Rails.cache.exist?(unavailable_key)
          return FibrazoIssuePerf::TotalsCachePatch::TotalUnavailable.new(col_key)
        end
      rescue *CACHE_ERRORS => e
        FibrazoIssuePerf::TotalsCachePatch.cache_failed!(e, 'exist?')
        begin
          return super
        rescue ::ActiveRecord::StatementInvalid => e2
          # Redis caido y PostgreSQL agotado en la misma peticion.
          return degrade_or_raise(e2, col_key, started, ttl, nil)
        end
      end

      begin
        value = Rails.cache.fetch(key, expires_in: ttl) { super }
        FibrazoIssuePerf::TotalsCachePatch.cache_ok!
        value
      rescue ::ActiveRecord::StatementInvalid => e
        degrade_or_raise(e, col_key, started, ttl, unavailable_key)
      rescue *CACHE_ERRORS => e
        # Fallback restaurado (PROD 0.3.2): sin cache se calcula igual.
        FibrazoIssuePerf::TotalsCachePatch.cache_failed!(e, 'fetch')
        begin
          super
        rescue ::ActiveRecord::StatementInvalid => e2
          # Redis caido Y PostgreSQL agotado a la vez: degradar por timeout,
          # sin intentar escribir el marcador (no hay cache donde escribirlo).
          degrade_or_raise(e2, col_key, started, ttl, nil)
        end
      end
    end

    private

    # Convierte un timeout recuperable en `n/d`; cualquier otro error SQL se
    # propaga intacto (42703, 42501, sintaxis...).
    def degrade_or_raise(error, col_key, started, ttl, unavailable_key)
      raise unless FibrazoIssuePerf::TotalsCachePatch.recoverable_timeout?(error)

      elapsed = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round
      state = FibrazoIssuePerf::TotalsCachePatch.sqlstate_of(error)
      Rails.logger.warn(
        '[fibrazo_issue_perf] total no disponible ' \
        "columna=#{col_key} motivo=statement_timeout sqlstate=#{state || '-'} " \
        "ms=#{elapsed} user_id=#{User.current&.id || '-'} query=#{respond_to?(:id) ? id : '-'}"
      )
      if unavailable_key
        begin
          Rails.cache.write(unavailable_key, true, expires_in: [ttl, UNAVAILABLE_TTL].min)
        rescue *CACHE_ERRORS => e2
          FibrazoIssuePerf::TotalsCachePatch.cache_failed!(e2, 'write')
        end
      end
      FibrazoIssuePerf::TotalsCachePatch::TotalUnavailable.new(col_key, sqlstate: state, elapsed_ms: elapsed)
    end

    def column_key_for(column)
      if column.is_a?(QueryCustomFieldColumn)
        "cf#{column.custom_field.id}"
      elsif column.is_a?(QueryColumn)
        column.name.to_s
      else
        column.to_s
      end
    end
  end
end

unless IssueQuery.ancestors.include?(FibrazoIssuePerf::TotalsCachePatch)
  IssueQuery.prepend(FibrazoIssuePerf::TotalsCachePatch)
end