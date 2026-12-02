# frozen_string_literal: true

Redmine::Plugin.register :fibrazo_issue_perf do
  name 'Fibrazo Issue Perf'
  author 'Fibrazo'
  description 'Split lazy-load + export guard (API 2000 / UI 50k) + search per-scope cap + cached counts + cached totals'
  version '0.3.3'
  requires_redmine version_or_higher: '5.0.0'
end

require_relative 'lib/fibrazo_issue_perf/asset_sync'
require_relative 'lib/fibrazo_issue_perf/hooks'
require_relative 'lib/fibrazo_issue_perf/issues_controller_patch'
require_relative 'lib/fibrazo_issue_perf/api_preload_patch'
require_relative 'lib/fibrazo_issue_perf/offset_cap'

Rails.application.config.after_initialize do
  Rails.application.config.assets.precompile += %w[fibrazo_lazy_edit.js]
  FibrazoIssuePerf::AssetSync.sync!
rescue StandardError
  nil
end

require_relative 'lib/fibrazo_issue_perf/default_sort_patch'

# Export guard must prepend AFTER xlsx plugin (alphabetical load order).
Rails.application.config.after_initialize do
  require_relative 'lib/fibrazo_issue_perf/export_guard_patch'
  require_relative 'lib/fibrazo_issue_perf/xls_export_admission_patch'
rescue StandardError => e
  Rails.logger.error("[fibrazo_issue_perf] export_guard load failed: #{e.class}: #{e.message}")
end

# Search per-scope cap + cached issue counts + UNION ALL (transparent for normal queries).
Rails.application.config.after_initialize do
  require_relative 'lib/fibrazo_issue_perf/search_fetcher_limit_patch'
  require_relative 'lib/fibrazo_issue_perf/issue_count_cache_patch'
  require_relative 'lib/fibrazo_issue_perf/totals_cache_patch'
  require_relative 'lib/fibrazo_issue_perf/totals_unavailable_helper'
  require_relative 'lib/fibrazo_issue_perf/search_union_patch'
rescue StandardError => e
  Rails.logger.error("[fibrazo_issue_perf] search_perf load failed: #{e.class}: #{e.message}")
end


# P4: un total cancelado por timeout se muestra como n/d, nunca como valor.
Rails.application.config.after_initialize do
  if defined?(QueriesHelper) && defined?(FibrazoIssuePerf::TotalsUnavailableHelper)
    QueriesHelper.prepend(FibrazoIssuePerf::TotalsUnavailableHelper) unless QueriesHelper.ancestors.include?(FibrazoIssuePerf::TotalsUnavailableHelper)
  end
rescue StandardError => e
  Rails.logger.error("[fibrazo_issue_perf] totals_unavailable_helper load failed: #{e.class}: #{e.message}")
end
