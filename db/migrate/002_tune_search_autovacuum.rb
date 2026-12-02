# frozen_string_literal: true

# Mantenimiento de estadisticas del planificador para tablas calientes.
# Sin ANALYZE fresco el planner subestima custom_values (5M+ filas) y
# elige seq scans donde el bitmap trigram ganaria. ANALYZE no bloquea
# lecturas/escrituras; el ALTER solo baja el umbral de auto-analyze para
# que no se vuelva a desfasar con el crecimiento (118k issues / 6M CV).
class TuneSearchAutovacuum < ActiveRecord::Migration[6.1]
  TABLES = %w[issues custom_values journals attachments].freeze

  def up
    TABLES.each do |t|
      execute "ALTER TABLE #{t} SET (autovacuum_analyze_scale_factor = 0.02)"
    end
    TABLES.each do |t|
      execute "ANALYZE #{t}"
    end
  end

  def down
    TABLES.each do |t|
      execute "ALTER TABLE #{t} RESET (autovacuum_analyze_scale_factor)"
    end
  end
end
