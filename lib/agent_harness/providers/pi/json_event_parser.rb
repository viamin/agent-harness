# frozen_string_literal: true

require "json"
require_relative "token_usage"

module AgentHarness
  module Providers
    class Pi < Base
      # Parses the JSONL stream emitted by Pi 0.73.1 in JSON print mode.
      class JsonEventParser
        Result = Struct.new(:text, :tokens, :usage, :errors, :session_id, :num_turns, :envelope)
        EVENT_TYPES = %w[session agent_start agent_end turn_start turn_end message_start
          message_update message_end tool_execution_start tool_execution_update
          tool_execution_end].freeze

        def self.parse(stdout)
          new.parse(stdout)
        end

        def parse(stdout)
          events = read_events(stdout)
          completed = completed_assistant_messages(events)
          normalized = TokenUsage.new(completed.filter_map { |message| message["usage"] }).normalize

          Result.new(
            assistant_text(events, completed), normalized[:tokens], normalized[:usage],
            error_messages(completed), session_id(events), completed.size, envelope?(events)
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

        def completed_assistant_messages(events)
          seen = {}
          events.filter_map do |event|
            next unless event["type"] == "message_end"

            message = assistant_message(event["message"])
            next unless message

            key = message_key(message)
            next if seen[key]

            seen[key] = true
            message
          end
        end

        def message_key(message)
          timestamp = message["timestamp"]
          return "timestamp:#{timestamp}" if timestamp.is_a?(Numeric) || timestamp.is_a?(String)

          JSON.generate(message)
        end

        def assistant_text(events, completed)
          message = latest_assistant_message(events) || completed.last
          text = text_content(message)
          text unless text.empty?
        end

        def latest_assistant_message(events)
          events.reverse_each do |event|
            next unless %w[message_end message_update].include?(event["type"])

            message = assistant_message(event["message"])
            return message if message
          end
          nil
        end

        def assistant_message(message)
          message if message.is_a?(Hash) && message["role"] == "assistant"
        end

        def text_content(message)
          return "" unless message

          Array(message["content"]).filter_map do |content|
            content["text"] if content.is_a?(Hash) && content["type"] == "text"
          end.join("\n")
        end

        def error_messages(messages)
          messages.filter_map do |message|
            next unless %w[error aborted].include?(message["stopReason"])

            value = message["errorMessage"]
            (value.is_a?(String) && !value.empty?) ? value : "Pi request #{message["stopReason"]}"
          end
        end

        def session_id(events)
          session = events.find { |event| event["type"] == "session" }
          session && session["id"] if session&.[]("id").is_a?(String)
        end

        def envelope?(events)
          events.any? { |event| EVENT_TYPES.include?(event["type"]) }
        end
      end
    end
  end
end
