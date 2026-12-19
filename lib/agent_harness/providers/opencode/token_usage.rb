# frozen_string_literal: true

module AgentHarness
  module Providers
    class Opencode < Base
      # Normalizes the per-step token usage reported by the OpenCode CLI.
      #
      # Every completed step carries a `tokens` payload shaped as
      # `{total, input, output, reasoning, cache: {read, write}}`. The CLI
      # accounts a step as
      # `total = input + output + reasoning + cache.read + cache.write`, so
      # its `input` excludes the cache tokens and its `output` excludes the
      # reasoning tokens.
      #
      # The harness reports the totals the CLI accounts for: `input` folds the
      # cache tokens and `output` folds the reasoning tokens, which keeps
      # `input + output == total`.
      #
      # Usage stays unknown (nil) when no step reports token counts.
      class TokenUsage
        def initialize(step_tokens)
          @step_tokens = step_tokens
        end

        # @return [Hash] normalized tokens and the raw cache/reasoning split
        def normalize
          steps = @step_tokens.filter_map { |tokens| step(tokens) }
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

          counts = {
            input: count(tokens["input"]),
            output: count(tokens["output"]),
            reasoning: count(tokens["reasoning"]),
            cache_read: count(cache["read"]),
            cache_write: count(cache["write"])
          }
          reported_total = numeric(tokens["total"])
          counts[:total] = reported_total.nil? ? counts.values.sum : reported_total
          counts
        end

        def reported?(tokens, cache)
          [tokens["input"], tokens["output"], tokens["total"], tokens["reasoning"],
            cache["read"], cache["write"]].any? { |value| value.is_a?(Numeric) }
        end

        # The CLI never reports negative counts; a malformed payload must not
        # subtract from the totals either.
        def count(value)
          numeric(value) || 0
        end

        def numeric(value)
          return nil unless value.is_a?(Numeric)

          value.negative? ? 0 : value
        end
      end
    end
  end
end
