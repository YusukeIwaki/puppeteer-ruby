# rbs_inline: enabled

require 'base64'
require 'fileutils'
require 'json'
require 'objspace'
require "stringio"

require_relative './remote_exception'
require_relative './page/metrics'
require_relative './page/pdf_options'
require_relative './page/screenshot_options'
require_relative './page/screenshot_task_queue'

class Puppeteer::Page
  include Puppeteer::DebugPrint
  include Puppeteer::EventCallbackable
  include Puppeteer::IfPresent
  using Puppeteer::DefineAsyncMethod

  # @rbs client: Puppeteer::CDPSession -- CDP session for the page
  # @rbs target: Puppeteer::Target -- Target associated with the page
  # @rbs ignore_https_errors: bool -- Ignore HTTPS errors
  # @rbs default_viewport: Puppeteer::Viewport? -- Default viewport for new pages
  # @rbs network_enabled: bool -- Whether network events are enabled
  # @rbs return: Puppeteer::Page -- Created page instance
  def self.create(client, target, ignore_https_errors, default_viewport, network_enabled: true, logger: nil)
    page = Puppeteer::Page.new(client, target, ignore_https_errors, network_enabled: network_enabled, logger: logger)
    page.init
    if default_viewport
      begin
        page.viewport = default_viewport
      rescue Puppeteer::TargetCloseError => error
        # The target may already be gone; log and continue like upstream.
        page.send(:log_error, error)
      end
    end
    page
  end

  # @rbs client: Puppeteer::CDPSession -- CDP session for the page
  # @rbs target: Puppeteer::Target -- Target associated with the page
  # @rbs ignore_https_errors: bool -- Ignore HTTPS errors
  # @rbs network_enabled: bool -- Whether network events are enabled
  # @rbs return: void -- No return value
  def initialize(client, target, ignore_https_errors, network_enabled: true, logger: nil)
    @closed = false
    @logger = logger
    @client = client
    @target = target
    @tab_session = client.parent_session || client
    @tab_target = @tab_session.target || target
    @tab_id = @tab_target.target_id
    @keyboard = Puppeteer::Keyboard.new(client)
    @mouse = Puppeteer::Mouse.new(client, @keyboard)
    @timeout_settings = Puppeteer::TimeoutSettings.new
    @touchscreen = Puppeteer::TouchScreen.new(client, @keyboard)
    @frame_manager = Puppeteer::FrameManager.new(client, self, ignore_https_errors, @timeout_settings, network_enabled: network_enabled, logger: logger)
    @emulation_manager = Puppeteer::EmulationManager.new(client, logger: logger)
    @tracing = Puppeteer::Tracing.new(client)
    @webmcp = Puppeteer::WebMCP.new(client, @frame_manager, logger: logger)
    @page_bindings = {}
    @page_binding_ids = {}
    @exposed_function_bindings = {}
    @coverage = Puppeteer::Coverage.new(client, logger: logger)
    @javascript_enabled = true
    @screencast_session_count = 0
    @screencast_start_promise = nil
    @screencast_mutex = Mutex.new
    @inflight_requests = Set.new
    @request_intercepted_listener_map = ObjectSpace::WeakMap.new
    @attached_sessions = Set.new
    @primary_session_listener_ids = []

    @workers = {}
    @user_drag_interception_enabled = false
    @dragging = false
    @service_worker_bypassed = false

    @swapped_session_listener_id = @tab_session.add_event_listener(CDPSessionEmittedEvents::Swapped) do |session|
      Async do
        handle_activation(session)
      rescue => err
        log_error(err)
      end
    end
    @secondary_session_listener_id = @tab_session.add_event_listener(CDPSessionEmittedEvents::Ready) do |session|
      handle_secondary_target(session)
    end
    @target_manager = @target.target_manager
    @target_changed_listener_id = @target_manager.add_event_listener(TargetManagerEmittedEvents::TargetChanged) do |changed, info|
      close_if_discarded if changed == @tab_target && info.subtype == 'unloaded'
    end
    @target_gone_listener_id = @target_manager.add_event_listener(
      TargetManagerEmittedEvents::TargetGone,
      &method(:handle_detached_from_target)
    )

    @frame_manager.on_event(FrameManagerEmittedEvents::FrameAttached) do |event|
      emit_event(PageEmittedEvents::FrameAttached, event)
    end
    @frame_manager.on_event(FrameManagerEmittedEvents::FrameDetached) do |event|
      emit_event(PageEmittedEvents::FrameDetached, event)
    end
    @frame_manager.on_event(FrameManagerEmittedEvents::FrameNavigated) do |event|
      emit_event(PageEmittedEvents::FrameNavigated, event)
    end

    network_manager = @frame_manager.network_manager
    network_manager.on_event(NetworkManagerEmittedEvents::Request) do |event|
      @inflight_requests.add(event)
      forward_event(PageEmittedEvents::Request, event)
    end
    network_manager.on_event(NetworkManagerEmittedEvents::Response) do |event|
      forward_event(PageEmittedEvents::Response, event)
    end
    network_manager.on_event(NetworkManagerEmittedEvents::RequestServedFromCache) do |event|
      forward_event(PageEmittedEvents::RequestServedFromCache, event)
    end
    network_manager.on_event(NetworkManagerEmittedEvents::RequestFailed) do |event|
      @inflight_requests.delete(event)
      forward_event(PageEmittedEvents::RequestFailed, event)
    end
    network_manager.on_event(NetworkManagerEmittedEvents::RequestFinished) do |event|
      @inflight_requests.delete(event)
      forward_event(PageEmittedEvents::RequestFinished, event)
    end
    @file_chooser_interception_is_disabled = false
    @file_chooser_interceptors = Set.new

    setup_primary_target_listeners(@client)
  end

  private def setup_primary_target_listeners(client)
    listener_id = client.add_event_listener(CDPSessionEmittedEvents::Ready) do |session|
      handle_attached_to_session(session)
    end
    @primary_session_listener_ids << [client, listener_id]

    client.on_event('Page.domContentEventFired') do |event|
      emit_event(PageEmittedEvents::DOMContentLoaded)
    end
    client.on_event('Page.loadEventFired') do |event|
      emit_event(PageEmittedEvents::Load)
    end
    client.add_event_listener('Runtime.consoleAPICalled') do |event|
      handle_console_api(event)
    end
    client.on_event('Page.javascriptDialogOpening') do |event|
      handle_dialog_opening(event)
    end
    client.on_event('Runtime.exceptionThrown') do |exception|
      handle_exception(exception['exceptionDetails'])
    end
    client.on_event('Inspector.targetCrashed') do |event|
      handle_target_crashed
    end
    client.on_event('Performance.metrics') do |event|
      emit_event(PageEmittedEvents::Metrics, MetricsEvent.new(event))
    end
    client.on_event('Log.entryAdded') do |event|
      handle_log_entry_added(event)
    end
    client.on_event('Page.fileChooserOpened') do |event|
      handle_file_chooser(event)
    end
  end

  private def handle_activation(session)
    @client = session
    @target = session.target
    @target.adopt_page(self)
    @keyboard.update_client(session)
    @mouse.update_client(session)
    @touchscreen.update_client(session)
    @emulation_manager.update_client(session)
    @tracing.update_client(session)
    @webmcp.update_client(session)
    @coverage.update_client(session)
    @frame_manager.swap_frame_tree(session)
    setup_primary_target_listeners(session)
  end

  private def handle_secondary_target(session)
    target = session.target
    return unless target&.target_info&.subtype == 'prerender'

    @frame_manager.register_speculative_session(session)
    @emulation_manager.register_speculative_session(session)
  end

  # @rbs return: Hash[Symbol, untyped]? -- Tab strip information if available
  def tab_info
    data = @tab_session.send_message('Target.getTargetInfo').dig('targetInfo', 'embedderData')
    return nil unless data && data['tabStripIndex'].is_a?(Numeric)

    { index: data['tabStripIndex'], active: data['tabActive'] || false,
      pinned: data['tabPinned'] || false, group_id: data['tabGroupId'] }.compact
  end

  # @rbs clicks: bool? -- Show click indicators, nil resets the setting
  # @rbs return: void -- Update all frame sessions
  def visualize_input(clicks: nil)
    @frame_manager.visualize_input(!!clicks)
  end

  private def mark_closed
    return if @closed

    cleanup_page_listeners
    @closed = true
    emit_event(PageEmittedEvents::Close)
  end

  private def cleanup_page_listeners
    return if @page_listeners_cleaned

    @page_listeners_cleaned = true
    @primary_session_listener_ids.each do |session, listener_id|
      session.remove_event_listener(listener_id)
    end
    @tab_session.remove_event_listener(@swapped_session_listener_id, @secondary_session_listener_id)
    @target_manager.remove_event_listener(@target_gone_listener_id, @target_changed_listener_id)
  end

  # A crash leaves the primary target attached. Prerender activation can
  # detach it while the tab stays loaded. Only a discard satisfies both.
  private def close_if_discarded
    mark_closed unless @tab_target._child_targets.include?(@target)
  end

  private def handle_detached_from_target(target)
    close_if_discarded if target == @target && @tab_target.unloaded?
    if target == @tab_target
      mark_closed
      return
    end

    session_id = target.session&.id
    @frame_manager.handle_detached_from_target(target)
    return unless session_id
    worker = @workers.delete(session_id)
    return unless worker
    emit_event(PageEmittedEvents::WorkerDestroyed, worker)
  end

  private def handle_attached_to_session(session)
    return if @attached_sessions.include?(session)
    @attached_sessions << session
    session.on(CDPSessionEmittedEvents::Ready) do |child_session|
      handle_attached_to_session(child_session)
    end

    target = session.target
    return unless target
    handle_attached_to_target(target)
  end

  private def handle_attached_to_target(target)
    @frame_manager.handle_attached_to_target(target)
    session = target.session
    if session && target.raw_type != 'worker'
      @frame_manager.network_manager.add_client(session)
    end
    if target.raw_type == 'worker'
      return unless session

      console_api_called = lambda do |world, event, source|
        values = event['args'].map do |arg|
          remote_object = Puppeteer::RemoteObject.new(arg)
          Puppeteer::JSHandle.create(context: world.execution_context, remote_object: remote_object)
        end
        add_console_message(event['type'], values, event['stackTrace'], worker: source)
      end
      exception_thrown = method(:handle_exception)

      worker = Puppeteer::CdpWebWorker.new(
        session,
        target.url,
        target.target_id,
        target.raw_type,
        console_api_called,
        exception_thrown,
        network_manager: @frame_manager.network_manager,
        logger: @logger,
      )
      @workers[session.id] = worker
      emit_event(PageEmittedEvents::WorkerCreated, worker)
    end
  end

  # @rbs return: Array[untyped] -- Initialization results
  def init
    Puppeteer::AsyncUtils.await_promise_all(
      @frame_manager.async_init(@target.target_id),
      @client.async_send_message('Performance.enable'),
      @client.async_send_message('Log.enable'),
      @webmcp.async_initialize_domain,
    )
  rescue Puppeteer::TargetCloseError => error
    # The target may already be gone; log and continue like upstream.
    log_error(error)
    []
  end

  # @rbs return: bool -- Whether drag interception is enabled
  def drag_interception_enabled?
    @user_drag_interception_enabled
  end
  alias_method :drag_interception_enabled, :drag_interception_enabled?

  # @internal Whether a non-intercepted drag is in progress (mirrors
  # upstream Page._isDragging; managed by ElementHandle#drag/#drop).
  #
  # @rbs return: bool -- Whether a drag is in progress
  def dragging?
    @dragging
  end

  # @internal
  #
  # @rbs value: bool -- New dragging state
  # @rbs return: void -- No return value
  def dragging=(value)
    @dragging = value
  end

  # @rbs event_name: (String | Symbol) -- Page event name
  # @rbs &block: ^(untyped) -> void -- Event handler
  # @rbs return: String -- Listener ID
  def on(event_name, &block)
    unless PageEmittedEvents.values.include?(event_name.to_s)
      raise ArgumentError.new("Unknown event name: #{event_name}. Known events are #{PageEmittedEvents.values.to_a.join(", ")}")
    end

    if event_name.to_s == 'request'
      wrapped = ->(req) { req.enqueue_intercept_action(-> { block.call(req) }) }
      if (listeners = @request_intercepted_listener_map[block])
        listeners << wrapped
      else
        @request_intercepted_listener_map[block] = [wrapped]
      end
      super('request', &wrapped)
    else
      super(event_name.to_s, &block)
    end
  end

  # @rbs event_name: (String | Symbol) -- Page event name
  # @rbs &block: ^(untyped) -> void -- Event handler
  # @rbs return: String -- Listener ID
  def once(event_name, &block)
    unless PageEmittedEvents.values.include?(event_name.to_s)
      raise ArgumentError.new("Unknown event name: #{event_name}. Known events are #{PageEmittedEvents.values.to_a.join(", ")}")
    end

    if event_name.to_s == 'request'
      wrapped = ->(req) { req.enqueue_intercept_action(-> { block.call(req) }) }
      if (listeners = @request_intercepted_listener_map[block])
        listeners << wrapped
      else
        @request_intercepted_listener_map[block] = [wrapped]
      end
      super('request', &wrapped)
    else
      super(event_name.to_s, &block)
    end
  end

  # @rbs event_name_or_id: (String | Symbol) -- Page event name or listener ID
  # @rbs listener: Proc? -- Event handler to remove
  # @rbs return: void -- No return value
  def off(event_name_or_id, listener = nil, &block)
    listener ||= block
    if listener && PageEmittedEvents.values.include?(event_name_or_id.to_s)
      event_name = event_name_or_id.to_s
      if event_name == 'request'
        listeners = @request_intercepted_listener_map[listener]
        wrapped = listeners&.shift
        return unless wrapped
        if listeners.empty?
          if @request_intercepted_listener_map.respond_to?(:delete)
            @request_intercepted_listener_map.delete(listener)
          else
            @request_intercepted_listener_map[listener] = nil
          end
        end
        super(event_name, wrapped)
      else
        super(event_name, listener)
      end
    else
      super(event_name_or_id)
    end
  end

  # @rbs event: Hash[String, untyped] -- File chooser event payload
  # @rbs return: void -- No return value
  def handle_file_chooser(event)
    return unless event['backendNodeId']
    return if @file_chooser_interceptors.empty?

    frame = @frame_manager.frame(event['frameId'])
    element = frame.main_world.adopt_backend_node(event['backendNodeId'])
    interceptors = @file_chooser_interceptors.to_a
    file_chooser = Puppeteer::FileChooser.new(element, event)
    interceptors.each do |promise|
      promise.resolve(file_chooser)
    end
  end

  # @rbs timeout: Numeric? -- Timeout in milliseconds
  # @rbs return: Puppeteer::FileChooser -- File chooser handle
  def wait_for_file_chooser(timeout: nil)
    option_timeout = timeout || @timeout_settings.timeout
    promise = Async::Promise.new
    first = @file_chooser_interceptors.empty?
    @file_chooser_interceptors << promise
    begin
      @client.send_message('Page.setInterceptFileChooserDialog', enabled: true) if first
      if option_timeout == 0
        promise.wait
      else
        Puppeteer::AsyncUtils.async_timeout(option_timeout, promise).wait
      end
    rescue Async::TimeoutError
      raise Puppeteer::TimeoutError.new("Waiting for `FileChooser` failed: #{option_timeout}ms exceeded")
    ensure
      @file_chooser_interceptors.delete(promise)
      if @file_chooser_interceptors.empty?
        begin
          @client.send_message('Page.setInterceptFileChooserDialog', enabled: false)
        rescue Puppeteer::Connection::ProtocolError => error
          log_error(error)
        end
      end
    end
  end

  define_async_method :async_wait_for_file_chooser

  # @rbs geolocation: Puppeteer::Geolocation? -- Geolocation override
  # @rbs return: void -- No return value
  def geolocation=(geolocation)
    if geolocation
      @client.send_message('Emulation.setGeolocationOverride', geolocation.to_h)
    else
      @client.send_message('Emulation.clearGeolocationOverride')
    end
  end

  attr_reader :javascript_enabled, :service_worker_bypassed, :target, :client, :logger

  # @rbs return: String -- Tab target id
  def _tab_id
    return @tab_id if @tab_id

    parent_session = @client.respond_to?(:parent_session) ? @client.parent_session : nil
    @tab_id = parent_session&.target&.target_id || @target.target_id
  end

  # @rbs other: Object -- Other object to compare
  # @rbs return: bool -- Equality result
  def ==(other)
    other = other.__getobj__ if other.is_a?(Puppeteer::ReactorRunner::Proxy)
    return true if equal?(other)
    return false unless other.is_a?(Puppeteer::Page)
    return false unless @target&.target_id && other.target&.target_id

    @target.target_id == other.target.target_id
  end
  alias_method :javascript_enabled?, :javascript_enabled
  alias_method :service_worker_bypassed?, :service_worker_bypassed

  # @rbs return: Puppeteer::Browser -- Owning browser
  def browser
    @target.browser
  end

  # @rbs return: Puppeteer::BrowserContext -- Owning browser context
  def browser_context
    @target.browser_context
  end

  # @rbs return: bool -- Whether DevTools is attached to this page
  def has_dev_tools
    !!browser._has_devtools_target(@target.target_id)
  end

  # @rbs return: Puppeteer::Page -- Existing or newly opened DevTools page
  def open_dev_tools
    page_target_id = @target.target_id
    devtools_target_id = browser._has_devtools_target(page_target_id)
    if devtools_target_id
      return browser._get_devtools_target_page(devtools_target_id)
    end

    browser._create_devtools_page(page_target_id)
  end

  define_async_method :async_open_dev_tools

  # @rbs extension: Puppeteer::Extension -- Extension to trigger
  # @rbs return: void -- No return value
  def trigger_extension_action(extension)
    extension.trigger_action(self)
  end

  # @rbs return: Array[untyped] -- Extension execution realms on the main frame
  def extension_realms
    main_frame.extension_realms
  end

  class TargetCrashedError < Puppeteer::Error; end

  private def handle_target_crashed
    emit_event(PageEmittedEvents::Error, TargetCrashedError.new('Page crashed!'))
  end

  private def handle_log_entry_added(event)
    entry = event['entry']
    level = entry['level']
    text = entry['text']
    source = entry['source']
    url = entry['url']
    line_number = entry['lineNumber']

    if_present(entry['args']) do |args|
      args.map do |arg|
        Puppeteer::RemoteObject.new(arg).async_release(@client, @logger)
      end
    end
    if source != 'worker'
      console_message_location = Puppeteer::ConsoleMessage::Location.new(
        url: url,
        line_number: line_number,
      )
      forward_event(PageEmittedEvents::Console,
        Puppeteer::ConsoleMessage.new(level, text, [], console_message_location, page: self))
    end
  end

  # @rbs return: Puppeteer::Frame -- Main frame
  def main_frame
    @frame_manager.main_frame
  end

  attr_reader :touchscreen, :coverage, :tracing, :webmcp
  alias_method :touch_screen, :touchscreen

  # @rbs return: Puppeteer::Accessibility -- Main-frame accessibility tree
  def accessibility
    main_frame.accessibility
  end

  # @rbs block: Proc? -- Optional block for instance_eval
  # @rbs return: Puppeteer::Keyboard -- Keyboard instance
  def keyboard(&block)
    @keyboard.instance_eval(&block) unless block.nil?

    @keyboard
  end

  # @rbs return: Array[Puppeteer::Frame] -- All frames
  def frames
    @frame_manager.frames
  end

  # @rbs return: Array[untyped] -- Active web workers
  def workers
    @workers.values
  end

  # @rbs value: bool -- Enable request interception
  # @rbs return: void -- No return value
  def request_interception=(value)
    @frame_manager.network_manager.request_interception = value
  end

  # @rbs enabled: bool -- Enable drag interception
  # @rbs return: void -- No return value
  def drag_interception_enabled=(enabled)
    @user_drag_interception_enabled = enabled
    @client.send_message('Input.setInterceptDrags', enabled: enabled)
  end

  # @rbs bypass: bool -- Bypass service workers
  # @rbs return: void -- No return value
  def service_worker_bypassed=(bypass)
    @service_worker_bypassed = bypass
    @client.send_message('Network.setBypassServiceWorker', bypass: bypass)
  end

  # @rbs enabled: bool -- Enable offline mode
  # @rbs return: void -- No return value
  def offline_mode=(enabled)
    @frame_manager.network_manager.offline_mode = enabled
  end

  # @rbs network_condition: Puppeteer::NetworkCondition? -- Network condition override
  # @rbs return: void -- No return value
  def emulate_network_conditions(network_condition)
    @frame_manager.network_manager.emulate_network_conditions(network_condition)
  end

  # @rbs timeout: Numeric? -- Default navigation timeout in milliseconds
  # @rbs return: void -- No return value
  def default_navigation_timeout=(timeout)
    @timeout_settings.default_navigation_timeout = timeout
  end

  # @rbs timeout: Numeric? -- Default timeout in milliseconds
  # @rbs return: void -- No return value
  def default_timeout=(timeout)
    @timeout_settings.default_timeout = timeout
  end

  # @rbs return: Numeric -- Default timeout in milliseconds
  def default_timeout
    @timeout_settings.timeout
  end

  # @rbs selector_or_function: String -- Selector or JS function
  # @rbs return: Puppeteer::Locator -- Locator for selector or function
  def locator(selector_or_function)
    if Puppeteer::Locator.function_string?(selector_or_function)
      Puppeteer::FunctionLocator.create(self, selector_or_function)
    else
      Puppeteer::NodeLocator.create(self, selector_or_function)
    end
  end

  # `$()` in JavaScript.
  # @rbs selector: String -- CSS selector
  # @rbs return: Puppeteer::ElementHandle? -- Matching element or nil
  def query_selector(selector)
    main_frame.query_selector(selector)
  end
  alias_method :S, :query_selector

  define_async_method :async_query_selector

  # `$$()` in JavaScript.
  # @rbs selector: String -- CSS selector
  # @rbs isolate: bool? -- Use isolated world for queries
  # @rbs return: Array[Puppeteer::ElementHandle] -- Matching elements
  def query_selector_all(selector, isolate: nil)
    main_frame.query_selector_all(selector, isolate: isolate)
  end
  alias_method :SS, :query_selector_all

  define_async_method :async_query_selector_all

  # @rbs page_function: String -- Function or expression to evaluate
  # @rbs args: Array[untyped] -- Arguments for evaluation
  # @rbs return: Puppeteer::JSHandle -- Handle to evaluation result
  def evaluate_handle(page_function, *args)
    context = main_frame.execution_context
    context.evaluate_handle(page_function, *args)
  end

  define_async_method :async_evaluate_handle

  # @rbs prototype_handle: Puppeteer::JSHandle -- Prototype handle
  # @rbs return: Puppeteer::JSHandle -- Handle to query result
  def query_objects(prototype_handle)
    context = main_frame.execution_context
    context.query_objects(prototype_handle)
  end

  # `$eval()` in JavaScript.
  # @rbs selector: String -- CSS selector
  # @rbs page_function: String -- Function or expression to evaluate
  # @rbs args: Array[untyped] -- Arguments for evaluation
  # @rbs return: untyped -- Evaluation result
  def eval_on_selector(selector, page_function, *args)
    main_frame.eval_on_selector(selector, page_function, *args)
  end
  alias_method :Seval, :eval_on_selector

  define_async_method :async_eval_on_selector

  # `$$eval()` in JavaScript.
  # @rbs selector: String -- CSS selector
  # @rbs page_function: String -- Function or expression to evaluate
  # @rbs args: Array[untyped] -- Arguments for evaluation
  # @rbs return: untyped -- Evaluation result
  def eval_on_selector_all(selector, page_function, *args)
    main_frame.eval_on_selector_all(selector, page_function, *args)
  end
  alias_method :SSeval, :eval_on_selector_all

  define_async_method :async_eval_on_selector_all

  # `$x()` in JavaScript. $ is not allowed to use as a method name in Ruby.
  # @rbs expression: String -- XPath expression
  # @rbs return: Array[Puppeteer::ElementHandle] -- Matching elements
  def Sx(expression)
    main_frame.Sx(expression)
  end

  define_async_method :async_Sx

  # @rbs urls: Array[String] -- URLs to fetch cookies for
  # @rbs return: Array[Hash[String, untyped]] -- Cookies list
  def cookies(*urls)
    @client.send_message('Network.getCookies', urls: (urls.empty? ? [url] : urls))['cookies']
  end

  # check if each cookie element has required fields ('name' and 'value')
  private def assert_cookie_params(cookies, requires:)
    return if cookies.all? do |cookie|
      requires.all? { |field_name| cookie[field_name] || cookie[field_name.to_s] }
    end

    raise ArgumentError.new("Each coookie must have #{requires.join(" and ")} attribute.")
  end

  private def convert_same_site_for_cdp(same_site)
    case same_site
    when 'Strict', 'Lax', 'None'
      same_site
    else
      nil
    end
  end

  # @rbs cookies: Array[Hash[Symbol | String, untyped]] -- cookies parameter
  # @rbs return: void -- No return value
  def delete_cookie(*cookies)
    assert_cookie_params(cookies, requires: %i(name))

    page_url = url
    starts_with_http = page_url.start_with?("http")
    cookies.each do |cookie|
      item = (starts_with_http ? { url: page_url } : {}).merge(cookie)
      @client.send_message("Network.deleteCookies", item)
    end
  end

  # @rbs cookies: Array[Hash[Symbol | String, untyped]] -- cookies parameter
  # @rbs return: void -- No return value
  def set_cookie(*cookies)
    assert_cookie_params(cookies, requires: %i(name value))

    page_url = url
    starts_with_http = page_url.start_with?("http")
    items = cookies.map do |cookie|
      (starts_with_http ? { url: page_url } : {}).merge(cookie).tap do |item|
        item_name = item[:name] || item['name']
        item_url = item[:url] || item['url']
        raise ArgumentError.new("Blank page can not have cookie \"#{item_name}\"") if item_url == "about:blank"
        raise ArgumentError.new("Data URL page can not have cookie \"#{item_name}\"") if item_url&.start_with?("data:")

        same_site =
          if item.key?(:sameSite)
            item[:sameSite]
          elsif item.key?('sameSite')
            item['sameSite']
          elsif item.key?(:same_site)
            item[:same_site]
          else
            item['same_site']
          end

        converted_same_site = convert_same_site_for_cdp(same_site)
        item.delete(:sameSite)
        item.delete('sameSite')
        item.delete(:same_site)
        item.delete('same_site')
        item[:sameSite] = converted_same_site if converted_same_site
      end
    end
    delete_cookie(*items)
    unless items.empty?
      @client.send_message("Network.setCookies", cookies: items)
    end
  end

  # @rbs url: String? -- Script URL
  # @rbs path: String? -- Path to script file
  # @rbs content: String? -- Script contents
  # @rbs type: String? -- Script type
  # @rbs id: String? -- Script element ID
  # @rbs return: Puppeteer::ElementHandle -- Script element handle
  def add_script_tag(url: nil, path: nil, content: nil, type: nil, id: nil)
    main_frame.add_script_tag(url: url, path: path, content: content, type: type, id: id)
  end

  # @rbs url: String? -- Stylesheet URL
  # @rbs path: String? -- Path to stylesheet file
  # @rbs content: String? -- Stylesheet contents
  # @rbs return: Puppeteer::ElementHandle -- Style element handle
  def add_style_tag(url: nil, path: nil, content: nil)
    main_frame.add_style_tag(url: url, path: path, content: content)
  end

  # @rbs name: String -- Binding name
  # @rbs puppeteer_function: Proc -- Ruby callback
  # @rbs return: void -- No return value
  def expose_function(name, puppeteer_function)
    if @page_bindings[name]
      raise ArgumentError.new("Failed to add page binding with name `#{name}` already exists!")
    end
    @page_bindings[name] = puppeteer_function

    add_page_binding = <<~JAVASCRIPT
    function (type, bindingName, prefix) {
      if (globalThis[bindingName]) {
        return;
      }

      globalThis[bindingName] = (...args) => {
        const me = globalThis[bindingName];
        let callbacks = me.callbacks;
        if (!callbacks) {
          callbacks = new Map();
          me.callbacks = callbacks;
        }
        const seq = (me.lastSeq || 0) + 1;
        me.lastSeq = seq;
        const promise = new Promise((resolve, reject) =>
          callbacks.set(seq, { resolve, reject })
        );
        globalThis[prefix + bindingName](
          JSON.stringify({ type, name: bindingName, seq, args })
        );
        return promise;
      };
    }
    JAVASCRIPT

    source = JavaScriptFunction.new(
      add_page_binding,
      ['exposedFun', name, Puppeteer::FrameManager::CDP_BINDING_PREFIX],
    ).source
    binding = Puppeteer::FrameManager::ExposedFunctionBinding.new(name, source)
    @exposed_function_bindings[name] = binding
    script, = Puppeteer::AsyncUtils.await_promise_all(
      Async { @frame_manager.evaluate_on_new_document(source) },
      Async { @frame_manager.add_exposed_function_binding(binding) },
    )
    @page_binding_ids[name] = script['identifier']

    nil
  end

  # @rbs name: String -- Binding name
  # @rbs return: void -- No return value
  def remove_exposed_function(name)
    identifier = @page_binding_ids[name]
    unless identifier
      raise ArgumentError.new("Function with name \"#{name}\" does not exist")
    end

    @page_binding_ids.delete(name)
    @page_bindings.delete(name)
    binding = @exposed_function_bindings.delete(name)

    Puppeteer::AsyncUtils.await_promise_all(
      Async { @frame_manager.remove_script_to_evaluate_on_new_document(identifier) },
      Async { @frame_manager.remove_exposed_function_binding(binding) },
    )
    nil
  end

  # @rbs username: String? -- HTTP basic auth username
  # @rbs password: String? -- HTTP basic auth password
  # @rbs return: void -- No return value
  def authenticate(username: nil, password: nil)
    @frame_manager.network_manager.authenticate(username: username, password: password)
  end

  # @rbs headers: Hash[String, String] -- Extra HTTP headers
  # @rbs return: void -- No return value
  def extra_http_headers=(headers)
    @frame_manager.network_manager.extra_http_headers = headers
  end

  # @rbs user_agent: String -- User agent string
  # @rbs user_agent_metadata: Hash[String, untyped]? -- User agent metadata
  # @rbs return: void -- No return value
  def set_user_agent(user_agent, user_agent_metadata = nil)
    @frame_manager.network_manager.set_user_agent(user_agent, user_agent_metadata)
  end
  alias_method :user_agent=, :set_user_agent

  # @rbs return: Puppeteer::Page::Metrics -- Page metrics
  def metrics
    response = @client.send_message('Performance.getMetrics')
    Metrics.new(response['metrics'])
  end

  # @rbs path: String -- Output path for the heap snapshot
  # @rbs return: void -- No return value
  def capture_heap_snapshot(path:)
    @client.send_message('HeapProfiler.enable')
    begin
      @client.send_message('HeapProfiler.collectGarbage')
      file = Puppeteer::FileSystem.open_for_writing(path, mode: 'w')
      begin
        listener_id = @client.add_event_listener('HeapProfiler.addHeapSnapshotChunk') do |event|
          file.write(event['chunk'])
        end

        begin
          @client.send_message('HeapProfiler.takeHeapSnapshot', reportProgress: false)
        ensure
          @client.remove_event_listener(listener_id)
        end
      ensure
        file.close
      end
    ensure
      @client.send_message('HeapProfiler.disable')
    end
  end

  class PageError < Puppeteer::Error ; end

  # Carries a failed resolve delivery's CDP exceptionDetails into the shared
  # reject path. Upstream Binding.run rethrows the evaluation error value
  # itself (Error or primitive via createEvaluationError); Ruby cannot throw
  # JS primitives, so the raw details are carried instead and the primitive
  # vs Error distinction is re-applied in deliver_binding_reject.
  class BindingDeliveryError < Puppeteer::ExecutionContext::EvaluationError
    def initialize(exception_details)
      @exception_details = exception_details
      super("Evaluation failed: #{exception_details}")
    end

    attr_reader :exception_details
  end

  private def handle_exception(exception_details, remote = nil)
    unless remote
      context = @frame_manager.find_execution_context(exception_details['executionContextId'], @client)
      remote = Puppeteer::RemoteException.new(exception_details, context)
    end
    begin
      emit_event(PageEmittedEvents::Exception, remote)
    ensure
      remote.handle&.dispose_symbol
    end
    exception = exception_details['exception']
    if exception
      is_error_object = exception['type'] == 'object' && exception['subtype'] == 'error'
      if !is_error_object && !exception.key?('objectId')
        emit_event(PageEmittedEvents::PageError, Puppeteer::RemoteObject.new(exception).value)
        return
      end
    end

    message = Puppeteer::ExceptionDetails.new(exception_details).message
    err = PageError.new(message)
    #   err.stack = ''; // Don't report clientside error with a node stack attached
    emit_event(PageEmittedEvents::PageError, err)
  end

  private def handle_console_api(event)
    if event['executionContextId'] == 0
      # DevTools protocol stores the last 1000 console messages. These
      # messages are always reported even for removed execution contexts. In
      # this case, they are marked with executionContextId = 0 and are
      # reported upon enabling Runtime agent.
      #
      # Ignore these messages since:
      # - there's no execution context we can use to operate with message
      #   arguments
      # - these messages are reported before Puppeteer clients can subscribe
      #   to the 'console'
      #   page event.
      #
      # @see https://github.com/puppeteer/puppeteer/issues/3865
      return
    end

    context = @frame_manager.execution_context_by_id(event['executionContextId'], @client)
    values = event['args'].map do |arg|
      remote_object = Puppeteer::RemoteObject.new(arg)
      Puppeteer::JSHandle.create(context: context, remote_object: remote_object)
    end
    add_console_message(event['type'], values, event['stackTrace'], frame: context.world.frame)
  end

  # @rbs event: Hash[String, untyped] -- Binding called payload
  # @rbs client: Puppeteer::CDPSession -- Session that emitted the binding call
  # @rbs return: void -- No return value
  def handle_binding_called(event, client = @client)
    execution_context_id = event['executionContextId']
    payload =
      begin
        JSON.parse(event['payload'])
      rescue
        # The binding was either called by something in the page or it was
        # called before our wrapper was initialized.
        return
      end
    name = payload['name']
    seq = payload['seq']
    args = payload['args']

    if payload['type'] != 'exposedFun' || !@page_bindings[name]
      return
    end

    binding_fn = @page_bindings[name]

    # Mirrors upstream Binding.run: callback execution and resolve-delivery
    # failures (serialization, protocol, or page-side exceptionDetails) both
    # flow into a single reject-delivery attempt. Only a failure of that
    # reject delivery is logged.
    Async do
      result = binding_fn.call(*args)
      deliver_binding_resolve(client, execution_context_id, name, seq, result)
    rescue => error
      begin
        deliver_binding_reject(client, execution_context_id, name, seq, error)
      rescue => reject_error
        log_error(reject_error)
      end
    end
  end

  private def deliver_binding_resolve(client, execution_context_id, name, seq, result)
    deliver_result = <<~JAVASCRIPT
    function (name, seq, result) {
      window[name].callbacks.get(seq).resolve(result);
      window[name].callbacks.delete(seq);
    }
    JAVASCRIPT

    expression = JavaScriptFunction.new(deliver_result, [name, seq, result]).source
    response = client.async_send_message('Runtime.evaluate', expression: expression, contextId: execution_context_id).wait
    if (exception_details = response['exceptionDetails'])
      raise BindingDeliveryError.new(exception_details)
    end
  end

  private def deliver_binding_reject(client, execution_context_id, name, seq, error)
    if error.is_a?(BindingDeliveryError)
      exception_details = error.exception_details
      exception = exception_details['exception']
      if exception.nil?
        deliver_binding_reject_with_error(client, execution_context_id, name, seq, exception_details['text'].to_s, nil)
      elsif binding_primitive_exception?(exception)
        deliver_binding_reject_with_primitive(client, execution_context_id, name, seq, exception)
      else
        message, stack = binding_error_message_and_stack(exception_details)
        deliver_binding_reject_with_error(client, execution_context_id, name, seq, message, stack)
      end
    else
      deliver_binding_reject_with_error(client, execution_context_id, name, seq, error.message, binding_ruby_stack_for(error))
    end
  end

  private def deliver_binding_reject_with_error(client, execution_context_id, name, seq, message, stack)
    deliver_error = <<~JAVASCRIPT
    function (name, seq, message, stack) {
      const error = new Error(message);
      error.stack = stack;
      window[name].callbacks.get(seq).reject(error);
      window[name].callbacks.delete(seq);
    }
    JAVASCRIPT
    expression = JavaScriptFunction.new(deliver_error, [name, seq, message, stack]).source
    response = client.async_send_message('Runtime.evaluate', expression: expression, contextId: execution_context_id).wait
    if (exception_details = response['exceptionDetails'])
      raise Puppeteer::ExecutionContext::EvaluationError.new("Evaluation failed: #{exception_details}")
    end
  end

  # Delivers a primitive rejection (undefined, null, NaN, Infinity, -0,
  # BigInt, string, ...) thrown by the resolve delivery. The CDP RemoteObject
  # is forwarded as a Runtime.callFunctionOn argument descriptor without
  # rounding through Ruby/JSON, which cannot distinguish null from undefined
  # or BigInt from Number. Mirrors upstream Binding.run passing the raw error
  # to context.evaluate, whose convertArgument (ExecutionContext.ts) maps
  # values to the same descriptor shapes.
  private def deliver_binding_reject_with_primitive(client, execution_context_id, name, seq, exception)
    deliver_primitive = <<~JAVASCRIPT
    function (name, seq, error) {
      window[name].callbacks.get(seq).reject(error);
      window[name].callbacks.delete(seq);
    }
    JAVASCRIPT
    response = client.async_send_message('Runtime.callFunctionOn',
      functionDeclaration: deliver_primitive,
      executionContextId: execution_context_id,
      arguments: [{ value: name }, { value: seq }, binding_primitive_call_argument(exception)],
      returnByValue: true,
      awaitPromise: true,
      userGesture: true).wait
    if (exception_details = response['exceptionDetails'])
      raise Puppeteer::ExecutionContext::EvaluationError.new("Evaluation failed: #{exception_details}")
    end
  end

  private def binding_primitive_call_argument(exception)
    if exception['unserializableValue']
      { unserializableValue: exception['unserializableValue'] }
    elsif exception.key?('value')
      { value: exception['value'] }
    else
      # e.g. {"type":"undefined"} carries neither value nor
      # unserializableValue; an empty descriptor means undefined, matching
      # upstream convertArgument's {value: undefined} over the wire.
      {}
    end
  end

  # Same primitive condition as upstream createEvaluationError (cdp/utils.ts):
  # a thrown value that is not an Error object and has no objectId is
  # re-delivered as-is instead of being wrapped in an Error.
  private def binding_primitive_exception?(exception)
    is_error_object = exception['type'] == 'object' && exception['subtype'] == 'error'
    !is_error_object && exception['objectId'].nil?
  end

  # Extracts the (message, stack) pair for rebuilding a thrown Error in the
  # page. Message parsing mirrors upstream getErrorDetails (cdp/utils.ts):
  # strip call-frame lines from the description and drop the "Name: " prefix.
  # The stack reuses the description when present (it already holds the
  # page-side frames) and otherwise synthesizes V8-style frames from
  # stackTrace.callFrames, adapting createEvaluationError's stack handling.
  # Puppeteer::ExceptionDetails cannot be reused here: it returns a single
  # combined string, while this path needs message and stack separately to
  # match upstream Binding.run's new Error(message) + error.stack = stack.
  private def binding_error_message_and_stack(exception_details)
    exception = exception_details['exception'] || {}
    description = exception['description'] || ''
    lines = description.empty? ? [] : description.split("\n    at ")
    call_frames = exception_details.dig('stackTrace', 'callFrames') || []
    if lines.empty?
      message = ''
    else
      size = [call_frames.length, lines.length - 1].min
      size = 0 if size < 0
      lines = lines[0...-size] if size > 0
      name = exception['className'] || ''
      message = lines.join("\n")
      if !name.empty? && message.start_with?("#{name}: ")
        message = message[(name.length + 2)..] || ''
      end
    end
    stack =
      if !description.empty?
        description
      elsif !call_frames.empty?
        (["Error: #{message}"] + call_frames.map { |f| "    at #{f['functionName'] || '<anonymous>'} (#{f['url']}:#{f['lineNumber']}:#{f['columnNumber']})" }).join("\n")
      else
        "Error: #{message}"
      end
    [message, stack]
  end

  private def binding_ruby_stack_for(error)
    backtrace = error.backtrace
    if backtrace.nil? || backtrace.empty?
      "Error: #{error.message}"
    else
      (["Error: #{error.message}"] + backtrace.map { |frame| "    at #{frame}" }).join("\n")
    end
  end

  # Forwards errors to the custom error logger (when configured) while
  # preserving the traditional DEBUG output.
  private def log_error(error)
    @logger&.call(Puppeteer::DebugPrefixes::ERROR)&.call(error)
    debug_puts(error)
  end

  private def forward_event(name, event)
    emit_event(name, event)
    browser_context.emit_event(name, event)
    browser.emit_event(name, event)
  end

  private def add_console_message(type, args, stack_trace, frame: nil, worker: nil)
    text_tokens = args.map { |arg| console_value_from_js_handle(arg) }

    stack_trace_locations =
      if stack_trace && stack_trace['callFrames']
        stack_trace['callFrames'].map do |call_frame|
          Puppeteer::ConsoleMessage::Location.new(
            url: call_frame['url'],
            line_number: call_frame['lineNumber'],
            column_number: call_frame['columnNumber'],
            script_id: call_frame['scriptId'],
          )
        end
      else
        []
      end
    console_message = Puppeteer::ConsoleMessage.new(type, text_tokens.join(' '), args, stack_trace_locations, page: self, frame: frame, worker: worker)
    forward_event(PageEmittedEvents::Console, console_message)
  end

  private def console_value_from_js_handle(handle)
    remote_object = handle.remote_object
    return 'undefined' if remote_object.type == 'undefined'
    return 'null' if remote_object.sub_type == 'null'
    return remote_object.value unless remote_object.object_id?

    value_from_remote_object_reference(remote_object)
  end

  private def value_from_remote_object_reference(remote_object)
    description = remote_object.description.to_s
    if remote_object.sub_type == 'error' && !description.empty?
      newline_index = description.index("\n")
      return newline_index ? description[0...newline_index] : description
    end

    type = remote_object.sub_type || remote_object.type
    class_name = remote_object.class_name || remote_object.description || 'Object'
    "[#{type} #{class_name}]"
  end

  private def handle_dialog_opening(event)
    dialog_type = event['type']
    unless %w(alert confirm prompt beforeunload).include?(dialog_type)
      raise ArgumentError.new("Unknown javascript dialog type: #{dialog_type}")
    end
    dialog = Puppeteer::CdpDialog.new(@client,
              type: dialog_type,
              message: event['message'],
              default_value: event['defaultPrompt'])
    emit_event(PageEmittedEvents::Dialog, dialog)
  end

  private def set_transparent_background_color(&block)
    @client.send_message(
      'Emulation.setDefaultBackgroundColorOverride',
      color: { r: 0, g: 0, b: 0, a: 0 })
  end

  private def reset_default_background_color(&block)
    @client.send_message('Emulation.setDefaultBackgroundColorOverride')
  end

  # @rbs return: String? -- Page URL
  def url
    main_frame.url
  end

  # @rbs return: String -- Page HTML content
  def content
    main_frame.content
  end

  # @rbs html: String -- HTML content
  # @rbs timeout: Numeric? -- Navigation timeout in milliseconds
  # @rbs wait_until: String | Array[String] | nil -- Lifecycle events to wait for
  # @rbs return: void -- No return value
  def set_content(html, timeout: nil, wait_until: nil)
    main_frame.set_content(html, timeout: timeout, wait_until: wait_until)
  end

  # @rbs html: String -- HTML content
  # @rbs return: void -- No return value
  def content=(html)
    main_frame.set_content(html)
  end

  # @rbs url: String -- URL to navigate
  # @rbs referer: String? -- Referer header value
  # @rbs referer: String? -- Referer header value
  # @rbs referrer_policy: String? -- Referrer policy
  # @rbs timeout: Numeric? -- Navigation timeout in milliseconds
  # @rbs wait_until: String | Array[String] | nil -- Lifecycle events to wait for
  # @rbs return: Puppeteer::HTTPResponse? -- Navigation response
  def goto(url, referer: nil, referrer_policy: nil, timeout: nil, wait_until: nil)
    main_frame.goto(
      url,
      referer: referer,
      referrer_policy: referrer_policy,
      timeout: timeout,
      wait_until: wait_until,
    )
  end

  # @rbs timeout: Numeric? -- Navigation timeout in milliseconds
  # @rbs wait_until: String | Array[String] | nil -- Lifecycle events to wait for
  # @rbs ignore_cache: bool? -- Skip cache when reloading
  # @rbs return: Puppeteer::HTTPResponse? -- Navigation response
  def reload(timeout: nil, wait_until: nil, ignore_cache: nil)
    params = {}
    params[:ignoreCache] = ignore_cache unless ignore_cache.nil?

    wait_for_navigation(timeout: timeout, wait_until: wait_until, ignore_same_document_navigation: true) do
      if params.empty?
        @client.send_message('Page.reload')
      else
        @client.send_message('Page.reload', **params)
      end
    end
  end

  # @rbs timeout: Numeric? -- Navigation timeout in milliseconds
  # @rbs wait_until: String | Array[String] | nil -- Lifecycle events to wait for
  # @rbs ignore_same_document_navigation: bool -- Ignore same-document navigation
  # @rbs return: Puppeteer::HTTPResponse? -- Navigation response
  def wait_for_navigation(timeout: nil, wait_until: nil, ignore_same_document_navigation: false)
    main_frame.send(
      :wait_for_navigation,
      timeout: timeout,
      wait_until: wait_until,
      ignore_same_document_navigation: ignore_same_document_navigation,
    )
  end

  # @!method async_wait_for_navigation(timeout: nil, wait_until: nil)
  #
  define_async_method :async_wait_for_navigation

  private def wait_for_network_manager_event(event_name, predicate:, timeout:)
    option_timeout = timeout || @timeout_settings.timeout

    promise = Async::Promise.new

    listener_id = @frame_manager.network_manager.add_event_listener(event_name) do |event_target|
      if Puppeteer::AsyncUtils.await(predicate.call(event_target))
        promise.resolve(event_target)
      end
    end

    begin
      if option_timeout == 0
        Puppeteer::AsyncUtils.await_promise_race(promise, session_close_promise)
      else
        Puppeteer::AsyncUtils.async_timeout(option_timeout, -> {
          Puppeteer::AsyncUtils.await_promise_race(promise, session_close_promise)
        }).wait
      end
    rescue Async::TimeoutError
      raise Puppeteer::TimeoutError.new("waiting for #{event_name} failed: timeout #{option_timeout}ms exceeded")
    ensure
      @frame_manager.network_manager.remove_event_listener(listener_id)
    end
  end

  private def wait_for_frame_manager_event(*event_names, predicate:, timeout:)
    option_timeout = timeout || @timeout_settings.timeout

    promise = Async::Promise.new

    listener_ids = event_names.map do |event_name|
      @frame_manager.add_event_listener(event_name) do |event_target|
        if Puppeteer::AsyncUtils.await(predicate.call(event_target))
          promise.resolve(event_target) unless promise.resolved?
        end
      end
    end

    begin
      if option_timeout == 0
        Puppeteer::AsyncUtils.await_promise_race(promise, session_close_promise)
      else
        Puppeteer::AsyncUtils.async_timeout(option_timeout, -> {
          Puppeteer::AsyncUtils.await_promise_race(promise, session_close_promise)
        }).wait
      end
    rescue Async::TimeoutError
      raise Puppeteer::TimeoutError.new("waiting for #{event_names.join(" or ")} failed: timeout #{option_timeout}ms exceeded")
    ensure
      listener_ids.each do |listener_id|
        @frame_manager.remove_event_listener(listener_id)
      end
    end
  end

  private def session_close_promise
    @disconnect_promise ||= Async::Promise.new.tap do |future|
      @client.observe_first(CDPSessionEmittedEvents::Disconnected) do
        future.reject(Puppeteer::CDPSession::Error.new('Target Closed'))
      end
    end
  end

  # @rbs url: String? -- URL to match
  # @rbs predicate: Proc? -- Predicate to match
  # @rbs timeout: Numeric? -- Timeout in milliseconds
  # @rbs return: Puppeteer::HTTPRequest -- Matching request
  def wait_for_request(url: nil, predicate: nil, timeout: nil)
    if !url && !predicate
      raise ArgumentError.new('url or predicate must be specified')
    end
    if predicate && !predicate.is_a?(Proc)
      raise ArgumentError.new('predicate must be a proc.')
    end
    request_predicate =
      if url
        -> (request) { request.url == url }
      else
        predicate
      end

    wait_for_network_manager_event(NetworkManagerEmittedEvents::Request,
      predicate: request_predicate,
      timeout: timeout,
    )
  end

  # @!method async_wait_for_request(url: nil, predicate: nil, timeout: nil)
  #
  # Waits until request URL matches or request matches the given predicate.
  #
  # Waits until request URL matches
  #  wait_for_request(url: 'https://example.com/awesome')
  #
  # Waits until request matches the given predicate
  #  wait_for_request(predicate: -> (req){ req.url.start_with?('https://example.com/search') })
  #
  define_async_method :async_wait_for_request

  # @rbs url: String? -- URL to match
  # @rbs predicate: Proc? -- Predicate to match
  # @rbs timeout: Numeric? -- Timeout in milliseconds
  # @rbs return: Puppeteer::HTTPResponse -- Matching response
  def wait_for_response(url: nil, predicate: nil, timeout: nil)
    if !url && !predicate
      raise ArgumentError.new('url or predicate must be specified')
    end
    if predicate && !predicate.is_a?(Proc)
      raise ArgumentError.new('predicate must be a proc.')
    end
    response_predicate =
      if url
        -> (response) { response.url == url }
      else
        predicate
      end

    wait_for_network_manager_event(NetworkManagerEmittedEvents::Response,
      predicate: response_predicate,
      timeout: timeout,
    )
  end

  # @!method async_wait_for_response(url: nil, predicate: nil, timeout: nil)
  #
  define_async_method :async_wait_for_response

  # @rbs idle_time: Numeric -- Idle time to wait for in milliseconds
  # @rbs timeout: Numeric? -- Timeout in milliseconds
  # @rbs concurrency: Integer -- Allowed number of concurrent requests
  # @rbs return: void -- No return value
  def wait_for_network_idle(idle_time: 500, timeout: nil, concurrency: 0)
    option_timeout = timeout || @timeout_settings.timeout

    promise = Async::Promise.new
    idle_timer = nil

    schedule_idle = lambda do
      return if @inflight_requests.size > concurrency

      idle_timer&.stop
      idle_timer = Async do
        Puppeteer::AsyncUtils.sleep_seconds(idle_time / 1000.0)
        unless promise.resolved? || @inflight_requests.size > concurrency
          promise.resolve(nil)
        end
      end
    end

    # Use raw listener to avoid request interception queue delaying idle tracking.
    request_listener = add_event_listener('request') do
      idle_timer&.stop
      idle_timer = nil
    end
    request_finished_listener = on('requestfinished') do
      schedule_idle.call
    end
    request_failed_listener = on('requestfailed') do
      schedule_idle.call
    end

    schedule_idle.call

    begin
      if option_timeout == 0
        Puppeteer::AsyncUtils.await_promise_race(promise, session_close_promise)
      else
        Puppeteer::AsyncUtils.async_timeout(option_timeout, -> {
          Puppeteer::AsyncUtils.await_promise_race(promise, session_close_promise)
        }).wait
      end
    rescue Async::TimeoutError
      raise Puppeteer::TimeoutError.new("waiting for network idle failed: timeout #{option_timeout}ms exceeded")
    ensure
      off(request_listener)
      off(request_finished_listener)
      off(request_failed_listener)
      idle_timer&.stop
    end
  end

  define_async_method :async_wait_for_network_idle

  # @rbs url: String? -- URL to match
  # @rbs predicate: Proc? -- Predicate to match
  # @rbs timeout: Numeric? -- Timeout in milliseconds
  # @rbs return: Puppeteer::Frame -- Matching frame
  def wait_for_frame(url: nil, predicate: nil, timeout: nil)
    if !url && !predicate
      raise ArgumentError.new('url or predicate must be specified')
    end
    if predicate && !predicate.is_a?(Proc)
      raise ArgumentError.new('predicate must be a proc.')
    end
    frame_predicate =
      if url
        -> (frame) { frame.url == url }
      else
        predicate
      end

    frames.each do |frame|
      return frame if frame_predicate.call(frame)
    end

    wait_for_frame_manager_event(
      FrameManagerEmittedEvents::FrameAttached,
      FrameManagerEmittedEvents::FrameNavigated,
      predicate: frame_predicate,
      timeout: timeout,
    )
  end

  # @!method async_wait_for_frame(url: nil, predicate: nil, timeout: nil)
  #
  define_async_method :async_wait_for_frame

  # @rbs timeout: Numeric? -- Navigation timeout in milliseconds
  # @rbs wait_until: String | Array[String] | nil -- Lifecycle events to wait for
  # @rbs return: Puppeteer::HTTPResponse? -- Navigation response
  def go_back(timeout: nil, wait_until: nil)
    go(-1, timeout: timeout, wait_until: wait_until)
  end

  # @rbs timeout: Numeric? -- Navigation timeout in milliseconds
  # @rbs wait_until: String | Array[String] | nil -- Lifecycle events to wait for
  # @rbs return: Puppeteer::HTTPResponse? -- Navigation response
  def go_forward(timeout: nil, wait_until: nil)
    go(+1, timeout: timeout, wait_until: wait_until)
  end

  private def go(delta, timeout: nil, wait_until: nil)
    history = @client.send_message('Page.getNavigationHistory')
    entries = history['entries']
    index = history['currentIndex'] + delta
    if index < 0 || index >= entries.length
      raise Puppeteer::Error.new('History entry to navigate to not found.')
    end
    entry = entries[index]
    wait_for_navigation(timeout: timeout, wait_until: wait_until) do
      @client.send_message('Page.navigateToHistoryEntry', entryId: entry['id'])
    end
  end

  # Brings page to front (activates tab).
  # @rbs return: void -- No return value
  def bring_to_front
    @client.send_message('Page.bringToFront')
  end

  # @rbs device: Puppeteer::Device -- Device descriptor
  # @rbs return: void -- No return value
  def emulate(device)
    self.viewport = device.viewport
    self.user_agent = device.user_agent
  end

  # @rbs enabled: bool -- Enable JavaScript
  # @rbs return: void -- No return value
  def javascript_enabled=(enabled)
    return if @javascript_enabled == enabled
    @javascript_enabled = enabled
    @client.send_message('Emulation.setScriptExecutionDisabled', value: !enabled)
  end

  # @rbs enabled: bool -- Enable bypassing CSP
  # @rbs return: void -- No return value
  def bypass_csp=(enabled)
    @client.send_message('Page.setBypassCSP', enabled: enabled)
  end

  # @rbs media_type: (String | Symbol)? -- Media type override
  # @rbs return: void -- No return value
  def emulate_media_type(media_type)
    media_type_str = media_type.to_s
    unless ['screen', 'print', ''].include?(media_type_str)
      raise ArgumentError.new("Unsupported media type: #{media_type}")
    end
    @client.send_message('Emulation.setEmulatedMedia', media: media_type_str, features: @media_features || [])
    @media_type = media_type_str
  end

  # @rbs factor: Numeric? -- CPU throttling rate
  # @rbs return: void -- No return value
  def emulate_cpu_throttling(factor)
    if factor.nil? || factor >= 1
      @client.send_message('Emulation.setCPUThrottlingRate', rate: factor || 1)
    else
      raise ArgumentError.new('Throttling rate should be greater or equal to 1')
    end
  end

  # @rbs features: Array[Hash[Symbol, untyped]]? -- Media feature overrides
  # @rbs return: void -- No return value
  def emulate_media_features(features)
    supported = %w[prefers-color-scheme prefers-reduced-motion prefers-contrast prefers-reduced-transparency color-gamut forced-colors]
    features&.each do |feature|
      name = feature[:name] || feature['name']
      raise ArgumentError.new("Unsupported media feature: #{name}") unless supported.include?(name)
    end
    @client.send_message('Emulation.setEmulatedMedia', media: @media_type || '', features: features || [])
    @media_features = features&.map(&:dup)
  end

  # @rbs timezone_id: String? -- Timezone ID
  # @rbs return: void -- No return value
  def emulate_timezone(timezone_id)
    @client.send_message('Emulation.setTimezoneOverride', timezoneId: timezone_id || '')
  rescue => err
    if err.message.include?('Invalid timezone')
      raise ArgumentError.new("Invalid timezone ID: #{timezone_id}")
    else
      raise err
    end
  end

  # @rbs locale: String? -- Locale to emulate, or nil to disable emulation
  # @rbs return: void -- No return value
  def emulate_locale(locale = nil)
    @emulation_manager.emulate_locale(locale)
    @frame_manager.network_manager.set_accept_language(locale)
  end

  VISION_DEFICIENCY_TYPES = %w[
    none
    achromatopsia
    blurredVision
    deuteranopia
    protanopia
    tritanopia
  ].freeze

  # @rbs vision_deficiency_type: String? -- Vision deficiency type
  # @rbs return: void -- No return value
  def emulate_vision_deficiency(vision_deficiency_type)
    value = vision_deficiency_type || 'none'
    unless VISION_DEFICIENCY_TYPES.include?(value)
      raise ArgumentError.new("Unsupported vision deficiency: #{vision_deficiency_type}")
    end
    @client.send_message('Emulation.setEmulatedVisionDeficiency', type: value)
  end

  # @rbs is_user_active: bool? -- User activity override
  # @rbs is_screen_unlocked: bool? -- Screen unlocked override
  # @rbs return: void -- No return value
  def emulate_idle_state(is_user_active: nil, is_screen_unlocked: nil)
    overrides = {
      isUserActive: is_user_active,
      isScreenUnlocked: is_screen_unlocked,
    }.compact

    if overrides.empty?
      @client.send_message('Emulation.clearIdleOverride')
    else
      @client.send_message('Emulation.setIdleOverride', overrides)
    end
  end

  # @rbs viewport: Puppeteer::Viewport? -- Viewport settings
  # @rbs return: void -- No return value
  def viewport=(viewport)
    needs_reload = @emulation_manager.emulate_viewport(viewport)
    @viewport = viewport&.dup
    reload if needs_reload
  end

  def viewport
    @viewport&.dup
  end

  # Resizes the browser window of this page so that the content area
  # (excluding browser UI) has the specified width and height.
  #
  # @rbs content_width: Numeric -- Content area width
  # @rbs content_height: Numeric -- Content area height
  # @rbs return: void -- No return value
  def resize(content_width:, content_height:)
    window_id = self.window_id
    @client.send_message('Browser.setContentsSize',
      windowId: window_id.to_i,
      width: content_width,
      height: content_height,
    )
    nil
  end

  # @rbs return: String -- Page window id
  def window_id
    @client.send_message('Browser.getWindowForTarget')['windowId'].to_s
  end

  # Captures a screencast of this page using FFmpeg.
  #
  # Deprecated: Use #record instead.
  #
  # @rbs path: String? -- Output file path
  # @rbs overwrite: bool -- Overwrite an existing output file
  # @rbs format: String? -- webm, gif, or mp4
  # @rbs crop: Hash[Symbol, Numeric]? -- Viewport crop rectangle
  # @rbs scale: Numeric? -- Output scale
  # @rbs speed: Numeric? -- Playback speed
  # @rbs fps: Numeric? -- Output frame rate
  # @rbs loop: Numeric? -- GIF loop count
  # @rbs delay: Numeric? -- GIF loop delay
  # @rbs quality: Numeric? -- VP9 CRF value
  # @rbs colors: Numeric? -- GIF palette size
  # @rbs ffmpeg_path: String? -- FFmpeg executable path
  # @rbs return: Puppeteer::ScreenRecorder -- Active recorder
  def screencast(
    path: nil,
    overwrite: true,
    format: nil,
    crop: nil,
    scale: nil,
    speed: nil,
    fps: nil,
    loop: nil,
    delay: nil,
    quality: nil,
    colors: nil,
    ffmpeg_path: nil
  )
    raise ArgumentError.new('`speed` must be greater than 0.') if speed && speed <= 0
    raise ArgumentError.new('`scale` must be greater than 0.') if scale && scale <= 0
    width, height, device_pixel_ratio = native_pixel_dimensions
    normalized_crop = normalize_screencast_crop(crop, width, height, device_pixel_ratio)
    output = open_recording_output(path, overwrite: overwrite) if path
    options = {
      output: output,
      format: format,
      crop: normalized_crop,
      scale: scale,
      speed: speed,
      fps: fps,
      loop: loop,
      delay: delay,
      quality: quality,
      colors: colors,
      ffmpeg_path: ffmpeg_path,
    }.compact
    begin
      recorder = Puppeteer::ScreenRecorder.new(self, width, height, options)
    rescue
      output&.close unless output&.closed?
      raise
    end
    begin
      _start_screencast
    rescue
      recorder.stop
      raise
    end
    recorder
  end

  # Opens a recording destination, creating parent directories. With
  # overwrite: false the file is created exclusively so an existing
  # destination raises Errno::EEXIST instead of being truncated.
  private def open_recording_output(path, overwrite:)
    # Upstream creates the output directory recursively unless overwrite is
    # disabled.
    directory = File.dirname(File.expand_path(path))
    if overwrite
      FileUtils.mkdir_p(directory)
    elsif !Dir.exist?(directory)
      Dir.mkdir(directory)
    end
    if overwrite
      Puppeteer::FileSystem.open_for_writing(path, mode: 'wb')
    else
      Puppeteer::FileSystem.open_exclusive(path)
    end
  end

  # Records this page using the CDP Page.startScreenRecording API (Chrome
  # 153+). Outputs MP4 video stream.
  #
  # @rbs path: String? -- File path to save the recording to
  # @rbs overwrite: bool -- Overwrite an existing output file
  # @rbs audio: bool? -- Whether to record audio
  # @rbs max_width: Numeric? -- Maximum frame width in pixels
  # @rbs max_height: Numeric? -- Maximum frame height in pixels
  # @rbs frame_rate: Numeric? -- Maximum frame rate in frames per second
  # @rbs fps: Numeric? -- Frame rate alias for frame_rate
  # @rbs browser_window: bool -- Capture the whole browser window
  # @rbs return: Puppeteer::ScreenRecording -- Active recording
  def record(
    browser_window: false,
    path: nil,
    overwrite: true,
    audio: nil,
    max_width: nil,
    max_height: nil,
    frame_rate: nil,
    fps: nil
  )
    # Upstream validates options before any directory or file operations so
    # that invalid options never truncate an existing output file.
    raise ArgumentError.new('`max_width` must be greater than 0.') if !max_width.nil? && max_width <= 0
    raise ArgumentError.new('`max_height` must be greater than 0.') if !max_height.nil? && max_height <= 0
    raise ArgumentError.new('`frame_rate` must be greater than 0.') if !frame_rate.nil? && frame_rate <= 0
    raise ArgumentError.new('`fps` must be greater than 0.') if !fps.nil? && fps <= 0

    output = open_recording_output(path, overwrite: overwrite) if path
    options = {
      audio: audio,
      browser_window: browser_window,
      max_width: max_width,
      max_height: max_height,
      frame_rate: frame_rate,
      fps: fps,
    }.compact
    begin
      recording = Puppeteer::ScreenRecording.new(self, options)
    rescue
      output&.close unless output&.closed?
      raise
    end
    begin
      recording.start
    rescue
      output&.close unless output&.closed?
      begin
        recording.stop
      rescue StandardError
        # Ignore stop errors while handling the start failure.
      end
      raise
    end
    recording.pipe(output) if output
    recording
  end

  # @rbs return: void -- Start a shared CDP screencast session
  def _start_screencast
    start_promise, first_session = @screencast_mutex.synchronize do
      @screencast_session_count += 1
      next [@screencast_start_promise, false] if @screencast_start_promise

      @screencast_start_promise = Async::Promise.new
      [@screencast_start_promise, true]
    end
    if first_session
      first_frame = Async::Promise.new
      client = main_frame.client
      listener_id = client.once('Page.screencastFrame') do
        first_frame.resolve(nil) unless first_frame.resolved?
      end
      begin
        client.send_message('Page.startScreencast', format: 'png')
        first_frame.wait
        start_promise.resolve(nil)
      rescue => error
        start_promise.reject(error) unless start_promise.resolved?
      ensure
        client.remove_event_listener(listener_id) if listener_id
      end
    end
    start_promise.wait
  end

  # @rbs return: void -- Stop a shared CDP screencast session
  def _stop_screencast
    should_stop = @screencast_mutex.synchronize do
      @screencast_session_count -= 1 if @screencast_session_count.positive?
      next false unless @screencast_start_promise

      @screencast_start_promise = nil
      @screencast_session_count.zero?
    end
    main_frame.client.send_message('Page.stopScreencast') if should_stop
  end

  private def native_pixel_dimensions
    original_viewport = @viewport
    if original_viewport && original_viewport.device_scale_factor != 0
      self.viewport = original_viewport.merge(device_scale_factor: 0)
    end
    main_frame.puppeteer_world.evaluate(<<~JAVASCRIPT)
      () => [
        Math.round(window.visualViewport.width * window.devicePixelRatio),
        Math.round(window.visualViewport.height * window.devicePixelRatio),
        window.devicePixelRatio,
      ]
    JAVASCRIPT
  ensure
    self.viewport = original_viewport if original_viewport && @viewport != original_viewport
  end

  private def normalize_screencast_crop(crop, width, height, device_pixel_ratio)
    return nil unless crop

    value = ->(name) do
      crop.respond_to?(name) ? crop.public_send(name) : crop[name] || crop[name.to_s]
    end
    x = value.call(:x).floor
    y = value.call(:y).floor
    crop_width = value.call(:width).ceil
    crop_height = value.call(:height).ceil
    if x.negative? || y.negative?
      raise ArgumentError.new('`crop.x` and `crop.y` must be greater than or equal to 0.')
    end
    if crop_width <= 0 || crop_height <= 0
      raise ArgumentError.new(
        '`crop.height` and `crop.width` must be greater than or equal to 0.',
      )
    end
    viewport_width = width / device_pixel_ratio
    viewport_height = height / device_pixel_ratio
    if x + crop_width > viewport_width
      raise ArgumentError.new("`crop.width` cannot be larger than the viewport width (#{viewport_width}).")
    end
    if y + crop_height > viewport_height
      raise ArgumentError.new("`crop.height` cannot be larger than the viewport height (#{viewport_height}).")
    end
    {
      x: x * device_pixel_ratio,
      y: y * device_pixel_ratio,
      width: crop_width * device_pixel_ratio,
      height: crop_height * device_pixel_ratio,
    }
  end

  # @rbs page_function: String -- page_function parameter
  # @rbs args: Array[untyped] -- args parameter
  # @rbs return: untyped -- Result
  def evaluate(page_function, *args)
    main_frame.evaluate(page_function, *args)
  end

  define_async_method :async_evaluate

  class JavaScriptFunction
    # @rbs expression: String -- Function expression
    # @rbs args: Array[untyped] -- Arguments for evaluation
    # @rbs return: void -- No return value
    def initialize(expression, args)
      @expression = expression
      @args = args
    end

    # @rbs return: String -- Generated source
    def source
      "(#{@expression})(#{arguments})"
    end

    private def arguments
      @args.map do |arg|
        if arg.is_a?(Float) && !arg.finite?
          arg.to_s
        else
          JSON.dump(arg)
        end
      end.join(', ')
    end
  end

  class JavaScriptExpression
    # @rbs expression: String -- Expression to evaluate
    # @rbs return: void -- No return value
    def initialize(expression)
      @expression = expression
    end

    # @rbs return: String -- Generated source
    def source
      @expression
    end
  end

  # @rbs page_function: String -- page_function parameter
  # @rbs args: Array[untyped] -- args parameter
  # @rbs return: Hash[String, untyped] -- CDP response
  def evaluate_on_new_document(page_function, *args)
    source =
      if ['=>', 'async', 'function'].any? { |keyword| page_function.include?(keyword) }
        JavaScriptFunction.new(page_function, args).source
      else
        JavaScriptExpression.new(page_function).source
      end

    @frame_manager.evaluate_on_new_document(source)
  end

  # @rbs identifier: String -- Script identifier to remove
  # @rbs return: void
  def remove_script_to_evaluate_on_new_document(identifier)
    @frame_manager.remove_script_to_evaluate_on_new_document(identifier)
  end

  # @rbs enabled: bool -- Enable cache usage
  def cache_enabled=(enabled)
    @frame_manager.network_manager.cache_enabled = enabled
  end

  # @rbs return: String -- Page title
  def title
    main_frame.title
  end

  # @rbs type: String? -- Image format
  # @rbs path: String? -- File path to save
  # @rbs full_page: bool? -- Capture full page
  # @rbs clip: Hash[Symbol, Numeric]? -- Clip rectangle
  # @rbs quality: Integer? -- JPEG quality
  # @rbs omit_background: bool? -- Omit background for PNG
  # @rbs encoding: String? -- Encoding (base64 or binary)
  # @rbs capture_beyond_viewport: bool? -- Capture beyond viewport
  # @rbs from_surface: bool? -- Capture from surface
  # @rbs return: String -- Screenshot data
  def screenshot(type: nil,
                 path: nil,
                 full_page: nil,
                 clip: nil,
                 quality: nil,
                 omit_background: nil,
                 encoding: nil,
                 capture_beyond_viewport: nil,
                 from_surface: nil)
    options = {
      type: type,
      path: path,
      full_page: full_page,
      clip: clip,
      quality:  quality,
      omit_background: omit_background,
      encoding: encoding,
      capture_beyond_viewport: capture_beyond_viewport,
      from_surface: from_surface,
    }.compact
    screenshot_options = ScreenshotOptions.new(options)

    guard = browser_context.start_screenshot
    screenshot_task(screenshot_options.type, screenshot_options)
  ensure
    guard&.release
  end

  private def screenshot_task(format, screenshot_options)
    @client.send_message('Target.activateTarget', targetId: @target.target_id)

    clip = if_present(screenshot_options.clip) do |rect|
      x = rect[:x].round
      y = rect[:y].round
      scale = rect[:scale] || 1
      { x: x, y: y, width: rect[:width] + rect[:x] - x, height: rect[:height] + rect[:y] - y, scale: scale }
    end

    if screenshot_options.full_page?
      metrics = @client.send_message('Page.getLayoutMetrics')
      width = metrics['contentSize']['width'].ceil
      height = metrics['contentSize']['height'].ceil

      # Overwrite clip for full page at all times.
      clip = { x: 0, y: 0, width: width, height: height, scale: 1 }

      unless screenshot_options.capture_beyond_viewport?
        screen_orientation =
          if @viewport&.landscape?
            { angle: 90, type: 'landscapePrimary' }
          else
            { angle: 0, type: 'portraitPrimary' }
          end
        @client.send_message('Emulation.setDeviceMetricsOverride',
          mobile: @viewport&.mobile? || false,
          width: width,
          height: height,
          deviceScaleFactor: @viewport&.device_scale_factor || 1,
          screenOrientation: screen_orientation)
      end
    elsif !clip
      screenshot_options.unset_capture_beyond_viewport!
    end

    should_set_default_background = screenshot_options.omit_background? && format == 'png'
    set_transparent_background_color if should_set_default_background
    screenshot_params = {
      format: format,
      quality: screenshot_options.quality,
      clip: clip,
      captureBeyondViewport: screenshot_options.capture_beyond_viewport?,
      fromSurface: screenshot_options.from_surface,
    }.compact
    begin
      result = @client.send_message('Page.captureScreenshot', screenshot_params)
    ensure
      if should_set_default_background
        begin
          reset_default_background_color
        rescue => error
          # Reset failures must not mask the screenshot result.
          log_error(error)
        end
      end
    end

    if screenshot_options.full_page? && @viewport
      self.viewport = @viewport
    end

    buffer =
      if screenshot_options.encoding == 'base64'
        result['data']
      else
        Base64.decode64(result['data'])
      end

    if screenshot_options.path
      Puppeteer::FileSystem.write_file(screenshot_options.path, buffer)
    end

    buffer
  end

  class PrintToPdfIsNotImplementedError < Puppeteer::Error
    # @rbs return: void -- No return value
    def initialize
      super('pdf() is only available in headless mode. See https://github.com/puppeteer/puppeteer/issues/1829')
    end
  end

  # @rbs options: Hash[Symbol, untyped] -- PDF options
  # @rbs return: Enumerable[String] -- PDF data chunks
  def create_pdf_stream(options = {})
    timeout_helper = Puppeteer::TimeoutHelper.new('Page.printToPDF',
                      timeout_ms: options[:timeout],
                      default_timeout_ms: 30000)
    pdf_options = PDFOptions.new(options)
    omit_background = options[:omit_background]
    set_transparent_background_color if omit_background
    result =
      begin
        timeout_helper.with_timeout do
          @client.send_message('Page.printToPDF', pdf_options.page_print_args)
        end
      ensure
        reset_default_background_color if omit_background
      end

    Puppeteer::ProtocolStreamReader.new(
      client: @client,
      handle: result['stream'],
    ).read_as_chunks
  end

  # @rbs options: Hash[Symbol, untyped] -- PDF options
  # @rbs return: String -- PDF data
  def pdf(options = {})
    chunks = create_pdf_stream(options)

    StringIO.open do |stringio|
      if options[:path]
        file = Puppeteer::FileSystem.open_for_writing(options[:path], mode: 'wb')
        begin
          chunks.each do |chunk|
            file.write(chunk)
            stringio.write(chunk)
          end
        ensure
          file.close
        end
      else
        chunks.each do |chunk|
          stringio.write(chunk)
        end
      end

      stringio.string
    end
  rescue => err
    if err.message.include?('PrintToPDF is not implemented')
      raise PrintToPdfIsNotImplementedError.new
    else
      raise
    end
  ensure
    chunks&.close
  end

  # @rbs run_before_unload: bool -- Whether to run beforeunload handlers
  # @rbs return: void -- No return value
  def close(run_before_unload: false)
    guard = browser_context.wait_for_screenshot_operations
    begin
      unless @client.connection
        raise 'Protocol error: Connection closed. Most likely the page has been closed.'
      end

      if run_before_unload
        @client.send_message('Page.close')
      else
        @client.connection.send_message('Target.closeTarget', targetId: @target.target_id)
        @tab_target.is_closed_promise.wait
      end
    rescue Puppeteer::Connection::ProtocolError => err
      raise unless err.message.match?(/Target closed/i)
    ensure
      guard&.release
    end
  end

  # @rbs return: bool -- Whether the page is closed
  def closed?
    @closed
  end

  attr_reader :mouse

  # @rbs selector: String -- CSS selector
  # @rbs delay: Numeric? -- Delay between down and up (ms)
  # @rbs button: String? -- Mouse button
  # @rbs count: Integer? -- Number of clicks to perform
  # @rbs return: void -- No return value
  # @rbs offset: Hash[Symbol, Numeric]? -- Click offset
  # @rbs check_coverage: bool -- Check for an obscured click point
  def click(selector, delay: nil, button: nil, count: nil, offset: nil, check_coverage: true)
    main_frame.click(selector, delay: delay, button: button, count: count, offset: offset, check_coverage: check_coverage)
  end

  define_async_method :async_click

  # @rbs selector: String -- CSS selector
  # @rbs return: void -- No return value
  def focus(selector)
    main_frame.focus(selector)
  end

  define_async_method :async_focus

  # @rbs selector: String -- CSS selector
  # @rbs return: void -- No return value
  def hover(selector)
    main_frame.hover(selector)
  end

  # @rbs selector: String -- CSS selector
  # @rbs values: Array[String] -- Option values to select
  # @rbs return: Array[String] -- Selected values
  def select(selector, *values)
    main_frame.select(selector, *values)
  end

  define_async_method :async_select

  # @rbs selector: String? -- CSS selector
  # @rbs block: Proc? -- Optional block for Object#tap usage
  # @rbs return: Puppeteer::Page | nil -- Page instance or nil
  def tap(selector: nil, &block)
    # resolves double meaning of tap.
    if selector.nil? && block
      # Original usage of Object#tap.
      #
      # browser.new_page.tap do |page|
      #   ...
      # end
      block.call(self)
      return self
    end

    # Puppeteer's Page#tap.
    main_frame.tap(selector)
    nil
  end

  define_async_method :async_tap

  # @rbs selector: String -- CSS selector
  # @rbs text: String -- Text to type
  # @rbs delay: Numeric? -- Delay between key presses (ms)
  # @rbs return: void -- No return value
  def type_text(selector, text, delay: nil)
    main_frame.type_text(selector, text, delay: delay)
  end

  define_async_method :async_type_text

  # @rbs selector: String -- CSS selector
  # @rbs visible: bool? -- Wait for element to be visible
  # @rbs hidden: bool? -- Wait for element to be hidden
  # @rbs timeout: Numeric? -- Maximum wait time in milliseconds
  # @rbs return: Puppeteer::ElementHandle? -- Matching element or nil
  def wait_for_selector(selector, visible: nil, hidden: nil, timeout: nil)
    main_frame.wait_for_selector(selector, visible: visible, hidden: hidden, timeout: timeout)
  end

  define_async_method :async_wait_for_selector

  # @rbs milliseconds: Numeric -- Time to wait in milliseconds
  # @rbs return: void -- No return value
  def wait_for_timeout(milliseconds)
    main_frame.wait_for_timeout(milliseconds)
  end

  # @rbs xpath: String -- XPath expression
  # @rbs visible: bool? -- Wait for element to be visible
  # @rbs hidden: bool? -- Wait for element to be hidden
  # @rbs timeout: Numeric? -- Maximum wait time in milliseconds
  # @rbs return: Puppeteer::ElementHandle? -- Matching element or nil
  def wait_for_xpath(xpath, visible: nil, hidden: nil, timeout: nil)
    main_frame.wait_for_xpath(xpath, visible: visible, hidden: hidden, timeout: timeout)
  end

  define_async_method :async_wait_for_xpath

  # @rbs page_function: String -- Function or expression to evaluate
  # @rbs args: Array[untyped] -- Arguments for evaluation
  # @rbs polling: String | Numeric | nil -- Polling strategy
  # @rbs timeout: Numeric? -- Maximum wait time in milliseconds
  # @rbs return: Puppeteer::JSHandle -- Handle to evaluation result
  def wait_for_function(page_function, args: [], polling: nil, timeout: nil)
    main_frame.wait_for_function(page_function, args: args, polling: polling, timeout: timeout)
  end

  define_async_method :async_wait_for_function
end
