# frozen_string_literal: true

module AgentHarness
  module Providers
    class Pi < Base
      # Normalizes usage from each completed Pi assistant response.
      #
      # Pi reports uncached input separately from cache reads and writes. The
      # normalized input count includes all three because Pi includes them in
      # +totalTokens+. The original cache split remains available as metadata.
      class TokenUsage
        def initialize(response_usages)
          @response_usages = response_usages
        end

        def normalize
          responses = @response_usages.filter_map { |usage| response(usage) }
          return {tokens: nil, usage: nil} if responses.empty?

          {
            tokens: {
              input: responses.sum { |usage| usage[:input] + usage[:cache_read] + usage[:cache_write] },
              output: responses.sum { |usage| usage[:output] },
              total: responses.sum { |usage| usage[:total] }
            },
            usage: {
              cache_read: responses.sum { |usage| usage[:cache_read] },
              cache_write: responses.sum { |usage| usage[:cache_write] }
            }
          }
        end

        private

        def response(usage)
          return unless usage.is_a?(Hash)
          return unless reported?(usage)

          counts = {
            input: count(usage["input"]), output: count(usage["output"]),
            cache_read: count(usage["cacheRead"]), cache_write: count(usage["cacheWrite"])
          }
          counts[:total] = numeric(usage["totalTokens"]) || counts.values.sum
          counts
        end

        def reported?(usage)
          %w[input output cacheRead cacheWrite totalTokens].any? { |key| usage[key].is_a?(Numeric) }
        end

        def count(value)
          numeric(value) || 0
        end

        def numeric(value)
          value if value.is_a?(Numeric) && !value.negative?
        end
      end
    end
  end
end
