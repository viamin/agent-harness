# frozen_string_literal: true

module AgentHarness
  module Providers
    class Opencode < Base
      # Normalizes the per-step token usage reported by the OpenCode CLI.
      #
      # Each completed step reports {input, output, reasoning, cache: {read,
      # write}, total}. The CLI accounts for a step as
      # `total = input + output + reasoning + cache.read + cache.write`, so
      # its `input` excludes cache tokens and its `output` excludes
      # reasoning tokens. The harness reports the same totals the CLI
      # accounts for: `input` folds the cache tokens and `output` folds the
      # reasoning tokens, keeping `input + output == total`.
      #
      # Usage stays unknown (nil) when no step reports token counts.
      class TokenUsage
        def initialize(step_usage)
          @step_usage = step_usage
        end

        # @return [Hash] normalized tokens and the raw cache/reasoning split
        def normalize
          steps = @step_usage.values.filter_map { |tokens| step(tokens) }
          return {tokens: nil, usage: nil} if steps.empty?

          {
            tokens: {
              input: steps.sum { |step| step[:input] + step[:cache_read] + step[:cache_write] },
              output: steps.sum { |step| step[:output] + step[:reasoning] },
              total: steps.sum { |step| step[:total] }
            },
            usage: {
              reasoning: steps.sum { |step| step[:reasoning] },
              cache_read: steps.sum { |step| step[:cache_read] },
              cache_write: steps.sum { |step| step[:cache_write] }
            }
          }
        end

        private

        # @return [Hash, nil] nil when the step reports no token counts
        def step(tokens)
          return nil unless tokens.is_a?(Hash)

          cache = tokens["cache"].is_a?(Hash) ? tokens["cache"] : {}
          return nil unless reported?(tokens, cache)

          input = numeric(tokens["input"]) || 0
          output = numeric(tokens["output"]) || 0
          reasoning = numeric(tokens["reasoning"]) || 0
          cache_read = numeric(cache["read"]) || 0
          cache_write = numeric(cache["write"]) || 0
          total = numeric(tokens["total"]) || input + output + reasoning + cache_read + cache_write

          {input: input, output: output, reasoning: reasoning,
           cache_read: cache_read, cache_write: cache_write, total: total}
        end

        def reported?(tokens, cache)
          [tokens["input"], tokens["output"], tokens["total"], tokens["reasoning"],
            cache["read"], cache["write"]].any? { |value| value.is_a?(Numeric) }
        end

        def numeric(value)
          value if value.is_a?(Numeric)
        end
      end
    end
  end
end
