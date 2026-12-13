class Puppeteer::FrameManager
  include Puppeteer::DebugPrint
  include Puppeteer::IfPresent
  include Puppeteer::EventCallbackable
  using Puppeteer::DefineAsyncMethod

  UTILITY_WORLD_NAME = '__puppeteer_utility_world__'
  CHROME_EXTENSION_PREFIX = 'chrome-extension://'
  CDP_BINDING_PREFIX = 'puppeteer_'

  class ExposedFunctionBinding
    # @rbs name: String -- Exposed function name
    # @rbs source: String -- Binding initialization source
    # @rbs return: void -- No return value
    def initialize(name, source)
      @name = name
      @source = source
    end

    attr_reader :name #: String
    attr_reader :source #: String
  end

  class PreloadScript
    # @rbs main_frame: Puppeteer::Frame -- Main frame owning the public identifier
    # @rbs identifier: String -- Public preload script identifier
    # @rbs source: String -- Preload script source
    # @rbs return: void -- No return value
    def initialize(main_frame, identifier, source)
      @identifier = identifier
      @source = source
      @frame_to_id = ObjectSpace::WeakMap.new
      @frame_to_id[main_frame] = identifier
    end

    attr_reader :identifier #: String
    attr_reader :source #: String

    # @rbs frame: Puppeteer::Frame -- Frame whose session identifier is requested
    # @rbs return: String? -- Per-session preload script identifier
    def id_for_frame(frame)
      @frame_to_id[frame]
    end

    # @rbs frame: Puppeteer::Frame -- Frame whose session owns the identifier
    # @rbs identifier: String -- Per-session preload script identifier
    # @rbs return: void -- No return value
    def set_id_for_frame(frame, identifier)
      @frame_to_id[frame] = identifier
    end
  end

  # @param {!Puppeteer.CDPSession} client
  # @param {!Puppeteer.Page} page
  # @param {boolean} ignoreHTTPSErrors
  # @param {!Puppeteer.TimeoutSettings} timeoutSettings
  # @param {boolean} network_enabled
  def initialize(client, page, ignore_https_errors, timeout_settings, network_enabled: true, logger: nil)
    @client = client
    @page = page
    @visualize_clicks = page.browser.visualize_clicks
    @logger = logger
    @network_manager = Puppeteer::NetworkManager.new(client, ignore_https_errors, self, network_enabled: network_enabled, logger: logger)
    @timeout_settings = timeout_settings

    # @type {!Map<string, !Frame>}
    @frames = {}

    @frame_naviigated_received = Set.new

    # @type {!Map<number, !ExecutionContext>}
    @context_id_to_context = {}

    # @type {!Set<string>}
    @isolated_worlds = Set.new
    @bindings = Set.new
    @scripts_to_evaluate_on_new_document = {}

    # Keeps track of OOPIF targets/frames (target ID == frame ID for OOPIFs)
    # that are being initialized.
    @frames_pending_target_init = {}

    # Keeps track of frames that are in the process of being attached in #onFrameAttached.
    @frames_pending_attachment = {}
    @frame_tree_handled_promise = nil
    @queued_frame_events = []
    @frame_tree_mutex = Mutex.new

    setup_listeners(@client)
    setup_client_disconnect_listener(@client)
  end

  private def setup_listeners(client)
    client.on_event('Page.frameAttached') do |event|
      with_frame_tree_handled do
        handle_frame_attached(client, event['frameId'], event['parentFrameId'])
      end
    end
    client.on_event('Page.frameNavigated') do |event|
      with_frame_tree_handled do
        @frame_naviigated_received << event['frame']['id']
        handle_frame_navigated(event['frame'])
      end
    end
    client.on_event('Page.navigatedWithinDocument') do |event|
      with_frame_tree_handled do
        handle_frame_navigated_within_document(event['frameId'], event['url'])
      end
    end
    client.on_event('Page.frameDetached') do |event|
      with_frame_tree_handled do
        handle_frame_detached(event['frameId'], event['reason'])
      end
    end
    client.on_event('Page.frameStartedLoading') do |event|
      with_frame_tree_handled do
        handle_frame_started_loading(event['frameId'])
      end
    end
    client.on_event('Page.frameStoppedLoading') do |event|
      with_frame_tree_handled do
        handle_frame_stopped_loading(event['frameId'])
      end
    end
    client.on_event('Runtime.executionContextCreated') do |event|
      with_frame_tree_handled do
        handle_execution_context_created(event['context'], client)
      end
    end
    client.add_event_listener('Runtime.bindingCalled') do |event|
      @page.send(:handle_binding_called, event, client)
    end
    client.on_event('Runtime.executionContextDestroyed') do |event|
      handle_execution_context_destroyed(event['executionContextId'], client)
    end
    client.on_event('Runtime.executionContextsCleared') do |event|
      handle_execution_contexts_cleared(client)
    end
    client.on_event('Page.lifecycleEvent') do |event|
      with_frame_tree_handled do
        handle_lifecycle_event(event)
      end
    end
    client.on_event('Audits.issueAdded') do |event|
      @page.emit_event(PageEmittedEvents::Issue, Puppeteer::Issue.new(event['issue']))
    end
  end

  attr_reader :client, :timeout_settings

  # When the main frame is replaced by another main frame, preserve the
  # existing Frame object while replacing its ID, client, and frame tree.
  def swap_frame_tree(client)
    @client = client
    frame = @main_frame
    if frame
      target_id = client.target.target_id
      @frame_naviigated_received << target_id
      @frames.delete(frame.id)
      frame.id = target_id
      @frames[target_id] = frame
      frame.send(:update_client, client)
    end

    setup_listeners(client)
    setup_client_disconnect_listener(client)
    init(client.target.target_id, client)
    @network_manager.add_client(client)
    emit_event(FrameManagerEmittedEvents::FrameSwappedByActivation, frame) if frame
  end

  def register_speculative_session(client)
    @network_manager.add_client(client)
  end

  private def setup_client_disconnect_listener(client)
    client.once(CDPSessionEmittedEvents::Disconnected) do
      Async do
        handle_client_disconnect(client)
      rescue => err
        log_error(err)
      end
    end
  end

  # A disconnected primary client can mean either that the page closed or
  # that a prerendered target is about to replace it. Wait for one of those
  # events instead of guessing with a timer.
  private def handle_client_disconnect(client)
    frame = @main_frame
    return unless frame
    return unless @client == client

    unless @page.browser.connected? && !@page.closed?
      remove_frame_recursively(frame)
      return
    end

    frame.child_frames.each { |child| remove_frame_recursively(child) }
    swapped = Async::Promise.new
    swap_listener_id = add_event_listener(FrameManagerEmittedEvents::FrameSwappedByActivation) do |swapped_frame|
      swapped.resolve(true) if swapped_frame == frame && !swapped.resolved?
    end
    close_listener_id = @page.add_event_listener(PageEmittedEvents::Close) do
      swapped.resolve(false) unless swapped.resolved?
    end

    remove_frame_recursively(frame) unless swapped.wait
  ensure
    remove_event_listener(swap_listener_id) if swap_listener_id
    @page.remove_event_listener(close_listener_id) if close_listener_id
  end

  private def init(target_id, cdp_session = nil)
    @frames_pending_target_init[target_id] ||= Async::Promise.new
    client = cdp_session || @client

    prepare_frame_tree_handling
    promises = [
      client.async_send_message('Page.enable'),
      client.async_send_message('Page.getFrameTree'),
      @visualize_clicks ? client.async_send_message('Page.setInputVisualization', clicks: true) : nil,
    ].compact
    results = Puppeteer::AsyncUtils.await_promise_all(*promises)
    frame_tree = results[1]['frameTree']
    handle_frame_tree(client, frame_tree)
    finish_frame_tree_handling
    Puppeteer::AsyncUtils.await_promise_all(
      client.async_send_message('Page.setLifecycleEventsEnabled', enabled: true),
      client.async_send_message('Runtime.enable'),
      @page.browser.issues_enabled? ? client.async_send_message('Audits.enable') : nil,
    )
    ensure_isolated_world(client, UTILITY_WORLD_NAME)
    if cdp_session && (frame = @frames[target_id])
      @scripts_to_evaluate_on_new_document.each_value do |script|
        frame.add_preload_script(script)
      end
      @bindings.each do |binding|
        frame.add_exposed_function_binding(binding)
      end
    end
    @network_manager.init unless cdp_session
  rescue => err
    # The target might have been closed before the initialization finished.
    if err.message.include?('Target closed') || err.message.include?('Session closed')
      finish_frame_tree_handling
      return
    end

    raise
  ensure
    finish_frame_tree_handling if @frame_tree_handled_promise && !@frame_tree_handled_promise.resolved?
    @frames_pending_target_init.delete(target_id)&.resolve(nil)
  end

  define_async_method :async_init

  attr_reader :network_manager

  class NavigationError < Puppeteer::Error; end

  # @param frame [Puppeteer::Frame]
  # @param url [String]
  # @param {!{referer?: string, referrerPolicy?: string, timeout?: number, waitUntil?: string|!Array<string>}=} options
  # @return [Puppeteer::HTTPResponse]
  def navigate_frame(frame, url, referer: nil, referrer_policy: nil, timeout: nil, wait_until: nil)
    assert_no_legacy_navigation_options(wait_until: wait_until)
    unless @page.browser.url_allowed?(url)
      raise Puppeteer::Error.new(
        "Navigation to #{url} is blocked by blocklist/allowlist rules",
      )
    end

    referrer_policy ||= @network_manager.extra_http_headers['referer-policy']
    protocol_referrer_policy = referrer_policy_to_protocol(referrer_policy)
    navigate_params = {
      url: url,
      referrer: referer || @network_manager.extra_http_headers['referer'],
      referrerPolicy: protocol_referrer_policy,
      frameId: frame.id,
    }.compact
    option_wait_until = wait_until || ['load']
    option_timeout = timeout || @timeout_settings.navigation_timeout

    watcher = Puppeteer::LifecycleWatcher.new(self, frame, option_wait_until, option_timeout)
    ensure_new_document_navigation = false

    begin
      navigate = Async do
        Puppeteer::AsyncUtils.future_with_logging do
          result = @client.send_message('Page.navigate', navigate_params)
          loader_id = result['loaderId']
          ensure_new_document_navigation = !!loader_id
          if result['errorText'] && result['errorText'] != 'net::ERR_HTTP_RESPONSE_CODE_FAILURE'
            raise NavigationError.new("#{result['errorText']} at #{url}")
          end
        end.call
      end
      Puppeteer::AsyncUtils.await_promise_race(
        navigate,
        watcher.timeout_or_termination_promise,
      )

      Puppeteer::AsyncUtils.await_promise_race(
        watcher.timeout_or_termination_promise,
        if ensure_new_document_navigation
          watcher.new_document_navigation_promise
        else
          watcher.same_document_navigation_promise
        end,
      )

      watcher.navigation_response
    rescue Puppeteer::TimeoutError => err
      raise err
    ensure
      watcher.dispose
    end
  end

  # @param timeout [number|nil]
  # @param wait_until [string|nil] 'load' | 'domcontentloaded' | 'networkidle0' | 'networkidle2'
  # @return [Puppeteer::HTTPResponse]
  def wait_for_frame_navigation(frame, timeout: nil, wait_until: nil, ignore_same_document_navigation: false)
    assert_no_legacy_navigation_options(wait_until: wait_until)

    option_wait_until = wait_until || ['load']
    option_timeout = timeout || @timeout_settings.navigation_timeout
    watcher = Puppeteer::LifecycleWatcher.new(self, frame, option_wait_until, option_timeout)
    begin
      if ignore_same_document_navigation
        Puppeteer::AsyncUtils.await_promise_race(
          watcher.timeout_or_termination_promise,
          watcher.new_document_navigation_promise,
        )
      else
        Puppeteer::AsyncUtils.await_promise_race(
          watcher.timeout_or_termination_promise,
          watcher.same_document_navigation_promise,
          watcher.new_document_navigation_promise,
        )
      end

      watcher.navigation_response
    rescue Puppeteer::TimeoutError => err
      raise err
    ensure
      watcher.dispose
    end
  end

  # @param event [Hash]
  def handle_attached_to_target(target)
    return if target.target_info.type != 'iframe'

    frame = @frames[target.target_info.target_id]
    session = target.session
    frame&.send(:update_client, session)
    setup_listeners(session)
    Async do
      async_init(target.target_info.target_id, session).wait
    rescue => err
      log_error(err)
    end
  end

  # @param event [Hash]
  def handle_detached_from_target(target)
    frame = @frames[target.target_id]
    if frame && frame.oop_frame?
      # When an OOP iframe is removed from the page, it
      # will only get a Target.detachedFromTarget event.
      remove_frame_recursively(frame)
    end
  end

  # @param event [Hash]
  def handle_lifecycle_event(event)
    frame = @frames[event['frameId']]
    return if !frame
    frame.handle_lifecycle_event(event['loaderId'], event['name'])
    emit_event(FrameManagerEmittedEvents::LifecycleEvent, frame)
  end

  private def with_frame_tree_handled(&block)
    promise = @frame_tree_handled_promise
    if promise && !promise.resolved?
      queued = false
      @frame_tree_mutex.synchronize do
        promise = @frame_tree_handled_promise
        if promise && !promise.resolved?
          @queued_frame_events << block
          queued = true
        end
      end
      return if queued
    end
    block.call
  end

  private def prepare_frame_tree_handling
    queued = nil
    @frame_tree_mutex.synchronize do
      if @frame_tree_handled_promise && !@frame_tree_handled_promise.resolved?
        @frame_tree_handled_promise.resolve(nil)
        queued = @queued_frame_events
      end
      @queued_frame_events = []
      @frame_tree_handled_promise = Async::Promise.new
    end
    queued&.each(&:call)
  end

  private def finish_frame_tree_handling
    queued = nil
    @frame_tree_mutex.synchronize do
      return unless @frame_tree_handled_promise
      @frame_tree_handled_promise.resolve(nil) unless @frame_tree_handled_promise.resolved?
      queued = @queued_frame_events
      @queued_frame_events = []
    end
    queued&.each(&:call)
  end

  # @param frame_id [String]
  def handle_frame_started_loading(frame_id)
    frame = @frames[frame_id]
    return if !frame
    frame.handle_loading_started
  end

  # @param frame_id [String]
  def handle_frame_stopped_loading(frame_id)
    frame = @frames[frame_id]
    return if !frame
    frame.handle_loading_stopped
    emit_event(FrameManagerEmittedEvents::LifecycleEvent, frame)
  end

  # @param session [Puppeteer::CDPSession]
  # @param frame_tree [Hash]
  def handle_frame_tree(session, frame_tree)
    if frame_tree['frame']['parentId']
      handle_frame_attached(session, frame_tree['frame']['id'], frame_tree['frame']['parentId'])
    end
    unless @frame_naviigated_received.delete?(frame_tree['frame']['id'])
      handle_frame_navigated(frame_tree['frame'])
    end
    return if !frame_tree['childFrames']

    frame_tree['childFrames'].each do |child|
      handle_frame_tree(session, child)
    end
  end

  # @return {!Puppeteer.Page}
  def page
    @page
  end

  # @return {!Frame}
  def main_frame
    @main_frame
  end

  # @return {!Array<!Frame>}
  def frames
    @frames.values
  end

  # @param {!string} frameId
  # @return {?Frame}
  def frame(frame_id)
    @frames[frame_id]
  end

  # @rbs binding: Puppeteer::FrameManager::ExposedFunctionBinding -- Binding to install
  # @rbs return: void -- No return value
  def add_exposed_function_binding(binding)
    @bindings.add(binding)
    for_each_frame do |frame|
      frame.add_exposed_function_binding(binding)
    end
  end

  # @rbs binding: Puppeteer::FrameManager::ExposedFunctionBinding -- Binding to remove
  # @rbs return: void -- No return value
  def remove_exposed_function_binding(binding)
    @bindings.delete(binding)
    for_each_frame do |frame|
      frame.remove_exposed_function_binding(binding)
    end
  end

  # @rbs source: String -- Script source to evaluate in every new document
  # @rbs return: Hash[String, String] -- Public preload script identifier
  def evaluate_on_new_document(source)
    result = main_frame._client.send_message(
      'Page.addScriptToEvaluateOnNewDocument',
      source: source,
    )
    identifier = result['identifier']
    preload_script = PreloadScript.new(main_frame, identifier, source)
    @scripts_to_evaluate_on_new_document[identifier] = preload_script

    for_each_frame do |frame|
      frame.add_preload_script(preload_script)
    end

    { 'identifier' => identifier }
  end

  # @rbs identifier: String -- Public preload script identifier to remove
  # @rbs return: void -- No return value
  def remove_script_to_evaluate_on_new_document(identifier)
    preload_script = @scripts_to_evaluate_on_new_document.delete(identifier)
    unless preload_script
      raise Puppeteer::Error.new("Script to evaluate on new document with id #{identifier} not found")
    end

    tasks = frames.filter_map do |frame|
      frame_identifier = preload_script.id_for_frame(frame)
      next unless frame_identifier

      Async do
        frame._client.send_message(
          'Page.removeScriptToEvaluateOnNewDocument',
          identifier: frame_identifier,
        )
      rescue => err
        log_error(err)
      end
    end
    Puppeteer::AsyncUtils.await_promise_all(*tasks)
    nil
  end

  private def for_each_frame(&action)
    tasks = frames.map do |frame|
      Async do
        action.call(frame)
      rescue => err
        # Only an out-of-process frame has a session of its own to lose.
        if frame._client == @client || !err.is_a?(Puppeteer::TargetCloseError)
          raise err
        end
      end
    end
    Puppeteer::AsyncUtils.await_promise_all(*tasks)
    nil
  end

  # @param session [Puppeteer::CDPSession]
  # @param frameId [String]
  # @param parentFrameId [String]
  def handle_frame_attached(session, frame_id, parent_frame_id)
    if @frames.has_key?(frame_id)
      frame = @frames[frame_id]
      if session && frame.oop_frame?
        # If an OOP iframes becomes a normal iframe again
        # it is first attached to the parent page before
        # the target is removed.
        frame.send(:update_client, session)
      end
      return
    end
    parent_frame = @frames[parent_frame_id]
    if parent_frame
      attach_child_frame(parent_frame, parent_frame_id, frame_id, session)
      return
    end

    if @frames_pending_target_init[parent_frame_id]
      @frames_pending_attachment[frame_id] ||= Async::Promise.new
      Async do
        @frames_pending_target_init[parent_frame_id].wait
        attach_child_frame(@frames[parent_frame_id], parent_frame_id, frame_id, session)
        @frames_pending_attachment.delete(frame_id)&.resolve(nil)
      end
      return
    end

    raise FrameNotFoundError.new("Parent frame #{parent_frame_id} not found.")
  end

  class FrameNotFoundError < Puppeteer::Error ; end

  private def attach_child_frame(parent_frame, parent_frame_id, frame_id, session)
    unless parent_frame
      raise FrameNotFoundError.new("Parent frame #{parent_frame_id} not found.")
    end

    frame = Puppeteer::Frame.new(self, parent_frame, frame_id, session, logger: @logger)
    @frames[frame.id] = frame
    emit_event(FrameManagerEmittedEvents::FrameAttached, frame)
    frame
  end

  # @param frame_payload [Hash]
  def handle_frame_navigated(frame_payload)
    frame_id = frame_payload['id']
    is_main_frame = !frame_payload['parentId']


    if @frames_pending_attachment[frame_id]
      Async do
        @frames_pending_attachment[frame_id].wait
        frame = is_main_frame ? @main_frame : @frames[frame_id]
        reattach_frame(frame, frame_id, is_main_frame, frame_payload)
      end
    else
      frame = is_main_frame ? @main_frame : @frames[frame_id]
      reattach_frame(frame, frame_id, is_main_frame, frame_payload)
    end
  end

  private def reattach_frame(frame, frame_id, is_main_frame, frame_payload)
    if !is_main_frame && !frame
      raise "Missing frame isMainFrame=#{is_main_frame}, frameId=#{frame_id}"
    end

    # Detach all child frames first.
    if frame
      frame.child_frames.each do |child|
        remove_frame_recursively(child)
      end
    end

    # Update or create main frame.
    if is_main_frame
      if frame
        # Update frame id to retain frame identity on cross-process navigation.
        if frame.id != frame_id
          old_frame_id = frame.id
          @frames.delete(old_frame_id)
          frame.id = frame_id
        end
      else
        # Initial main frame navigation.
        frame = Puppeteer::Frame.new(self, nil, frame_id, @client, logger: @logger)
      end
      @frames[frame_id] = frame
      @main_frame = frame
    end

    # Update frame payload.
    frame.navigated(frame_payload)

    emit_event(FrameManagerEmittedEvents::FrameNavigated, frame)
    @page.emit_event(PageEmittedEvents::FrameNavigatedNewDocument, frame)
  end

  # @param session [Puppeteer::CDPSession]
  # @param name [String]
  private def ensure_isolated_world(session, name)
    key = "#{session.id}:#{name}"
    return if @isolated_worlds.include?(key)

    session.send_message('Page.addScriptToEvaluateOnNewDocument',
      source: "//# sourceURL=#{Puppeteer::ExecutionContext::EVALUATION_SCRIPT_URL}",
      worldName: name,
    )
    create_isolated_worlds_promises = frames.
      select { |frame| frame._client == session }.
      map do |frame|
        Async do
          session.send_message('Page.createIsolatedWorld',
            frameId: frame.id,
            grantUniveralAccess: true,
            worldName: name,
          )
        rescue => err
          log_error(err)
        end
      end
    Puppeteer::AsyncUtils.await_promise_all(*create_isolated_worlds_promises)
    @isolated_worlds << key
  end

  # @param frame_id [String]
  # @param url [String]
  def handle_frame_navigated_within_document(frame_id, url)
    frame = @frames[frame_id]
    return unless frame
    frame.navigated_within_document(url)
    @page.emit_event(PageEmittedEvents::FrameNavigatedSameDocument, frame)
    emit_event(FrameManagerEmittedEvents::FrameNavigatedWithinDocument, frame)
    emit_event(FrameManagerEmittedEvents::FrameNavigated, frame)
  end

  # @param frame_id [String]
  # @param reason [String]
  def handle_frame_detached(frame_id, reason)
    frame = @frames[frame_id]
    if reason == 'remove'
      # Only remove the frame if the reason for the detached event is
      # an actual removement of the frame.
      # For frames that become OOP iframes, the reason would be 'swap'.
      if frame
        remove_frame_recursively(frame)
      end
    elsif reason == 'swap'
      emit_event(FrameManagerEmittedEvents::FrameSwapped, frame)
    end
  end

  # @param context_payload [Hash]
  # @pram session [Puppeteer::CDPSession]
  def handle_execution_context_created(context_payload, session)
    frame = if_present(context_payload.dig('auxData', 'frameId')) { |frame_id| @frames[frame_id] }
    origin = context_payload['origin']

    world = nil
    if frame
      # commented out the original implementation for allowing us to use Frame#evaluate on OOP iframe.
      #
      # # Only care about execution contexts created for the current session.
      # return if @client != session

      if context_payload.dig('auxData', 'isDefault')
        world = frame.main_world
      elsif context_payload['name'] == UTILITY_WORLD_NAME && !frame.puppeteer_world.has_context?
        # In case of multiple sessions to the same target, there's a race between
        # connections so we might end up creating multiple isolated worlds.
        # We can use either.
        world = frame.puppeteer_world
      elsif extension_origin?(origin)
        extension_id = extract_extension_id(origin)
        if extension_id
          world = frame.extension_worlds[extension_id]
          unless world
            world = Puppeteer::IsolaatedWorld.new(frame._client || @client, self, frame, @timeout_settings, logger: @logger)
            frame.extension_worlds[extension_id] = world
          end
          world.origin = origin
          world.world_id = extension_id
          frame.page.browser.prefetch_extension(extension_id)
        else
          log_error('Error while parsing extension id')
          return
        end
      end
    end

    if context_payload.dig('auxData', 'type') == 'isolated'
      @isolated_worlds << context_payload['name']
    end

    context = Puppeteer::ExecutionContext.new(frame&._client || @client, context_payload, world, logger: world&.logger)
    if world
      world.context = context
    end
    key = "#{session.id}:#{context_payload['id']}"
    @context_id_to_context[key] = context
  end

  private def extension_origin?(origin)
    origin.is_a?(String) && origin.start_with?(CHROME_EXTENSION_PREFIX)
  end

  private def extract_extension_id(origin)
    return nil unless extension_origin?(origin)

    path_part = origin[CHROME_EXTENSION_PREFIX.length..]
    return nil unless path_part
    slash_index = path_part.index('/')
    slash_index ? path_part[0...slash_index] : path_part
  end

  # @param execution_context_id [Integer]
  # @param session [Puppeteer::CDPSEssion]
  def handle_execution_context_destroyed(execution_context_id, session)
    key = "#{session.id}:#{execution_context_id}"
    context = @context_id_to_context[key]
    return unless context
    @context_id_to_context.delete(key)
    context.dispose
    context.world&.delete_context(context)
  end

  # @param session [Puppeteer::CDPSession]
  def handle_execution_contexts_cleared(session)
    session_id = session.id
    @context_id_to_context.select! do |execution_context_id, context|
      key_session_id, _context_id = execution_context_id.split(':', 2)
      # Make sure to only clear execution contexts that belong
      # to the current session.
      if key_session_id != session_id
        true # keep
      else
        context.dispose
        context.world&.delete_context(context)
        false # remove
      end
    end
  end

  def find_execution_context(context_id, session)
    @context_id_to_context["#{session.id}:#{context_id}"]
  end

  def visualize_input(clicks)
    @visualize_clicks = clicks
    frames.map(&:_client).uniq.each do |client|
      client.send_message('Page.setInputVisualization', clicks: clicks)
    rescue Puppeteer::TargetCloseError
      raise if client == @client
    end
  end

  def execution_context_by_id(context_id, session)
    key = "#{session.id}:#{context_id}"
    @context_id_to_context[key] or raise "INTERNAL ERROR: missing context with id = #{context_id}"
  end

  # @param {!Frame} frame
  private def remove_frame_recursively(frame)
    frame.child_frames.each do |child|
      remove_frame_recursively(child)
    end
    frame.detach
    @frames.delete(frame.id)
    emit_event(FrameManagerEmittedEvents::FrameDetached, frame)
  end

  private def referrer_policy_to_protocol(referrer_policy)
    return nil if referrer_policy.nil?

    referrer_policy.to_s.gsub(/-([a-z])/) { Regexp.last_match(1).upcase }
  end

  private def assert_no_legacy_navigation_options(wait_until:)
    if wait_until == 'networkidle'
      raise ArgumentError.new('ERROR: "networkidle" option is no longer supported. Use "networkidle2" instead')
    end
  end

  # Forwards errors to the custom error logger (when configured) while
  # preserving the traditional DEBUG output.
  private def log_error(error)
    @logger&.call(Puppeteer::DebugPrefixes::ERROR)&.call(error)
    debug_puts(error)
  end
end
