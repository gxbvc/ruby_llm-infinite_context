# frozen_string_literal: true

module RubyLLM
  module InfiniteContext
    # Wires one chat to one tree: every turn appends the user's message and
    # the reply to the log, shows the saved view (plus the guide) as
    # instructions, hands the agent the zoom tools, and pumps the compactor
    # when the turn ends.
    #
    #   chat = RubyLLM.chat(model: "claude-sonnet-5-5")
    #   mem = RubyLLM::InfiniteContext.attach(chat, key: "conv-1",
    #                                         compactor: "claude-haiku-4-5",
    #                                         tokens: 20_000)
    #   mem.turn("...")
    #   mem.tree.view_lines(80_000)
    #   mem.tree.stats.hot_nodes(limit: 10)
    class Manager
      attr_reader :tree, :budget, :search_mask, :search_cap

      def search? = @search

      # Budget: `budget:` is bytes; `tokens:` converts with the rough 4
      # bytes-per-token estimator. Bytes win when both are given.
      #
      # Search (off by default): `search: true` hands the agent the search
      # tool as well; `search_mask:` is the host's mask (see Search; a host
      # that screens text must pass one); `search_cap:` the searches per turn.
      def initialize(tree, budget: nil, tokens: nil, pump: :sync, logger: nil, compactor_options: nil,
        search: false, search_mask: nil, search_cap: SEARCH_CAP_PER_TURN, &chat_factory)
        @tree = tree
        @budget = InfiniteContext.resolve_budget(budget:, tokens:)
        @search = search ? true : false
        @search_mask = Search.check_mask!(search_mask)
        @search_cap = Search.check_cap!(search_cap)
        @pump = pump
        @logger = logger
        @compactor_options = compactor_options && ChatOptions.normalize(compactor_options)
        @chat_factory = chat_factory
      end

      # Attaches a chat: `chat` is a factory (a Chat, a lambda returning
      # one, or nil for RubyLLM.chat(model:)). One Chat per turn; the tree
      # is the only memory between turns.
      #
      # chat_options: how a chat is built from a model NAME (provider:,
      # protocol:, assume_model_exists:, context:, and the tuning keys
      # thinking:, reasoning_effort:, max_output_tokens:, temperature:; see
      # ChatOptions). compactor_options: the
      # same for the compactor's chats (default:
      # InfiniteContext.compactor_chat_options). RubyLLM 2.1.1 defaults the
      # OpenAI provider to the Responses API; for Fireworks and other
      # OpenAI-compatible services pass `protocol: :chat_completions` in
      # both. A :job pump (ActiveJob) cannot carry per-instance options, so
      # set InfiniteContext.compactor_chat_options at boot for it.
      def self.attach(chat, key:, budget: nil, tokens: nil, compactor: nil, pump: :sync,
        chat_options: nil, compactor_options: nil, logger: nil,
        search: false, search_mask: nil, search_cap: SEARCH_CAP_PER_TURN)
        tree = Tree.for(key, compactor: compactor)
        factory = case chat
        when Proc then chat
        when ->(c) { c.respond_to?(:ask) } then -> { chat }
        else -> { ChatOptions.build(chat, chat_options) }
        end
        new(tree, budget:, tokens:, pump:, logger:, compactor_options:, search:, search_mask:, search_cap:, &factory)
      end

      # One turn: show the view as instructions, log the user's message, ask,
      # log the reply, pump. The view is rendered before the message is
      # logged, so the message goes once (as the prompt), not also as the
      # view's last line. A fresh Turn guards and caps the zooms. The chat is
      # built (and its protocol checked) before anything is logged.
      def turn(text)
        chat = ChatOptions.check!(@chat_factory.call, "turn")
        turn = Turn.new
        shown = tree.shown_view(budget, logger: @logger)
        instruct(chat, shown)
        tree.append(:user, text)
        chat.with_tools(*Tools.for_turn(tree, turn, search: @search, search_mask: @search_mask,
          search_cap: @search_cap, view: shown.parts, logger: @logger))
        reply = chat.ask(text)
        if reply.respond_to?(:content) && reply.content
          tree.append(:assistant, reply.content.to_s)
        end
        pump!
        reply
      end

      # Providers that take explicit cache breakpoints (CacheMark). Others
      # (OpenAI, Fireworks) use implicit prefix caching, and some reject
      # explicit breakpoints.
      CACHE_MARK_PROVIDERS = %w[anthropic].freeze

      # Whether this chat gets the view as CacheMark blocks.
      def cache_marks?(chat)
        provider = chat.respond_to?(:provider) ? chat.provider : nil
        slug = provider.respond_to?(:slug) ? provider.slug : provider
        CACHE_MARK_PROVIDERS.include?(slug.to_s)
      end

      # The view as instructions. For a provider with explicit cache
      # breakpoints, the guide and every CacheMark block go as their own
      # system blocks (joined, the same text), and the planned block ends
      # the cached prefix. The mark is kept for the next turn's plan.
      def instruct(chat, shown)
        unless cache_marks?(chat)
          chat.with_instructions("#{Prompts::VIEW_GUIDE}\n\n#{InfiniteContext.render_view(shown.lines)}")
          return
        end

        plan = CacheMark.shown_plan(shown, total: tree.entry_count, sizes: tree.node_sizes,
          previous_mark: @previous_mark || [], budget:)
        chat.with_instructions("#{Prompts::VIEW_GUIDE}\n\n")
        CacheMark.blocks(shown.lines, plan).each do |block|
          chat.with_instructions(block.text, append: true, cache_until_here: block.mark)
        end
        @previous_mark = plan.mark ? shown.parts.first(plan.mark) : []
      end

      # The view inside <chat> tags; never more than `budget` bytes (see
      # Tree#view_lines).
      def render_view
        InfiniteContext.render_view(tree.view_lines(budget, logger: @logger))
      end

      # :sync pumps now; :job uses PumpJob (ActiveJob) when defined, else a
      # thread; :none leaves the pump to the caller.
      def pump!
        case @pump
        when :none then nil
        when :job
          if defined?(PumpJob)
            PumpJob.perform_later(tree.id)
          else
            Thread.new do
              Pump.wrap_thread { Pump::Runner.new(tree, logger: @logger, chat_options: @compactor_options).run }
            end
          end
        else
          Pump::Runner.new(tree, logger: @logger, chat_options: @compactor_options).run
        end
      end
    end
  end
end
