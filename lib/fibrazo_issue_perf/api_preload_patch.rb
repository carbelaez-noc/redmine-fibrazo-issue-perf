# frozen_string_literal: true

# API N+1: IssueQuery#issues solo precarga priority/status/project, pero el
# serializador api (index.api.rsb) toca por issue: tracker, author,
# assigned_to, category, fixed_version, parent y custom_values+custom_field
# (~100 queries reales por pagina de 100 en PROD: 544 queries/req en DEV).
#
# Este prepend agrega esos includes al scope. `includes` sin condiciones
# sobre columnas asociadas hace preload (SELECTs agrupados), no JOINs:
# no duplica filas, no cambia el SQL principal, no altera filtros,
# orden, paginacion, permisos ni el JSON resultante. Solo elimina N+1.
#
# Las horas (spent/total) ya las precarga el core en format.api via
# Issue.load_visible_spent_hours (con chequeo de permisos).
module FibrazoIssuePerf
  module ApiPreloadPatch
    API_PRELOADS = [
      :tracker,
      :author,
      :assigned_to,
      :category,
      :fixed_version,
      :parent,
      { :custom_values => :custom_field }
    ].freeze

    def issues(options = {})
      options = options ? options.dup : {}
      options[:include] = ((options[:include] || []) + API_PRELOADS).uniq
      super(options)
    end
  end
end

unless IssueQuery.ancestors.include?(FibrazoIssuePerf::ApiPreloadPatch)
  IssueQuery.prepend(FibrazoIssuePerf::ApiPreloadPatch)
end
