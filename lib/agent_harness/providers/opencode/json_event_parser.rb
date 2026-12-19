# frozen_string_literal: true

require "json"
require_relative "token_usage"

module AgentHarness
  module Providers
    class Opencode < Base
      # Reads the JSONL event envelope written by `opencode run --format json`
      # (OpenCode CLI 1.19.x) into assistant text, per-step usage records and
      # structured error messages.
      #
      # The CLI writes one JSON object per line with `type`, `timestamp`,
      # `sessionID` and a `part` payload (an `error` payload for failures).
      # The event types are `step_start`, `text`, `reasoning`, `tool_use`,
      # `step_finish` and `error`.
      #
      # The CLI emits an event per part update, so the same part id can appear
      # more than once. The last occurrence of each part id wins, so a
      # re-emitted terminal aggregate is counted once.
      class JsonEventParser
        Result = Struct.new(:text, :tokens, :usage, :errors, :session_id, :num_turns, :envelope)

        # Event types the CLI writes for `run --format json`.
        EVENT_TYPES = %w[text step_start step_finish tool_use reasoning error].freeze

        def self.parse(stdout)
          new.parse(stdout)
        end

        def parse(stdout)
          events = read_events(stdout)
          steps = step_parts(events)
          usage = TokenUsage.new(step_tokens(steps)).normalize

          Result.new(
            assistant_text(events),
            usage[:tokens],
            usage[:usage],
            error_messages(events),
            session_id(events),
            steps.size,
            envelope?(events)
          )
        end

        private

        def read_events(stdout)
          return [] unless stdout.is_a?(String)

          stdout.each_line.filter_map do |line|
            event = JSON.parse(line)
            event if event.is_a?(Hash)
          rescue JSON::ParserError
            nil
          end
        end

        # Assistant text parts, deduplicated by part id. Reasoning parts are
        # deliberately excluded: they are model scratch space, not the
        # user-facing answer.
        def assistant_text(events)
          texts = {}
          events.each_with_index do |event, index|
            next unless event["type"] == "text"

            part = event["part"]
            next unless part.is_a?(Hash) && part["text"].is_a?(String)

            texts[part_key(part, index)] = part["text"]
          end

          text = texts.values.join("\n")
          text.empty? ? nil : text
        end

        # Completed steps keyed by part id. The CLI emits a part once per
        # update, so the last occurrence of a part id wins and a re-emitted
        # terminal aggregate replaces the earlier payload instead of adding
        # to it.
        def step_parts(events)
          events.each_with_index.each_with_object({}) do |(event, index), parts|
            next unless event["type"] == "step_finish"

            part = event["part"]
            next unless part.is_a?(Hash)

            parts[part_key(part, index)] = part
          end
        end

        # Usage per completed step. Steps without a reported token payload
        # contribute no usage.
        def step_tokens(steps)
          steps.values.filter_map { |part| part["tokens"] }
        end

        def error_messages(events)
          events.filter_map do |event|
            next unless event["type"] == "error"

            error_message(event["error"])
          end
        end

        def error_message(error)
          message = raw_error_message(error)
          message unless message.empty?
        end

        def raw_error_message(error)
          return error.to_s if error.is_a?(String)
          return "" unless error.is_a?(Hash)

          data = error["data"]
          message = data.is_a?(Hash) ? data["message"] : nil
          message = error["message"] || error["name"] if message.nil?
          message.to_s
        end

        def session_id(events)
          events.each do |event|
            session_id = event["sessionID"]
            return session_id if session_id.is_a?(String)
          end

          nil
        end

        # True when the CLI wrote a recognizable event envelope, so the raw
        # stdout is machine output rather than the assistant's answer.
        def envelope?(events)
          events.any? { |event| EVENT_TYPES.include?(event["type"]) }
        end

        def part_key(part, index)
          part["id"].is_a?(String) ? part["id"] : "missing-id-#{index}"
        end
      end
    end
  end
end
