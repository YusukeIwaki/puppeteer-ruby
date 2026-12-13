class Puppeteer::ChromeTargetManager
  include Puppeteer::DebugPrint
  include Puppeteer::EventCallbackable

  def initialize(connection:, target_factory:, target_filter_callback:, block_list: nil, allow_list: nil, logger: nil)
    @logger = logger
    @discovered_targets_by_target_id = {}
    @attached_targets_by_target_id = {}
    @attached_targets_by_session_id = {}
    @ignored_targets = Set.new
    @target_ids_for_init = Set.new
    @service_worker_detach_promises = {}

    @connection = connection
    @target_filter_callback = target_filter_callback
    @target_factory = target_factory
    if Array(block_list).any? && Array(allow_list).any?
      raise ArgumentError.new('Cannot specify both blocklist and allowlist')
    end
    if block_list && !block_list.is_a?(Array)
      raise ArgumentError.new('block_list must be an Array of URL patterns')
    end
    if allow_list && !allow_list.is_a?(Array)
      raise ArgumentError.new('allow_list must be an Array of URL patterns')
    end
    @block_list = map_patterns(block_list)
    @allow_list = map_patterns(allow_list)
    @network_sessions = {}
    @target_interceptors = {}
    @initialize_promise = Async::Promise.new
    @initial_attach_done = false

    @connection_event_listeners = []
    @connection_event_listeners << @connection.add_event_listener(
      'Target.targetCreated',
      &method(:handle_target_created)
    )
    @connection_event_listeners << @connection.add_event_listener(
      'Target.targetDestroyed',
      &method(:handle_target_destroyed)
    )
    @connection_event_listeners << @connection.add_event_listener(
      'Target.targetInfoChanged',
      &method(:handle_target_info_changed)
    )
    @connection_event_listeners << @connection.add_event_listener(
      'sessiondetached',
      &method(:handle_session_detached)
    )

    setup_attachment_listeners(@connection)

    Async do
      @connection.async_send_message('Target.setDiscoverTargets', {
        discover: true,
        filter: [{}],
      }).wait
      store_existing_targets_for_init
    rescue => err
      log_error(err)
    end
  end

  private def store_existing_targets_for_init
    @discovered_targets_by_target_id.each do |target_id, target_info|
      if @target_filter_callback.call(target_info) && target_info.type == 'tab' && target_info.subtype != 'unloaded' && url_allowed?(target_info.url)
        @target_ids_for_init << target_id
      end
    end
  end

  def init
    @connection.send_message('Target.setAutoAttach', {
      waitForDebuggerOnStart: true,
      flatten: true,
      autoAttach: true,
      filter: [
        { type: 'page', exclude: true },
        {},
      ],
    })
    @initial_attach_done = true
    finish_initialization_if_ready
    @initialize_promise.wait
  end

  def dispose
    @connection.remove_event_listener(*@connection_event_listeners)
    remove_attachment_listeners(@connection)
  end

  def available_targets
    @attached_targets_by_target_id
  end

  def discovered_target_ids
    @discovered_targets_by_target_id.keys.to_set
  end

  def close_target(target, worker_session)
    result = @connection.send_message('Target.closeTarget', targetId: target.target_id)
    raise Puppeteer::Error.new('The target does not support closing') if result['success'] == false
    return unless target.raw_type == 'service_worker'

    sessions = @attached_targets_by_session_id.filter_map do |id, attached|
      @connection.session(id) if attached == target
    end
    (sessions + [worker_session]).compact.uniq.each do |session|
      next unless session.connection
      begin
        (session.parent_session || @connection).send_message('Target.detachFromTarget', sessionId: session.id)
      rescue Puppeteer::Connection::ProtocolError
        raise if session.connection
      end
    end
  end

  def remove_extension_service_workers(extension_id, existing_ids = nil)
    extension_url = "chrome-extension://#{extension_id}/"
    target_ids = @discovered_targets_by_target_id.filter_map do |target_id, target_info|
      next if existing_ids && !existing_ids.include?(target_id)
      if target_info.type == 'service_worker' && target_info.url.start_with?(extension_url)
        target_id
      end
    end
    target_ids.each do |target_id|
      @ignored_targets << target_id
      handle_target_destroyed('targetId' => target_id)
    end
  end

  def wait_for_service_worker_detach(target_id)
    promise = @service_worker_detach_promises[target_id]
    return unless promise
    promise.wait
  ensure
    @service_worker_detach_promises.delete(target_id)
  end

  def add_target_interceptor(client, interceptor)
    interceptors = @target_interceptors[client] || []
    interceptors << interceptor
    @target_interceptors[client] = interceptors
  end

  def remove_target_interceptor(client, interceptor)
    @target_interceptors[client]&.delete_if { |current| current == interceptor }
  end

  private def setup_attachment_listeners(session)
    @attachment_listener_ids ||= {}
    @attachment_listener_ids[session] ||= []

    @attachment_listener_ids[session] << session.add_event_listener('Target.attachedToTarget') do |event|
      handle_attached_to_target(session, event)
    end

    @attachment_listener_ids[session] << session.add_event_listener('Target.detachedFromTarget') do |event|
      handle_detached_from_target(session, event)
    end
  end

  private def remove_attachment_listeners(session)
    return unless @attachment_listener_ids
    listener_ids = @attachment_listener_ids.delete(session)
    return if !listener_ids || listener_ids.empty?
    session.remove_event_listener(*listener_ids)
  end

  private def handle_session_detached(session)
    @network_sessions.delete(session)
    remove_attachment_listeners(session)
    @target_interceptors.delete(session)
  end

  private def handle_target_created(event)
    target_info = Puppeteer::Target::TargetInfo.new(event['targetInfo'])
    @discovered_targets_by_target_id[target_info.target_id] = target_info

    emit_event(TargetManagerEmittedEvents::TargetDiscovered, target_info)

    # The connection is already attached to the browser target implicitly,
    # therefore, no new CDPSession is created and we have special handling
    # here.
    if target_info.type == 'browser' && target_info.attached
      return if @attached_targets_by_target_id[target_info.target_id]

      target = @target_factory.call(target_info, nil)
      @attached_targets_by_target_id[target_info.target_id] = target
    end

    if target_info.type == 'shared_worker'
      # Special case (https://crbug.com/1338156): currently, shared_workers
      # don't get auto-attached. This should be removed once the auto-attach
      # works.
      @connection.create_session(target_info, auto_attach_emulated: true)
    end
  end

  private def handle_target_destroyed(event)
    target_id = event['targetId']
    target_info = @discovered_targets_by_target_id.delete(target_id)
    finish_initialization_if_ready(target_id)

    if target_info&.type == 'service_worker'
      # Special case for service workers: report TargetGone event when
      # the worker is destroyed.
      target = @attached_targets_by_target_id.delete(target_id)
      emit_event(TargetManagerEmittedEvents::TargetGone, target) if target
    end
  end

  private def handle_target_info_changed(event)
    target_info = Puppeteer::Target::TargetInfo.new(event['targetInfo'])
    @discovered_targets_by_target_id[target_info.target_id] = target_info

    if @ignored_targets.include?(target_info.target_id) || !target_info.attached
      return
    end
    original_target = @attached_targets_by_target_id[target_info.target_id]
    if target_info.type == 'page' && original_target&.target_info&.subtype && !target_info.subtype
      session = original_target.session
      session&.parent_session&.emit_event(CDPSessionEmittedEvents::Swapped, session)
    end
    emit_event(TargetManagerEmittedEvents::TargetChanged, original_target, target_info) if original_target
  end

  class SessionNotCreatedError < Puppeteer::Error ; end

  private def handle_attached_to_target(parent_session, event)
    target_info = Puppeteer::Target::TargetInfo.new(event['targetInfo'])
    session_id = event['sessionId']
    session = @connection.session(session_id)
    unless session
      raise SessionNotCreatedError.new("Session #{session_id} was not created.")
    end

    silent_detach = ->(detached_promise = nil) {
      Async do
        begin
          Puppeteer::AsyncUtils.await(session.async_send_message('Runtime.runIfWaitingForDebugger'))
        rescue => err
          log_error(err)
        end

        # We don't use `session.detach()` because that dispatches all commands on
        # the connection instead of the parent session.
        begin
          Puppeteer::AsyncUtils.await(parent_session.async_send_message('Target.detachFromTarget', {
            sessionId: session.id,
          }))
        rescue => err
          log_error(err)
        ensure
          if detached_promise && !detached_promise.resolved?
            detached_promise.resolve(true)
          end
        end
      end
    }

    @network_sessions[session] = target_info
    unless @connection.auto_attached?(target_info.target_id)
      Async do
        maybe_setup_network_conditions(session, target_info)
      rescue => err
        log_error(err)
      ensure
        session.mark_ready
      end
      return
    end

    if !@initial_attach_done && !url_allowed?(target_info.url)
      finish_initialization_if_ready(target_info.target_id)
      silent_detach.call
      return
    end

    # Special case for service workers: being attached to service workers will
    # prevent them from ever being destroyed. Therefore, we silently detach
    # from service workers unless the connection was manually created via
    # `page.worker()`. To determine this, we use
    # `this.#connection.isAutoAttached(targetInfo.targetId)`. In the future, we
    # should determine if a target is auto-attached or not with the help of
    # CDP.
    if target_info.type == 'service_worker' && !restricted? && @connection.auto_attached?(target_info.target_id)
      finish_initialization_if_ready(target_info.target_id)
      @service_worker_detach_promises[target_info.target_id] ||= Async::Promise.new
      silent_detach.call(@service_worker_detach_promises[target_info.target_id])
      return if @attached_targets_by_target_id.has_key?(target_info.target_id)

      target = @target_factory.call(target_info, nil)
      @attached_targets_by_target_id[target_info.target_id] = target
      emit_event(TargetManagerEmittedEvents::TargetAvailable, target)

      return
    end

    unless @target_filter_callback.call(target_info)
      @ignored_targets << target_info.target_id
      parent_target = parent_session.is_a?(Puppeteer::CDPSession) ? parent_session.target : nil
      finish_initialization_if_ready(parent_target.target_id) if parent_target&.raw_type == 'tab'
      silent_detach.call

      return
    end

    is_existing_target = @attached_targets_by_target_id.has_key?(target_info.target_id)

    target = @attached_targets_by_target_id[target_info.target_id] || @target_factory.call(target_info, session)
    setup_attachment_listeners(session)
    session.target = target

    @attached_targets_by_target_id[target_info.target_id] ||= target
    @attached_targets_by_session_id[session.id] = target
    parent_target = parent_session.is_a?(Puppeteer::CDPSession) ? parent_session.target : nil
    parent_target&._add_child_target(target)

    @target_interceptors[parent_session]&.each do |interceptor|
      if parent_session.is_a?(Puppeteer::Connection)
        interceptor.call(target, nil)
      else
        # Sanity check: if parent session is not a connection, it should be
        # present in #attachedTargetsBySessionId.
        attached_target = @attached_targets_by_session_id[parent_session.id]
        unless attached_target
          raise "No target found for the parent session: #{parent_session.id}"
        end
        interceptor.call(target, attached_target)
      end
    end

    unless is_existing_target
      Async do
        Puppeteer::AsyncUtils.future_with_logging { emit_event(TargetManagerEmittedEvents::TargetAvailable, target) }.call
      end
    end
    finish_initialization_if_ready(parent_target.target_id) if parent_target&.raw_type == 'tab'
    finish_initialization_if_ready
    parent_session.emit_event(CDPSessionEmittedEvents::Ready, session)

    Async do
      setup_task = Async do
        maybe_setup_network_conditions(session, target_info)
      rescue => err
        log_error(err)
      end
      promises = [
        session.async_send_message('Target.setAutoAttach', {
          waitForDebuggerOnStart: true,
          flatten: true,
          autoAttach: true,
          filter: [{}],
        }),
        session.async_send_message('Runtime.runIfWaitingForDebugger'),
        setup_task,
      ]
      promises.each do |promise|
        Puppeteer::AsyncUtils.await(promise)
      rescue => err
        log_error(err)
      end
    rescue => err
      log_error(err)
    ensure
      session.mark_ready
    end
  end

  private def finish_initialization_if_ready(target_id = nil)
    @target_ids_for_init.delete(target_id) if target_id
    if @target_ids_for_init.empty?
      @initialize_promise.resolve(nil) unless @initialize_promise.resolved?
    end
  end

  private def handle_detached_from_target(parent_session, event)
    session_id = event['sessionId']
    target = @attached_targets_by_session_id.delete(session_id)
    return unless target
    if parent_session.is_a?(Puppeteer::CDPSession)
      parent_session.target&._remove_child_target(target)
    end
    return unless @attached_targets_by_target_id[target.target_id].equal?(target)
    @attached_targets_by_target_id.delete(target.target_id)
    emit_event(TargetManagerEmittedEvents::TargetGone, target)
  end

  private def url_allowed?(url)
    block_list = @block_list || []
    allow_list = @allow_list || []
    return true if block_list.empty? && allow_list.empty?
    return true if url.nil? || url.empty? || url == 'about:blank'

    blocked = block_list.any? { |item| item[:pattern].test?(url) }
    return false if blocked

    return true if allow_list.empty?

    allow_list.any? { |item| item[:pattern].test?(url) }
  end
  public :url_allowed?

  private def map_patterns(rules)
    return nil if rules.nil?

    rules.map do |rule|
      {
        pattern: URLPattern::URLPattern.new(rule),
        rule: rule,
      }
    end
  end

  def restricted?
    !!(@block_list&.any? || @allow_list&.any?)
  end

  def restrict_network(block_list, allow_list)
    # Parse both lists before changing state or issuing protocol commands.
    blocks = map_patterns(block_list)
    allows = map_patterns(allow_list)
    @block_list = blocks
    @allow_list = allows
    tasks = @network_sessions.map do |session, info|
      -> { maybe_setup_network_conditions(session, info, reset: true) }
    end
    if restricted?
      @attached_targets_by_target_id.each_value do |target|
        next unless target.raw_type == 'service_worker'
        next if @attached_targets_by_session_id.value?(target)
        tasks << lambda do
          wait_for_service_worker_detach(target.target_id)
          @connection.create_session(target.target_info, auto_attach_emulated: true)
        end
      end
    end
    Puppeteer::AsyncUtils.await_promise_all(*tasks) unless tasks.empty?
  end

  private def maybe_setup_network_conditions(session, target_info, reset: false)
    block_list = @block_list || []
    allow_list = @allow_list || []
    return if !reset && block_list.empty? && allow_list.empty?

    matched_network_conditions = block_list.map do |item|
      {
        urlPattern: item[:rule],
        offline: true,
        latency: 0,
        downloadThroughput: -1,
        uploadThroughput: -1,
      }
    end
    allow_list.each do |item|
      matched_network_conditions << {
        urlPattern: item[:rule],
        offline: false,
        latency: 0,
        downloadThroughput: -1,
        uploadThroughput: -1,
      }
    end
    unless allow_list.empty?
      matched_network_conditions << {
        urlPattern: '',
        offline: true,
        latency: 0,
        downloadThroughput: -1,
        uploadThroughput: -1,
      }
    end

    promises = []
    worker_types = ['worker', 'service_worker', 'shared_worker']
    promises << session.async_send_message('Network.enable') if worker_types.include?(target_info.type)
    params = {
      offline: allow_list.empty? ? !block_list.empty? : nil,
      matchedNetworkConditions: matched_network_conditions,
    }.compact
    promises << session.async_send_message('Network.emulateNetworkConditionsByRule', params)
    promises.each do |promise|
      Puppeteer::AsyncUtils.await(promise)
    rescue => err
      log_error(err)
    end
  rescue => err
    message = err.message.to_s.downcase
    return if message.include?('target closed') || message.include?('session closed') || message.include?('not found')

    raise
  end

  # Forwards errors to the custom error logger (when configured) while
  # preserving the traditional DEBUG output.
  private def log_error(error)
    @logger&.call(Puppeteer::DebugPrefixes::ERROR)&.call(error)
    debug_puts(error)
  end
end
