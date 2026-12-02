# frozen_string_literal: true

# API N+1: IssueQuery#issues solo precarga priority/status/project, pero el
# serializador api (index.api.rsb) toca por issue: tracker, author,
# assigned_to, category, fixed_version y custom_values+custom_field
# (~100 queries reales por pagina de 100 en PROD: 544 queries/req en DEV).
#
# Este wrapper agrega esos includes al scope. `includes` sin condiciones
# sobre columnas asociadas hace preload (SELECTs agrupados), no JOINs:
# no duplica filas, no cambia el SQL principal, no altera filtros,
# orden, paginacion, permisos ni el JSON resultante. Solo elimina N+1.
#
# Las horas (spent/total) ya las precarga el core en format.api via
# Issue.load_visible_spent_hours (con chequeo de permisos).
#
# IMPLEMENTACION (FASE B): captura directa del UnboundMethod vigente +
# define_method, en lugar de prepend+super. Motivo: redmine_expert_checklists
# aplica UnboundMethod-capture + define_method(:issues) DESPUES de este
# plugin (carga alfabetica f < r). Con prepend+super, su `original_issues`
# capturaba este wrapper y `super` volvia a caer en su wrapper -> recursion
# infinita (SystemStackError -> 502 en issues.json). Con captura directa el
# wrapper guarda referencia fija a la implementacion previa (core) y nunca
# re-entra a la cadena: checklists -> este wrapper -> core termina siempre,
# en cualquier orden de carga. Comportamiento identico: mismos includes,
# aplicados una sola vez.
module FibrazoIssuePerf
  module ApiPreloadPatch
    # NOTA FASE2-ABD (2026-11-09): NO re-agregar :parent aqui. El self-join
    # "parents_issues" vuelve ambiguo el SQL sin calificar del calendario
    # core (start_date/due_date) -> PG::AmbiguousColumn 500. Solo 1/107k
    # issues tiene padre; el N+1 de parent se asume (<=1 query/pagina).
    API_PRELOADS = [
      :tracker,
      :author,
      :assigned_to,
      :category,
      :fixed_version,
      { :custom_values => :custom_field }
    ].freeze

    def self.apply!(base = IssueQuery)
      return if base.instance_variable_get(:@fibrazo_api_preload_applied)

      original = base.instance_method(:issues)
      preloads = API_PRELOADS
      base.send(:define_method, :issues) do |options = {}|
        options = options ? options.dup : {}
        options[:include] = ((options[:include] || []) + preloads).uniq
        original.bind(self).call(options)
      end
      base.instance_variable_set(:@fibrazo_api_preload_applied, true)
    end
  end
end

# init.rb se re-ejecuta en cada to_prepare (igual que expert_checklists);
# apply! es idempotente y re-captura tras un reload de clases en dev.
FibrazoIssuePerf::ApiPreloadPatch.apply!
