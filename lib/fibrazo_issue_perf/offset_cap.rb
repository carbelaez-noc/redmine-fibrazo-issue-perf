# frozen_string_literal: true

# Tope anti OFFSET profundo para listados/API de issues (issues.json).
#
# Problema: OFFSET grande obliga a Postgres a recorrer+descartar N filas
# (118k issues / 6.1M custom_values en PROD; picos de 46s en issues.json).
# Página 1 (offset 0, params ausentes) NO se toca: bytes idénticos con o sin
# este parche.
#
# Dos mecanismos:
# 1) TOPE (siempre activo): offset solicitado > MAX_LIST_OFFSET se recorta a
#    MAX_LIST_OFFSET. La respuesta conserva el envelope normal (issues,
#    total_count, offset, limit) con el offset APLICADO, más headers:
#      X-Issues-Truncated: offset-cap
#      X-Issues-Requested-Offset: <pedido>
#      X-Issues-Max-Offset: 2000
#      X-Issues-Total-Count: <count>
# 2) KEYSET opt-in (solo API, solo sort=id:asc|desc explícito):
#      /issues.json?sort=id:desc&after_id=1234  →  id < 1234, sin OFFSET.
#    Headers: X-Issues-Keyset: after_id|before_id, X-Issues-Keyset-Cursor.
#    Sin sort=id explícito el cursor se IGNORA (header X-Issues-Keyset-Ignored)
#    y se usa la vía normal con tope. Nunca se altera el orden: el cursor solo
#    se honra cuando el sort ya es por id.
module FibrazoIssuePerf
  module OffsetCap
    MAX_LIST_OFFSET = 2000

    class << self
      # {requested:, applied:, capped:} o nil si no hay offset profundo.
      # limit: por página efectivo; page: params[:page]; offset: params[:offset]/@offset.
      def cap_for(offset_param, page_param, limit)
        requested = resolve_requested_offset(offset_param, page_param, limit)
        return nil if requested.nil? || requested <= MAX_LIST_OFFSET

        { requested: requested, applied: MAX_LIST_OFFSET, capped: true }
      end

      def resolve_requested_offset(offset_param, page_param, limit)
        off = Integer(offset_param) rescue nil
        return off if off && off > 0

        pg = Integer(page_param) rescue nil
        return nil if pg.nil? || pg <= 1

        lim = limit.to_i > 0 ? limit.to_i : 25
        (pg - 1) * lim
      end

      # {dir:, id:} o nil. Solo sort=id:asc|desc explícito.
      def cursor_for(sort_param, after_id, before_id)
        dir = case sort_param.to_s
              when /\Aid:desc\z/i then 'desc'
              when /\Aid:asc\z/i then 'asc'
              end
        return nil unless dir

        id = Integer(dir == 'desc' ? after_id : before_id) rescue nil
        return nil unless id && id > 0

        { dir: dir, id: id, kind: dir == 'desc' ? 'after_id' : 'before_id' }
      end

      def store
        if defined?(::RequestStore) && ::RequestStore.store
          ::RequestStore.store
        else
          Thread.current
        end
      end

      def cursor
        s = store
        s[:fibrazo_issues_keyset_cursor]
      end

      def cursor=(value)
        s = store
        s[:fibrazo_issues_keyset_cursor] = value
      end
    end

    module ControllerPatch
      def index
        FibrazoIssuePerf::OffsetCap.cursor = nil

        limit = (@limit || params[:limit] || 25).to_i
        limit = 25 if limit <= 0

        requested_offset = if defined?(@offset) && @offset
                             @offset.to_i
                           else
                             FibrazoIssuePerf::OffsetCap.resolve_requested_offset(params[:offset], params[:page], limit)
                           end

        @fibrazo_offset_truncation = nil
        if requested_offset && requested_offset > FibrazoIssuePerf::OffsetCap::MAX_LIST_OFFSET
          @fibrazo_offset_truncation = {
            requested: requested_offset,
            applied: FibrazoIssuePerf::OffsetCap::MAX_LIST_OFFSET
          }
          @offset = FibrazoIssuePerf::OffsetCap::MAX_LIST_OFFSET
          params[:offset] = FibrazoIssuePerf::OffsetCap::MAX_LIST_OFFSET.to_s
          max_page = (FibrazoIssuePerf::OffsetCap::MAX_LIST_OFFSET / limit) + 1
          params[:page] = max_page.to_s
        end

        @fibrazo_keyset = FibrazoIssuePerf::OffsetCap.cursor_for(params[:sort], params[:after_id], params[:before_id])
        @fibrazo_keyset_ignored = params[:after_id].present? || params[:before_id].present?
        if @fibrazo_keyset
          @fibrazo_keyset_ignored = false
          FibrazoIssuePerf::OffsetCap.cursor = @fibrazo_keyset
          @offset = 0
          params[:offset] = '0'
          params[:page] = '1'
        end

        super
      ensure
        begin
          if @fibrazo_offset_truncation
            response.headers['X-Issues-Truncated'] = 'offset-cap'
            response.headers['X-Issues-Requested-Offset'] = @fibrazo_offset_truncation[:requested].to_s
            response.headers['X-Issues-Max-Offset'] = FibrazoIssuePerf::OffsetCap::MAX_LIST_OFFSET.to_s
            response.headers['X-Issues-Total-Count'] = @issue_count.to_s if defined?(@issue_count) && @issue_count
          end
          if @fibrazo_keyset
            response.headers['X-Issues-Keyset'] = @fibrazo_keyset[:kind].to_s
            response.headers['X-Issues-Keyset-Cursor'] = @fibrazo_keyset[:id].to_s
          elsif @fibrazo_keyset_ignored
            response.headers['X-Issues-Keyset-Ignored'] = 'sort-id-required'
          end
        rescue StandardError
          nil
        ensure
          FibrazoIssuePerf::OffsetCap.cursor = nil rescue nil
        end
      end
    end

    module QueryPatch
      def base_scope
        scope = super
        if (cur = FibrazoIssuePerf::OffsetCap.cursor)
          scope = cur[:dir] == 'asc' ? scope.where('issues.id > ?', cur[:id]) : scope.where('issues.id < ?', cur[:id])
        end
        scope
      end
    end
  end
end

unless IssuesController.ancestors.include?(FibrazoIssuePerf::OffsetCap::ControllerPatch)
  IssuesController.prepend(FibrazoIssuePerf::OffsetCap::ControllerPatch)
end

unless IssueQuery.ancestors.include?(FibrazoIssuePerf::OffsetCap::QueryPatch)
  IssueQuery.prepend(FibrazoIssuePerf::OffsetCap::QueryPatch)
end
