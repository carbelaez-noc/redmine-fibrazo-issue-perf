# frozen_string_literal: true

# Btree compuesto para el ORDER BY de /search.
#
# Causa raiz: acts_as_searchable#fetch_ranks_and_ids hace
#   reorder(created_on: :desc, id: :desc).limit(n).distinct.pluck(...)
# en CADA subconsulta (columnas, custom_values 6M filas, journals,
# attachments). Solo existia index_issues_on_created_on (una columna):
# el planner ordena por (created_on, id) con Sort encima del Bitmap Heap
# Scan en vez de servir el top-N directo del indice.
# CREATE INDEX CONCURRENTLY: sin bloqueos de escritura. Solo DDL.
class AddIssuesCreatedOnIdIndex < ActiveRecord::Migration[6.1]
  disable_ddl_transaction!

  def up
    execute <<~SQL
      CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_issues_created_on_id
        ON issues (created_on DESC, id DESC)
    SQL
    execute 'ANALYZE issues'
  end

  def down
    execute 'DROP INDEX CONCURRENTLY IF EXISTS idx_issues_created_on_id'
  end
end
