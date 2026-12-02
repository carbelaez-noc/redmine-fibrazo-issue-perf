# frozen_string_literal: true

# Cache corto del COUNT de Issues#index (IssueQuery#issue_count).
#
# Causa raiz: cada render de /issues ejecuta COUNT sobre el scope filtrado
# (Index Only Scan + heap fetches sobre ~118k issues) ADEMAS de la query
# paginada. Con 80 usuarios concurrentes son 80 full-counts simultaneos
# que compiten por I/O y hilos Puma. Las FILAS devueltas nunca dependen
# del total, asi que cachear el count no cambia ningun resultado: solo el
# total mostrado puede ir hasta TTL por detras (60s por defecto).
module FibrazoIssuePerf
  module IssueCountCachePatch
    DEFAULT_TTL = 60

    def self.ttl
      Integer(ENV.fetch('FIBRAZO_COUNT_CACHE_TTL', DEFAULT_TTL.to_s))
    rescue StandardError
      DEFAULT_TTL
    end

    def self.cache_key(query, user_id)
      fp = count_fingerprint(query)
      "fibrazo_issue_perf/issue_count/#{fp}/u#{user_id}"
    end

    # Huella estable del scope contado: proyecto + filtros + orden +
    # agrupacion + columnas. Si no se puede serializar, cae a object_id
    # (sin colisiones falsas: cada instancia cuenta por separado).
    def self.count_fingerprint(query)
      parts = [
        query.class.name,
        (query.project ? query.project.id : 'global'),
        query.filters.respond_to?(:to_h) ? query.filters.to_h.to_s : query.filters.to_s,
        query.sort_criteria.to_s,
        query.group_by.to_s,
        Array(query.column_names).join(',')
      ]
      Digest::MD5.hexdigest(parts.join('|'))
    rescue StandardError
      "oid#{query.object_id}"
    end

    def issue_count
      ttl = FibrazoIssuePerf::IssueCountCachePatch.ttl
      return super if ttl <= 0

      key = FibrazoIssuePerf::IssueCountCachePatch.cache_key(self, User.current&.id)
      Rails.cache.fetch(key, expires_in: ttl) { super() }
    end
  end
end

unless IssueQuery.ancestors.include?(FibrazoIssuePerf::IssueCountCachePatch)
  IssueQuery.prepend(FibrazoIssuePerf::IssueCountCachePatch)
end
