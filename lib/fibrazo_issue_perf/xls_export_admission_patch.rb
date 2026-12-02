# frozen_string_literal: true

require_relative 'export_admission'

# Blindaje del XLS legacy (redmine_xls_export, fork Fibrazo): export_current
# y export_detailed construyen el .xls completo en memoria en el worker.
# Con filtros de 79k filas eso amarra Puma minutos y colapsa el resto.
# Solo los pesados (> ExportAdmission.min_rows) toman cupo; el resto pasa
# directo. Sin cupo: 429 + Retry-After en ms, sin gastar worker.
module FibrazoIssuePerf
  module XlsExportAdmissionPatch
    def export_detailed
      guard_heavy_xls { super }
    end

    def export_current
      guard_heavy_xls { super }
    end

    private

    def guard_heavy_xls
      count = xls_guard_count
      unless count && count > FibrazoIssuePerf::ExportAdmission.min_rows
        return yield
      end

      unless FibrazoIssuePerf::ExportAdmission.acquire!
        Rails.logger.warn(
          "[fibrazo_issue_perf] xls_export DENY user=#{User.current&.id} count=#{count}"
        ) rescue nil
        return FibrazoIssuePerf::ExportAdmission.deny!(self, count)
      end

      begin
        yield
      ensure
        FibrazoIssuePerf::ExportAdmission.release!
      end
    end

    # Conteo barato antes de construir nada (la accion lo recalcula igual).
    def xls_guard_count
      retrieve_query
      @query&.issue_count.to_i
    rescue StandardError
      nil
    end
  end
end

if defined?(XlsExportController) && !XlsExportController.ancestors.include?(FibrazoIssuePerf::XlsExportAdmissionPatch)
  XlsExportController.prepend(FibrazoIssuePerf::XlsExportAdmissionPatch)
end
