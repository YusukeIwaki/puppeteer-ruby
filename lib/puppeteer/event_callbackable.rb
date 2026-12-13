require 'securerandom'

module Puppeteer::EventCallbackable
  class EventListeners
    include Enumerable

    def initialize
      @listeners = {}
    end

    # @return [String] Listener ID
    def add(&block)
      id = SecureRandom.hex(8)
      @listeners[id] = block
      id
    end

    # @param id [String] Listener ID returned on #add
    def delete(id)
      @listeners.delete(id)
    end

    # @param handler [Proc] Listener proc
    def delete_by_handler(handler)
      id, = @listeners.find do |_, listener|
        listener == handler || listener.instance_variable_get(:@once_handler) == handler
      end
      @listeners.delete(id) if id
    end

    # @implement Enumerable#each
    def each(&block)
      @listeners.values.each(&block)
    end
  end

  def listener_count(event_name)
    @event_listeners&.fetch(event_name.to_s, nil)&.count || 0
  end

  def add_event_listener(event_name, &block)
    @event_listeners ||= {}
    (@event_listeners[event_name] ||= EventListeners.new).add(&block)
  end

  alias_method :on, :add_event_listener

  def off(event_name_or_id, listener = nil, &block)
    listener ||= block
    if listener
      (@event_listeners ||= {})[event_name_or_id]&.delete_by_handler(listener)
    else
      remove_event_listener(event_name_or_id)
    end
  end

  def remove_event_listener(*id_args)
    (@event_listeners ||= {}).each_value do |listeners|
      id_args.each do |id|
        listeners.delete(id)
      end
    end
  end

  def observe_first(event_name, &block)
    listener_id = nil
    wrapper = proc do |*args, **kwargs|
      remove_event_listener(listener_id)
      block.call(*args, **kwargs)
    end
    wrapper.instance_variable_set(:@once_handler, block)
    listener_id = add_event_listener(event_name, &wrapper)
  end

  alias_method :once, :observe_first

  def on_event(event_name, &block)
    @event_callbackable_handlers ||= {}
    @event_callbackable_handlers[event_name] = block
  end

  def emit_event(event_name, *args, **kwargs)
    @event_callbackable_handlers ||= {}
    @event_listeners ||= {}

    if kwargs.empty?
      # In Ruby's specification (version < 2.7),
      # `method(:x).call(*args, **kwargs)` is equivalent to `x(*args, {})`
      # It often causes unexpected ArgumentError.
      #
      # ----------------
      # def greet
      #   puts 'Hello!'
      # end
      #
      # def call_me(*args, **kwargs)
      #   greet(*args, **kwargs) # => 'Hello!'
      #
      #   method(:greet).call(*args, **kwargs) # => `greet': wrong number of arguments (given 1, expected 0) (ArgumentError)
      # end
      #
      # call_me
      # ----------------
      #
      # This behavior is really annoying, and should be avoided, because we often want to set event handler as below:
      #
      # `on_event 'Some.Event.awesome', &method(:handle_awesome_event)`
      #
      # So Let's avoid it by checking kwargs.
      @event_callbackable_handlers[event_name]&.call(*args)
      @event_listeners[event_name]&.each do |proc|
        proc.call(*args)
      end
    else
      @event_callbackable_handlers[event_name]&.call(*args, **kwargs)
      @event_listeners[event_name]&.each do |proc|
        proc.call(*args, **kwargs)
      end
    end

    event_name
  end
end
