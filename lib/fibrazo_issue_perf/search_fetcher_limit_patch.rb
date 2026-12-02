# frozen_string_literal: true

# Tope de resultados por ambito en /search (Redmine::Search::Fetcher).
#
# Causa raiz: SearchController crea el Fetcher SIN :limit, y el core
# (acts_as_searchable#fetch_ranks_and_ids) solo aplica LIMIT cuando
# options[:limit] esta presente. Resultado: cada /search materializa en
# Ruby TODOS los pares [rank, id] de cada ambito (issues + custom_values
# de 5M filas + journals + resto de tipos), con ORDER/DISTINCT sin tope
# en SQL y union+sort en Ruby. Con N usuarios concurrentes los hilos Puma
# se quedan clavados segundos por request y la cola colapsa (p95 7-11s).
#
# Fix: inyectar options[:limit] (via soportada por el core: cada ambito
# hace reorder+limit+distinct+pluck y la union Ruby ya trunca a :limit).
# Para consultas normales (< tope coincidencias por ambito) los
# resultados son IDENTICOS; solo consultas patologicas (>2000 matches
# por ambito) quedan acotadas, que es el objetivo.
module FibrazoIssuePerf
  module SearchFetcherLimitPatch
    # Tope por ambito: cubre 200 paginas de 10. Por encima es ruido.
    PER_SCOPE_LIMIT = 2000

    def initialize(question, user, scope, projects, options = {})
      options = options ? options.dup : {}
      options[:limit] ||= PER_SCOPE_LIMIT
      super(question, user, scope, projects, options)
    end
  end
end

unless Redmine::Search::Fetcher.ancestors.include?(FibrazoIssuePerf::SearchFetcherLimitPatch)
  Redmine::Search::Fetcher.prepend(FibrazoIssuePerf::SearchFetcherLimitPatch)
end
