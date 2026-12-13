# rbs_inline: enabled

require 'thread'

class Puppeteer::Browser
  include Puppeteer::DebugPrint
  include Puppeteer::EventCallbackable
  include Puppeteer::IfPresent
  using Puppeteer::DefineAsyncMethod

  # @rbs product: String? -- Browser product (chrome only)
  # @rbs connection: Puppeteer::Connection -- CDP connection
  # @rbs context_ids: Array[String] -- Browser context IDs
  # @rbs ignore_https_errors: bool -- Ignore HTTPS errors
  # @rbs default_viewport: Puppeteer::Viewport? -- Default viewport
  # @rbs network_enabled: bool -- Whether network events are enabled
  # @rbs issues_enabled: bool -- Whether issues events are enabled
  # @rbs block_list: Array[String]? -- URL block list patterns
  # @rbs allow_list: Array[String]? -- URL allow list patterns
  # @rbs process: Puppeteer::BrowserRunner::BrowserProcess? -- Browser process handle
  # @rbs close_callback: Proc -- Close callback
  # @rbs target_filter_callback: Proc? -- Target filter callback
  # @rbs is_page_target_callback: Proc? -- Page target predicate
  # @rbs return: Puppeteer::Browser -- Browser instance
  def self.create(product:,
                  connection:,
                  context_ids:,
                  ignore_https_errors:,
                  default_viewport:,
                  network_enabled: true,
                  issues_enabled: true,
                  block_list: nil,
                  allow_list: nil,
                  process:,
                  close_callback:,
                  target_filter_callback:,
                  is_page_target_callback:,
                  logger: nil)
    browser = Puppeteer::Browser.new(
      product: product,
      connection: connection,
      context_ids: context_ids,
      ignore_https_errors: ignore_https_errors,
      default_viewport: default_viewport,
      network_enabled: network_enabled,
      issues_enabled: issues_enabled,
      block_list: block_list,
      allow_list: allow_list,
      process: process,
      close_callback: close_callback,
      target_filter_callback: target_filter_callback,
      is_page_target_callback: is_page_target_callback,
      logger: logger,
    )
    browser.send(:validate_allow_list_version)
    browser.send(:attach)
    browser
  end

  # @rbs product: String? -- Browser product (chrome only)
  # @rbs connection: Puppeteer::Connection -- CDP connection
  # @rbs context_ids: Array[String] -- Browser context IDs
  # @rbs ignore_https_errors: bool -- Ignore HTTPS errors
  # @rbs default_viewport: Puppeteer::Viewport? -- Default viewport
  # @rbs network_enabled: bool -- Whether network events are enabled
  # @rbs issues_enabled: bool -- Whether issues events are enabled
  # @rbs block_list: Array[String]? -- URL block list patterns
  # @rbs allow_list: Array[String]? -- URL allow list patterns
  # @rbs process: Puppeteer::BrowserRunner::BrowserProcess? -- Browser process handle
  # @rbs close_callback: Proc -- Close callback
  # @rbs target_filter_callback: Proc? -- Target filter callback
  # @rbs is_page_target_callback: Proc? -- Page target predicate
  # @rbs return: void -- No return value
  def initialize(product:,
                 connection:,
                 context_ids:,
                 ignore_https_errors:,
                 default_viewport:,
                 network_enabled: true,
                 issues_enabled: true,
                 block_list: nil,
                 allow_list: nil,
                 process:,
                 close_callback:,
                 target_filter_callback:,
                 is_page_target_callback:,
                 logger: nil)
    @product = product ? product.to_s : 'chrome'
    @logger = logger
    if @product != 'chrome'
      raise ArgumentError.new("Unsupported product: #{@product}. Only 'chrome' is supported.")
    end
    @ignore_https_errors = ignore_https_errors
    @default_viewport = default_viewport
    @network_enabled = network_enabled
    @issues_enabled = issues_enabled
    @block_list = block_list
    @allow_list = allow_list
    @process = process
    @connection = connection
    @close_callback = close_callback
    @target_filter_callback = target_filter_callback || method(:default_target_filter_callback)
    @is_page_target_callback = is_page_target_callback || method(:default_is_page_target_callback)
    @default_context = Puppeteer::BrowserContext.new(@connection, self, nil)
    @contexts = {}

    context_ids.each do |context_id|
      @contexts[context_id] = Puppeteer::BrowserContext.new(@connection, self, context_id)
    end

    @target_manager = Puppeteer::ChromeTargetManager.new(
      connection: connection,
      target_factory: method(:create_target),
      target_filter_callback: @target_filter_callback,
      block_list: block_list,
      allow_list: allow_list,
      logger: @logger,
    )
    @has_network_restrictions =
      [block_list, allow_list].any? { |list| list && !list.empty? }
    @connection.reject_emulate_network_conditions_calls = @has_network_restrictions
    @screenshot_task_queue = Puppeteer::Page::ScreenshotTaskQueue.new
    @visualize_clicks = false
    @extensions = {}
    @extensions_generation = 0
    @extension_requests = {}
    @prefetched_ids = Set.new
    @version_promise = nil
  end

  private def default_target_filter_callback(target_info)
    true
  end

  private def validate_allow_list_version
    return unless @allow_list

    product = version_info.product
    major_version = product[/\d+/].to_i
    if major_version < 149
      raise Puppeteer::Error.new('The allow_list option requires Chrome 149 or greater.')
    end
  end

  private def default_is_page_target_callback(target_info)
    ['page', 'background_page', 'webview'].include?(target_info.type)
  end

  # @rbs clicks: bool? -- Show click indicators, nil resets the setting
  # @rbs return: void -- Update open pages and the default for new pages
  def visualize_input(clicks: nil)
    @visualize_clicks = !!clicks
    pages.each { |page| page.visualize_input(clicks: clicks) }
  end

  attr_reader :visualize_clicks, :is_page_target_callback, :logger, :screenshot_task_queue

  # @rbs event_name: (String | Symbol) -- Browser event name
  # @rbs &block: ^(untyped) -> void -- Event handler
  # @rbs return: String -- Listener ID
  def on(event_name, &block)
    unless BrowserEmittedEvents.values.include?(event_name.to_s)
      raise ArgumentError.new("Unknown event name: #{event_name}. Known events are #{BrowserEmittedEvents.values.to_a.join(", ")}")
    end

    super(event_name.to_s, &block)
  end

  # @rbs event_name: (String | Symbol) -- Browser event name
  # @rbs &block: ^(untyped) -> void -- Event handler
  # @rbs return: String -- Listener ID
  def once(event_name, &block)
    unless BrowserEmittedEvents.values.include?(event_name.to_s)
      raise ArgumentError.new("Unknown event name: #{event_name}. Known events are #{BrowserEmittedEvents.values.to_a.join(", ")}")
    end

    super(event_name.to_s, &block)
  end

  private def attach
    @connection_event_listeners ||= []
    @connection_event_listeners << @connection.add_event_listener(ConnectionEmittedEvents::Disconnected) do
      emit_event(BrowserEmittedEvents::Disconnected)
    end
    @target_manager_event_listeners ||= []
    @target_manager.add_event_listener(
      TargetManagerEmittedEvents::TargetAvailable,
      &method(:handle_attached_to_target)
    )
    @target_manager.add_event_listener(
      TargetManagerEmittedEvents::TargetGone,
      &method(:handle_detached_from_target)
    )
    @target_manager.add_event_listener(
      TargetManagerEmittedEvents::TargetChanged,
      &method(:handle_target_changed)
    )
    @target_manager.add_event_listener(
      TargetManagerEmittedEvents::TargetDiscovered,
      &method(:handle_target_discovered)
    )
    @target_manager.init
  end

  private def detach
    @connection.remove_event_listener(*@connection_event_listeners)
    @target_manager.remove_event_listener(*@target_manager_event_listeners)
  end

  # @rbs return: Puppeteer::BrowserRunner::BrowserProcess? -- Browser process handle
  def process
    @process
  end

  private def target_manager
    @target_manager
  end

  private def connection
    @connection
  end

  # @rbs return: Puppeteer::BrowserContext -- New incognito browser context
  def create_incognito_browser_context
    result = @connection.send_message('Target.createBrowserContext')
    browser_context_id = result['browserContextId']
    @contexts[browser_context_id] = Puppeteer::BrowserContext.new(@connection, self, browser_context_id)
  end

  # @rbs proxy_server: String? -- Proxy server for new context
  # @rbs proxy_bypass_list: Array[String]? -- Proxy bypass list
  # @rbs download_behavior: Hash[Symbol | String, untyped]? -- Download behavior options
  # @rbs return: Puppeteer::BrowserContext -- New browser context
  def create_browser_context(proxy_server: nil, proxy_bypass_list: nil, download_behavior: nil)
    params = {
      proxyServer: proxy_server,
      proxyBypassList: proxy_bypass_list&.join(','),
    }.compact
    result = @connection.send_message('Target.createBrowserContext', params)
    browser_context_id = result['browserContextId']
    context = Puppeteer::BrowserContext.new(@connection, self, browser_context_id)
    context.set_download_behavior(download_behavior) if download_behavior
    @contexts[browser_context_id] = context
  end

  # @rbs return: Array[Puppeteer::BrowserContext] -- All browser contexts
  def browser_contexts
    [@default_context].concat(@contexts.values)
  end

  # @rbs return: Puppeteer::BrowserContext -- Default browser context
  def default_browser_context
    @default_context
  end

  # @rbs origin: String -- Origin URL, or '*' for all origins
  # @rbs permissions: Array[Hash[Symbol | String, untyped]] -- Permission descriptors and states
  # @rbs return: void -- No return value
  def set_permission(origin, *permissions)
    @default_context.set_permission(origin, *permissions)
  end

  # @rbs context_id: String? -- Browser context ID
  # @rbs return: void -- No return value
  def dispose_context(context_id)
    return unless context_id
    @connection.send_message('Target.disposeBrowserContext', browserContextId: context_id)
    @contexts.delete(context_id)
  end

  class MissingBrowserContextError < Puppeteer::Error ; end

  # @rbs target_info: Puppeteer::Target::TargetInfo -- Target info
  # @rbs session: Puppeteer::CDPSession? -- Attached session
  # @rbs return: Puppeteer::Target -- Created target
  def create_target(target_info, session)
    browser_context_id = target_info.browser_context_id
    context =
      if browser_context_id && @contexts.has_key?(browser_context_id)
        @contexts[browser_context_id]
      else
        @default_context
      end

    unless context
      raise MissingBrowserContextError.new('Missing browser context')
    end

    Puppeteer::Target.new(
      target_info: target_info,
      session: session,
      browser_context: context,
      target_manager: @target_manager,
      session_factory: -> (auto_attach_emulated) { @connection.create_session(target_info, auto_attach_emulated: auto_attach_emulated) },
      ignore_https_errors: @ignore_https_errors,
      default_viewport: @default_viewport,
      network_enabled: @network_enabled,
      is_page_target_callback: @is_page_target_callback,
      logger: @logger,
    )
  end

  private def handle_attached_to_target(target)
    if target.exposed? && target.initialized_promise.wait
      emit_event(BrowserEmittedEvents::TargetCreated, target)
      target.browser_context.emit_event(BrowserContextEmittedEvents::TargetCreated, target)
    end
  end

  private def handle_detached_from_target(target)
    target.ignore_initialize_callback_promise
    target.closed_callback
    if target.exposed? && target.initialized_promise.wait
      emit_event(BrowserEmittedEvents::TargetDestroyed, target)
      target.browser_context.emit_event(BrowserContextEmittedEvents::TargetDestroyed, target)
    end
  end

  private def handle_target_changed(target, target_info)
    previous_url = target.url
    was_initialized = target.initialized?
    target.handle_target_info_changed(target_info)
    if was_initialized && previous_url != target.url
      emit_event(BrowserEmittedEvents::TargetChanged, target)
      target.browser_context.emit_event(BrowserContextEmittedEvents::TargetChanged, target)
    end
  end

  private def handle_target_discovered(target_info)
    emit_event('targetdiscovered', target_info)
  end

  # @rbs return: String -- WebSocket endpoint URL
  def ws_endpoint
    @connection.url
  end

  # @rbs return: Puppeteer::Page -- New page in default context
  def new_page
    @default_context.new_page
  end

  class MissingTargetError < Puppeteer::Error ; end
  class CreatePageError < Puppeteer::Error ; end

  # @rbs context_id: String? -- Browser context ID
  # @rbs return: Puppeteer::Page -- Created page
  def create_page_in_context(context_id)
    create_target_params = {
      url: 'about:blank',
      browserContextId: context_id,
    }.compact
    result = @connection.send_message('Target.createTarget', **create_target_params)
    target_id = result['targetId']
    target = wait_for_available_target(target_id)
    unless target
      raise MissingTargetError.new("Missing target for page (id = #{target_id})")
    end
    unless target.initialized_promise.wait
      raise CreatePageError.new("Failed to create target for page (id = #{target_id})")
    end
    page = target.page
    unless page
      raise CreatePageError.new("Failed to create a page for context (id = #{context_id})")
    end
    page
  end

  private def wait_for_available_target(target_id)
    target = @target_manager.available_targets[target_id]
    return target if target

    promise = Async::Promise.new
    listener_id = @target_manager.add_event_listener(TargetManagerEmittedEvents::TargetAvailable) do |available_target|
      if available_target.target_id == target_id && !promise.resolved?
        promise.resolve(available_target)
      end
    end
    target = @target_manager.available_targets[target_id]
    return target if target

    Puppeteer::AsyncUtils.async_timeout(30_000, promise).wait
  rescue Async::TimeoutError
    nil
  ensure
    @target_manager.remove_event_listener(listener_id) if listener_id
  end

  # All active targets inside the Browser. In case of multiple browser contexts, returns
  # an array with all the targets in all browser contexts.
  # @rbs return: Array[Puppeteer::Target] -- Active targets
  def targets
    @target_manager.available_targets.values.select { |target| target.exposed? && target.initialized? }
  end


  # The target associated with the browser.
  # @rbs return: Puppeteer::Target -- Browser target
  def target
    targets.find { |target| target.type == 'browser' } or raise 'Browser target is not found'
  end

  # used only in Target#opener
  private def find_target_by_id(target_id)
    @target_manager.available_targets[target_id]
  end

  # @rbs predicate: Proc -- Predicate for target matching
  # @rbs timeout: Numeric? -- Timeout in milliseconds
  # @rbs return: Puppeteer::Target -- Matching target
  def wait_for_target(predicate:, timeout: nil)
    timeout_helper = Puppeteer::TimeoutHelper.new('target', timeout_ms: timeout, default_timeout_ms: 30000)
    existing_target = targets.find { |target| predicate.call(target) }
    return existing_target if existing_target

    event_listening_ids = []
    target_promise = Async::Promise.new
    event_listening_ids << add_event_listener(BrowserEmittedEvents::TargetCreated) do |target|
      if predicate.call(target)
        target_promise.resolve(target)
      end
    end
    event_listening_ids << add_event_listener(BrowserEmittedEvents::TargetChanged) do |target|
      if predicate.call(target)
        target_promise.resolve(target)
      end
    end

    begin
      timeout_helper.with_timeout do
        target_promise.wait
      end
    ensure
      remove_event_listener(*event_listening_ids)
    end
  end

  # @!method async_wait_for_target(predicate:, timeout: nil)
  #
  define_async_method :async_wait_for_target

  # @rbs return: Array[Puppeteer::Page] -- All pages across contexts
  def pages
    browser_contexts.flat_map(&:pages)
  end

  # @rbs return: String -- Browser version string
  def version
    version_info.product
  end

  # @rbs return: String -- Browser user agent string
  def user_agent
    version_info.user_agent
  end

  # @rbs window_id: String | Integer -- Target window id
  # @rbs return: Hash[String, untyped] -- Window bounds (windowState, left, top, width, height)
  def get_window_bounds(window_id)
    @connection.send_message('Browser.getWindowBounds', windowId: window_id.to_i)['bounds']
  end

  # @rbs window_id: String | Integer -- Target window id
  # @rbs bounds: Hash[Symbol, untyped] -- Window bounds (e.g. windowState:, width:, height:, left:, top:)
  # @rbs return: void -- No return value
  def set_window_bounds(window_id, bounds)
    @connection.send_message('Browser.setWindowBounds', windowId: window_id.to_i, bounds: bounds)
    nil
  end

  private def version_info
    unless @version_promise
      @version_promise = Async::Promise.new
      begin
        @version_promise.resolve(Version.new(@connection.send_message('Browser.getVersion')))
      rescue => error
        @version_promise.reject(error)
      end
    end
    @version_promise.wait
  end

  # @rbs page_target_id: String -- Page target id
  # @rbs return: String? -- DevTools target id for page
  def _has_devtools_target(page_target_id)
    result = @connection.send_message('Target.getDevToolsTarget', targetId: page_target_id)
    result['targetId']
  end

  # @rbs page_target_id: String -- Inspected page target id
  # @rbs return: Puppeteer::Page -- DevTools page
  def _create_devtools_page(page_target_id)
    result = @connection.send_message('Target.openDevTools', targetId: page_target_id)
    _get_devtools_target_page(result['targetId'])
  end

  # @rbs devtools_target_id: String -- DevTools target id
  # @rbs return: Puppeteer::Page -- DevTools page
  def _get_devtools_target_page(devtools_target_id)
    target = wait_for_available_target(devtools_target_id)
    unless target
      raise MissingTargetError.new(
        "Missing target for DevTools page (id = #{devtools_target_id})",
      )
    end
    unless target.initialized_promise.wait
      raise CreatePageError.new(
        "Failed to create target for DevTools page (id = #{devtools_target_id})",
      )
    end
    page = target.as_page
    unless page
      raise CreatePageError.new(
        "Failed to create a DevTools Page for target (id = #{devtools_target_id})",
      )
    end
    page
  end

  # @rbs path: String -- Extension path
  # @rbs enabled_in_incognito: bool -- Enable in Incognito and OTR profiles
  # @rbs return: Puppeteer::Extension -- Installed extension
  def install_extension(path, enabled_in_incognito: false)
    existing_ids = @target_manager.discovered_target_ids
    result = @connection.send_message('Extensions.loadUnpacked', {
      path: path,
      enableInIncognito: enabled_in_incognito,
    })
    extension_id = result['id']
    @extensions_generation += 1
    @extensions.delete(extension_id)
    @target_manager.remove_extension_service_workers(extension_id, existing_ids)
    extensions.fetch(extension_id) do
      raise Puppeteer::Error.new("Extension #{extension_id} not found after installation")
    end
  end

  # @rbs extension_id: String | Puppeteer::Extension -- Extension or ID to remove
  # @rbs return: void -- No return value
  def uninstall_extension(extension_id)
    extension_id = extension_id.id if extension_id.is_a?(Puppeteer::Extension)
    @connection.send_message('Extensions.uninstall', id: extension_id)
    @extensions_generation += 1
    @prefetched_ids.delete(extension_id)
    @target_manager.remove_extension_service_workers(extension_id)
    @extensions.delete(extension_id)
  end

  # @rbs manifest_id: String -- ID from the web app manifest
  # @rbs install_url_or_bundle_url: String -- URL used to install the app or its signed bundle
  # @rbs display_mode: ("standalone" | "browser")? -- Preferred app display mode
  # @rbs return: String -- Installed manifest ID
  def install_pwa(manifest_id:, install_url_or_bundle_url:, display_mode: nil)
    ensure_pwa_api_supported!
    @connection.send_message('PWA.install', {
      manifestId: manifest_id,
      installUrlOrBundleUrl: install_url_or_bundle_url,
    })
    if display_mode
      @connection.send_message('PWA.changeAppUserSettings', {
        manifestId: manifest_id,
        displayMode: display_mode,
      })
    end
    manifest_id
  end

  # @rbs manifest_id: String -- ID from the web app manifest
  # @rbs return: void -- No return value
  def uninstall_pwa(manifest_id:)
    ensure_pwa_api_supported!
    @connection.send_message('PWA.uninstall', manifestId: manifest_id)
  end

  # @rbs manifest_id: String -- ID from the web app manifest
  # @rbs url: String? -- Optional URL within the app scope to launch
  # @rbs timeout: Numeric? -- Maximum time to wait for the page target in milliseconds
  # @rbs return: Puppeteer::Page -- Page backing the launched app window
  def launch_pwa(manifest_id:, url: nil, timeout: nil)
    ensure_pwa_api_supported!
    result = @connection.send_message('PWA.launch', {
      manifestId: manifest_id,
      url: url,
    }.compact)
    tab_target_id = result['targetId']
    launched_target = wait_for_target(
      predicate: lambda do |candidate|
        tab = @target_manager.available_targets[tab_target_id]
        tab&.type == 'tab' && tab._child_targets.include?(candidate)
      end,
      timeout: timeout,
    )
    page = launched_target.page
    unless page
      raise Puppeteer::Error.new(
        "Failed to create a page for the launched PWA (manifestId = #{manifest_id})",
      )
    end
    page
  end

  # @rbs manifest_id: String -- ID from the web app manifest
  # @rbs return: Hash[String, untyped] -- OS integration state for the app
  def get_pwa_state(manifest_id:)
    ensure_pwa_api_supported!
    result = @connection.send_message('PWA.getOsAppState', manifestId: manifest_id)
    {
      'badgeCount' => result['badgeCount'],
      'fileHandlers' => result['fileHandlers'],
    }
  end

  private def ensure_pwa_api_supported!
    return unless @has_network_restrictions

    raise Puppeteer::Error.new(
      'PWA APIs are not supported when network restrictions are configured.',
    )
  end

  # @rbs return: Hash[String, Puppeteer::Extension] -- Installed extensions
  def extensions
    generation = @extensions_generation
    pending = @extension_requests[generation]
    return pending.wait.dup if pending

    promise = @extension_requests[generation] = Async::Promise.new
    begin
      result = fetch_extensions(generation)
      promise.resolve(result)
      result.dup
    rescue => error
      promise.reject(error)
      raise
    ensure
      @extension_requests.delete(generation)
    end
  end

  # @rbs id: String -- Extension ID
  # @rbs return: Puppeteer::Extension? -- Cached extension for a realm
  def cached_extension(id)
    @extensions[id]
  end

  # @rbs id: String -- Extension ID
  # @rbs return: void -- Refresh once per unknown extension
  def prefetch_extension(id)
    return if @extensions.key?(id) || !@prefetched_ids.add?(id)
    Async do
      extensions
    rescue => error
      @logger&.call(Puppeteer::DebugPrefixes::ERROR)&.call(error)
    end
  end

  private def fetch_extensions(generation)
    response = @connection.send_message('Extensions.getExtensions')
    return extensions if generation != @extensions_generation
    extension_map = {}
    response.fetch('extensions', []).each do |payload|
      extension_id = payload['id']
      existing_extension = @extensions[extension_id]
      extension_map[extension_id] =
        if existing_extension
          existing_extension
        else
          Puppeteer::Extension.new(
            id: extension_id,
            version: payload['version'],
            name: payload['name'],
            path: payload['path'],
            enabled: payload['enabled'],
            browser: self,
          )
        end
    end
    @extensions = extension_map
  end

  # @rbs return: bool -- Whether issue events are enabled
  def issues_enabled?
    @issues_enabled
  end

  # @rbs block_list: Array[String]? -- URL patterns to block
  # @rbs allow_list: Array[String]? -- URL patterns to allow
  # @rbs return: void -- Replace restrictions on all active and future sessions
  def restrict_network(block_list: nil, allow_list: nil)
    Puppeteer::Launcher::BrowserOptions.new(block_list: block_list, allow_list: allow_list)
    @target_manager.restrict_network(block_list, allow_list)
    @block_list = block_list&.dup
    @allow_list = allow_list&.dup
    @has_network_restrictions = @target_manager.restricted?
    @connection.reject_emulate_network_conditions_calls = @has_network_restrictions
  end

  # @rbs return: Array[String]? -- URL block list patterns
  def block_list
    @block_list
  end

  # @rbs return: Array[String]? -- URL allow list patterns
  def allow_list
    @allow_list
  end

  # @rbs url: String -- URL to validate against network restriction rules
  # @rbs return: bool -- Whether the URL is allowed
  def url_allowed?(url)
    @target_manager.url_allowed?(url)
  end

  # @rbs return: void -- No return value
  def close
    @close_callback.call
  ensure
    disconnect
  end

  # @rbs return: void -- No return value
  def disconnect
    @target_manager.dispose
    @connection.dispose
  end

  # @rbs return: bool -- Whether the browser is connected
  def connected?
    !@connection.closed?
  end

  class Version
    # @rbs connection: Puppeteer::Connection -- CDP connection
    # @rbs return: Puppeteer::Browser::Version -- Browser version info
    def self.fetch(connection)
      new(connection.send_message('Browser.getVersion'))
    end

    # @rbs hash: Hash[String, String] -- Version payload
    # @rbs return: void -- No return value
    def initialize(hash)
      @protocol_version = hash['protocolVersion']
      @product = hash['product']
      @revision = hash['revision']
      @user_agent = hash['userAgent']
      @js_version = hash['jsVersion']
    end

    attr_reader :protocol_version, :product, :revision, :user_agent, :js_version
  end
end
