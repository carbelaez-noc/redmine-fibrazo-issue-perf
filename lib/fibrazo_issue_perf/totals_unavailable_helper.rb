# frozen_string_literal: true

# P4: render explicito del total no disponible.
#
# Cuando Query#total_with_scope degrada por timeout devuelve
# TotalsCachePatch::TotalUnavailable. Sin este parche el pie intentaria
# formatear ese objeto como horas/numero y mostraria vacio o reventaria.
# Aqui se muestra "n/d" con un title explicativo: nunca un total incompleto
# presentado como si fuera el valor correcto.
module FibrazoIssuePerf
  module TotalsUnavailableHelper
    def total_tag(column, value)
      if defined?(FibrazoIssuePerf::TotalsCachePatch::TotalUnavailable) &&
         value.is_a?(FibrazoIssuePerf::TotalsCachePatch::TotalUnavailable)
        label = content_tag('span', "#{column.caption}:")
        val = content_tag('span', 'n/d', :class => 'value',
                          :title => 'Total no disponible: el calculo excedio el tiempo maximo de consulta')
        return content_tag('span', label + ' ' + val,
                           :class => "total-for-#{column.name.to_s.dasherize} total-unavailable")
      end
      super
    end
  end
end
