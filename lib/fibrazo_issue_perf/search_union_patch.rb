# frozen_string_literal: true

# /search en UNA sola ida a PG (UNION ALL) en vez de 4 secuenciales.
#
# Causa raiz: Issue.search_result_ranks_and_ids corre hasta 4 subconsultas
# (columnas, custom_values 6M filas, journals, attachments) EN SERIE y une
# en Ruby (|= + sort + truncate). Cada /search con N hilos Puma mantiene el
# checkout de conexion y el thread clavados durante la suma de las 4.
#
# Fix: construir las MISMAS relations del core (mismo search_scope con
# permisos/visibilidad, mismo search_tokens_condition con trigram) y
# combinarlas en un solo UNION ALL con ORDER BY/LIMIT externos. La
# semantica es identica: SELECT DISTINCT por rama (= pluck distinct del
# core), uniq Ruby entre ramas (= |=), sort desc + truncate (= sort.reverse
# + [0, limit] del core). Con options[:limit] ausente no se pone LIMIT,
# igual que el core. Kill-switch sin redeploy de codigo: con
# FIBRAZO_SEARCH_UNION=0 se delega al core (requiere restart).
module FibrazoIssuePerf
  module SearchUnionPatch
    def search_result_ranks_and_ids(tokens, user = User.current, projects = nil, options = {})
      return super if ENV['FIBRAZO_SEARCH_UNION'] == '0'

      tokens = [] << tokens unless tokens.is_a?(Array)
      projects = [] << projects if projects.is_a?(Project)

      columns = searchable_options[:columns]
      columns = columns[0..0] if options[:titles_only]

      branches = []

      unless options[:attachments] == 'only'
        branches << search_scope(user, projects, options)
          .where(search_tokens_condition(columns, tokens, options[:all_words]))
        if !options[:titles_only] && searchable_options[:search_custom_fields]
          searchable_custom_fields = CustomField.where(type: "#{name}CustomField", searchable: true).to_a
          if searchable_custom_fields.any?
            fields_by_visibility = searchable_custom_fields.group_by do |field|
              field.visibility_by_project_condition(
                searchable_options[:project_key], user, "#{CustomValue.table_name}.custom_field_id"
              )
            end
            clauses = []
            fields_by_visibility.each do |visibility, fields|
              clauses << "(#{CustomValue.table_name}.custom_field_id IN (#{fields.map(&:id).join(',')}) AND (#{visibility}))"
            end
            branches << search_scope(user, projects, options)
              .joins(:custom_values)
              .where(clauses.join(' OR '))
              .where(search_tokens_condition(["#{CustomValue.table_name}.value"], tokens, options[:all_words]))
          end
        end
        branches << search_scope(user, projects, options)
          .joins(:journals)
          .where("#{Journal.table_name}.private_notes = ? OR (#{Project.allowed_to_condition(user, :view_private_notes)})", false)
          .where(search_tokens_condition(["#{Journal.table_name}.notes"], tokens, options[:all_words])) \
          if !options[:titles_only] && searchable_options[:search_journals]
      end

      if searchable_options[:search_attachments] &&
         (options[:titles_only] ? options[:attachments] == 'only' : options[:attachments] != '0')
        branches << search_scope(user, projects, options)
          .joins(:attachments)
          .where(search_tokens_condition(
            ["#{Attachment.table_name}.filename", "#{Attachment.table_name}.description"], tokens, options[:all_words]
          ))
      end

      return super if branches.empty?
      # Una sola rama y sin UNION: delegar al core evita cualquier
      # divergencia de plan/semantica en el caso trivial.
      return super if branches.size == 1 && ENV['FIBRAZO_SEARCH_UNION_SINGLE'] != '1'

      limit = options[:limit]
      table = table_name
      branch_sql = branches.map do |rel|
        q = rel.select("#{table}.created_on, #{table}.id")
               .reorder("#{table}.created_on DESC, #{table}.id DESC")
               .distinct
        q = q.limit(limit) if limit
        "(#{q.to_sql})"
      end
      # NOTA: sin LIMIT externo a proposito. El core trunca DESPUES de
      # unir+dedupar en Ruby (r |= ...; sort; [0, limit]); un LIMIT externo
      # truncaria ANTES del uniq y devolveria menos filas cuando un issue
      # matchea en varias ramas (subject + custom_values). Cada rama ya
      # viene acotada a `limit` (= fetch_ranks_and_ids del core), asi que
      # como maximo llegan ramas*limit pares [ts,id] (p.ej. 8000) y el
      # truncate final Ruby es identico al del core.
      sql = branch_sql.join(' UNION ALL ')
      sql += ' ORDER BY 1 DESC, 2 DESC'

      rows = connection.select_all(sql).map { |r| v = r.values; [v[0].to_i, v[1].to_i] }
      rows.uniq!
      rows.sort! { |a, b| b <=> a }
      rows = rows[0, limit] if limit && rows.size > limit
      rows
    end
  end
end

if defined?(Issue) && !Issue.singleton_class.ancestors.include?(FibrazoIssuePerf::SearchUnionPatch)
  Issue.singleton_class.prepend(FibrazoIssuePerf::SearchUnionPatch)
end
