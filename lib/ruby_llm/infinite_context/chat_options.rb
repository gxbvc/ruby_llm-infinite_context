# frozen_string_literal: true

module RubyLLM
  module InfiniteContext
    # How the gem builds the chats it creates itself: the compactor's chats
    # (the pump, BatchImport) and a chat that `attach` builds from a model
    # name. The options are the ones RubyLLM.chat takes for picking the wire:
    #
    #   provider:             :openai
    #   protocol:             :chat_completions
    #   assume_model_exists:  true
    #   context:              a RubyLLM context (its own keys and base URL)
    #
    # and these, set on the chat after it is built (RubyLLM's with_* calls):
    #
    #   thinking:             false (off), true (the model's default), or a
    #                         Hash of effort:, budget:, display: (with_thinking)
    #   reasoning_effort:     :none, :low, :medium, :high, ... (with_thinking
    #                         effort:; joins a thinking: Hash)
    #   max_output_tokens:    a positive Integer (with_max_output_tokens)
    #   temperature:          a Numeric (with_temperature)
    #
    # An open-weight compactor on Fireworks thinks with no limit unless
    # told otherwise, for every short summary line, for example:
    #
    #   {provider: :openai, protocol: :chat_completions, assume_model_exists: true,
    #    reasoning_effort: :none, max_output_tokens: 2_048}
    #
    # RubyLLM 2.1.1 sends an OpenAI-provider chat to the Responses API
    # (POST {base}/responses) by default. Fireworks and most other
    # OpenAI-compatible services only offer chat completions, so pass
    # `protocol: :chat_completions` for them. See the README.
    #
    # A host app can REQUIRE one protocol for every chat the gem builds or
    # uses (see InfiniteContext.required_protocol=). Then a chat with any
    # other protocol, or none, raises ProtocolError before a request.
    module ChatOptions
      # Passed to RubyLLM.chat.
      BUILD_KEYS = %i[provider protocol assume_model_exists context].freeze
      # Set on the built chat.
      TUNING_KEYS = %i[thinking reasoning_effort max_output_tokens temperature].freeze
      KEYS = (BUILD_KEYS + TUNING_KEYS).freeze
      THINKING_KEYS = %i[effort budget display].freeze

      module_function

      # Returns a frozen copy of `options` with symbol keys. Unknown keys raise
      # (a typo such as `protcol:` would silently pick the wrong API), and so
      # do tuning values of the wrong kind.
      def normalize(options)
        options = (options || {}).to_h.transform_keys(&:to_sym)
        unknown = options.keys - KEYS
        unless unknown.empty?
          raise ArgumentError, "unknown chat option(s) #{unknown.inspect}; known: #{KEYS.inspect}"
        end

        check_tuning!(options).freeze
      end

      def check_tuning!(options)
        if options.key?(:thinking)
          thinking = options[:thinking]
          if thinking.is_a?(Hash)
            thinking = thinking.transform_keys(&:to_sym)
            unknown = thinking.keys - THINKING_KEYS
            raise ArgumentError, "unknown thinking option(s) #{unknown.inspect}; known: #{THINKING_KEYS.inspect}" unless unknown.empty?
            raise ArgumentError, "thinking options cannot be nil" if thinking.value?(nil)

            options[:thinking] = thinking.freeze
          elsif thinking != true && thinking != false
            raise ArgumentError, "thinking: must be true, false or a Hash of #{THINKING_KEYS.inspect}"
          end
        end
        if options.key?(:reasoning_effort)
          effort = options[:reasoning_effort]
          raise ArgumentError, "reasoning_effort: must be a Symbol or String" unless effort.is_a?(Symbol) || effort.is_a?(String)
          raise ArgumentError, "reasoning_effort: cannot go with thinking: false" if options[:thinking] == false
          if options[:thinking].is_a?(Hash) && options[:thinking].key?(:effort)
            raise ArgumentError, "give the effort once: reasoning_effort: or thinking: {effort:}"
          end
        end
        if options.key?(:max_output_tokens)
          max = options[:max_output_tokens]
          raise ArgumentError, "max_output_tokens: must be a positive Integer" unless max.is_a?(Integer) && max.positive?
        end
        if options.key?(:temperature) && !options[:temperature].is_a?(Numeric)
          raise ArgumentError, "temperature: must be a Numeric"
        end
        options
      end

      # RubyLLM.chat (or context.chat) with the options passed through.
      # With a required protocol, the options are checked BEFORE the chat is
      # built and the built chat is checked after.
      def build(model, options = nil, role: "chat")
        options = normalize(options)
        check_option!(options[:protocol], role)
        built = options.slice(*BUILD_KEYS)
        context = built.delete(:context)
        chat = (context || RubyLLM).chat(model: model, **built)
        check!(tune(chat, options), role)
      end

      # Sets the tuning options (TUNING_KEYS) on a built chat. Returns it.
      def tune(chat, options)
        thinking = options[:thinking]
        if options.key?(:reasoning_effort)
          thinking = (thinking.is_a?(Hash) ? thinking : {}).merge(effort: options[:reasoning_effort])
        end
        chat = if thinking.is_a?(Hash)
          chat.with_thinking(**thinking)
        elsif !thinking.nil?
          chat.with_thinking(thinking)
        else
          chat
        end
        chat = chat.with_max_output_tokens(options[:max_output_tokens]) if options.key?(:max_output_tokens)
        chat = chat.with_temperature(options[:temperature]) if options.key?(:temperature)
        chat
      end

      # Raises ProtocolError when a protocol is required and `protocol` is
      # not it. Does nothing when no protocol is required.
      def check_option!(protocol, role)
        required = InfiniteContext.required_protocol
        return if required.nil? || protocol.to_s == required.to_s

        raise ProtocolError, "the #{role} options name protocol #{protocol.inspect}, but " \
          "RubyLLM::InfiniteContext.required_protocol is #{required.inspect}; pass protocol: #{required.inspect}"
      end

      # Checks a chat the gem is about to use. Returns the chat. When a
      # protocol is required, the chat must use it (none is a failure), and
      # every fallback model must stay on the chat's provider (RubyLLM drops
      # the protocol when a fallback moves to another provider). A chat whose
      # protocol cannot be read fails too.
      #
      # An acts_as_chat record sends through its memoized `to_llm` chat, not
      # through its `protocol` attribute, so for a record the `to_llm` chat
      # is the one checked.
      def check!(chat, role)
        required = InfiniteContext.required_protocol
        return chat if required.nil?

        sender = chat.respond_to?(:to_llm) ? chat.to_llm : chat
        actual = protocol_of(sender, role)
        unless actual.to_s == required.to_s
          raise ProtocolError, "the #{role} chat uses protocol #{actual.inspect}, but " \
            "RubyLLM::InfiniteContext.required_protocol is #{required.inspect}; build it with protocol: #{required.inspect}"
        end
        check_fallbacks!(sender, role)
        chat
      end

      def protocol_of(chat, role)
        if defined?(RubyLLM::Chat) && chat.is_a?(RubyLLM::Chat)
          chat.respond_to?(:protocol) ? chat.protocol : chat.instance_variable_get(:@protocol)
        elsif chat.respond_to?(:protocol)
          chat.protocol
        else
          raise ProtocolError, "cannot read the protocol of the #{role} chat (#{chat.class}), " \
            "and RubyLLM::InfiniteContext.required_protocol is set"
        end
      end

      def check_fallbacks!(chat, role)
        fallbacks = chat.respond_to?(:fallbacks) ? Array(chat.fallbacks) : []
        return if fallbacks.empty?

        slug = (chat.respond_to?(:provider) && chat.provider.respond_to?(:slug)) ? chat.provider.slug.to_s : nil
        fallbacks.each do |fallback|
          provider = fallback.respond_to?(:provider) ? fallback.provider&.to_s : nil
          next if slug && provider == slug

          raise ProtocolError, "the #{role} chat has a fallback (#{fallback.respond_to?(:id) ? fallback.id : fallback}) " \
            "that does not name the chat's provider #{slug.inspect}; with required_protocol set, every fallback " \
            "must be a RubyLLM::Model on the same provider"
        end
      end
    end

    class << self
      # Default options for the compactor's chats when a Compactor,
      # BatchImport or the pump is built without its own `chat_options:`.
      # The pump's default builder and PumpJob (ActiveJob) have nowhere else
      # to read them from, so set this once at boot for those paths:
      #
      #   RubyLLM::InfiniteContext.compactor_chat_options =
      #     {provider: :openai, protocol: :chat_completions, assume_model_exists: true}
      def compactor_chat_options = @compactor_chat_options ||= {}.freeze

      def compactor_chat_options=(options)
        @compactor_chat_options = ChatOptions.normalize(options)
      end

      # The protocol every chat the gem builds or uses must have, or nil (the
      # default: no rule). Set it once at boot:
      #
      #   RubyLLM::InfiniteContext.required_protocol = :chat_completions
      #
      # Then the compactor (pump, PumpJob), BatchImport and every turn of a
      # Manager (attach, the Model concern) raise ProtocolError when their
      # chat has another protocol or none, before any request is sent.
      attr_reader :required_protocol

      def required_protocol=(protocol)
        @required_protocol = protocol&.to_sym
      end

      # Attaches a chat to a memory tree; see Manager.attach.
      def attach(...) = Manager.attach(...)
    end
  end
end
