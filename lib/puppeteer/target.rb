# rbs_inline: enabled

# https://github.com/puppeteer/puppeteer/blob/master/lib/Target.js
class Puppeteer::Target
  class TargetInfo
    def initialize(options)
      @target_id = options['targetId']
      @type = options['type']
      @title = options['title']
      @url = options['url']
      @subtype = options['subtype']
      @attached = options['attached']
      @browser_context_id = options['browserContextId']
      @opener_id = options['openerId']
    end
    attr_reader :target_id, :type, :title, :url, :subtype, :attached, :browser_context_id, :opener_id
  end

  # @param {!Protocol.Target.TargetInfo} targetInfo
  # @param {!Puppeteer.BrowserContext} browserContext
  # @param {!function():!Promise<!Puppeteer.CDPSession>} sessionFactory
  # @param {boolean} ignoreHTTPSErrors
  # @param {?Puppeteer.Viewport} defaultViewport
  # @param {boolean} networkEnabled
  def initialize(target_info:,
                 session:,
                 browser_context:,
                 target_manager:,
                 session_factory:,
                 ignore_https_errors:,
                 default_viewport:,
                 network_enabled:,
                 is_page_target_callback:,
                 logger: nil)
    @logger = logger
    @session = session
    @target_manager = target_manager
    @target_info = target_info
    @browser_context = browser_context
    @target_id = target_info.target_id
    @session_factory = session_factory
    @ignore_https_errors = ignore_https_errors
    @default_viewport = default_viewport
    @network_enabled = network_enabled
    @is_page_target_callback = is_page_target_callback
    @worker = nil
    @child_targets = Set.new

    #    /** @type {?Promise<!Puppeteer.Page>} */
    #    this._pagePromise = null;
    #    /** @type {?Promise<!Worker>} */
    #    this._workerPromise = null;
    @initialize_callback_promise = Async::Promise.new
    @initialized_promise = Async::Promise.new
    @is_closed_promise = Async::Promise.new

    Async do
      @initialized_promise.resolve(handle_initialized(@initialize_callback_promise.wait))
    rescue => err
      @initialized_promise.reject(err)
    end

    @is_initialized = !@is_page_target_callback.call(@target_info) || !@target_info.url.empty?

    if @is_initialized
      @initialize_callback_promise.resolve(true)
    end
  end

  attr_reader :target_id, :target_info, :initialized_promise, :is_closed_promise, :logger

  def _add_child_target(target)
    @child_targets.add(target)
  end

  def _remove_child_target(target)
    @child_targets.delete(target)
  end

  def _child_targets
    @child_targets
  end

  def ==(other)
    other = other.__getobj__ if other.is_a?(Puppeteer::ReactorRunner::Proxy)
    return true if equal?(other)
    return false unless other.is_a?(Puppeteer::Target)
    return false if target_id.nil? || other.target_id.nil?

    target_id == other.target_id
  end

  def eql?(other)
    self == other
  end

  def hash
    target_id ? target_id.hash : super
  end

  def adopt_page(page)
    @page = page
  end

  def closed_callback
    @is_closed_promise.resolve(true) unless @is_closed_promise.resolved?
  end

  class InitializeFailure < Puppeteer::Error; end

  def ignore_initialize_callback_promise
    unless @initialize_callback_promise.resolved?
      @initialize_callback_promise.resolve(false)
    end
  end

  private def handle_initialized(success)
    unless success
      raise InitializeFailure.new('Failed to create target for page')
    end
    return true unless type == 'page' && !subtype
    opener_page = opener&.page
    if opener_page.nil?
      return true
    end
    return true if opener_page.listener_count(PageEmittedEvents::Popup).zero?

    popup_page = page
    opener_page.emit_event(PageEmittedEvents::Popup, popup_page)

    true
  end

  def initialized?
    @is_initialized
  end

  def exposed?
    true
  end

  # @rbs return: String? -- Protocol target subtype
  def subtype
    @target_info.subtype
  end

  # @rbs return: bool -- Whether Chrome discarded this tab
  def unloaded?
    raw_type == 'tab' && subtype == 'unloaded'
  end

  # @rbs return: Puppeteer::Target? -- Target through which this target was attached
  def parent
    @session&.parent_session&.target
  end

  def primary_child
    @child_targets.find { |child| !child.subtype }
  end

  # @rbs return: void -- Close the target and await its destruction
  def close
    raise Puppeteer::Error.new('The target of a frame does not support closing') if raw_type == 'iframe'
    return if @is_closed_promise.resolved?
    return @closing.wait if @closing

    @closing = Async::Promise.new
    begin
      @target_manager.close_target(self, @worker&.client)
      @is_closed_promise.wait
      @closing.resolve(nil)
    rescue => error
      @closing.reject(error)
      raise
    ensure
      @closing = nil
    end
  end

  # @return [CDPSession|nil]
  def session
    @session
  end

  def create_cdp_session
    session = @session_factory.call(false)
    session.target = self if session.respond_to?(:target=)
    session
  end

  def target_manager
    @target_manager
  end

  def page
    return nil if subtype == 'prerender'
    return primary_child&.page if raw_type == 'tab'
    return @creating_page.wait if @creating_page

    if @is_page_target_callback.call(@target_info) && @page.nil?
      @creating_page = Async::Promise.new
      begin
        client = @session || @session_factory.call(true)
        client.wait_for_ready if client.respond_to?(:wait_for_ready)
        @page = Puppeteer::Page.create(
          client,
          self,
          @ignore_https_errors,
          @default_viewport,
          network_enabled: @network_enabled,
          logger: @logger,
        )
        @creating_page.resolve(@page)
      rescue => error
        @creating_page.reject(error)
        raise
      ensure
        @creating_page = nil
      end
    end
    @page
  end

  # @return [Puppeteer::Page]
  def as_page
    if raw_type == 'tab'
      child = primary_child
      raise Puppeteer::Error.new('The tab target has no page.') unless child
      return child.as_page
    end
    raise Puppeteer::Error.new('Cannot create a page for a prerender target.') if subtype == 'prerender'
    return page if @is_page_target_callback.call(@target_info)
    return @page if @page
    return @as_page if @as_page

    client = @session || @session_factory.call(false)
    client.wait_for_ready if client.respond_to?(:wait_for_ready)
    @as_page = Puppeteer::Page.create(
      client,
      self,
      @ignore_https_errors,
      nil,
      network_enabled: @network_enabled,
      logger: @logger,
    )
  end

  # @return [Puppeteer::CdpWebWorker|nil]
  def worker
    return nil unless ['service_worker', 'shared_worker'].include?(@target_info.type)
    if @closing || @is_closed_promise.resolved?
      raise Puppeteer::TargetCloseError.new(method: 'Target.attachToTarget', error_message: 'Target closed')
    end
    cached_worker = @worker
    if cached_worker
      cached_client = cached_worker.client
      cached_client.wait_for_ready if cached_client.respond_to?(:wait_for_ready)
      return cached_worker
    end

    if @target_info.type == 'service_worker'
      @target_manager&.wait_for_service_worker_detach(@target_id)
    end

    client =
      if @target_info.type == 'service_worker'
        @session || @session_factory.call(false)
      else
        @session || @session_factory.call(false)
      end
    client.target = self if client.respond_to?(:target=)
    # Construct before the Ruby-specific readiness await so the
    # Inspector.workerScriptLoaded listener registers before the unsolicited
    # event fires during target startup. Upstream WorkerTarget.worker() never
    # waits and caches one worker promise; readiness is still awaited after
    # construction to preserve network restriction setup guarantees.
    # The constructed worker is intentionally kept even if a caller is
    # canceled while awaiting readiness, so concurrent callers sharing the
    # cached worker are not affected by one caller's cancellation.
    worker = Puppeteer::CdpWebWorker.new(
      client,
      @target_info.url,
      @target_id,
      @target_info.type,
      nil,
      nil,
      logger: @logger,
    )
    @worker = worker
    %w[console request requestservedfromcache response requestfinished requestfailed].each do |name|
      worker.on(name) do |event|
        browser_context.emit_event(name, event)
        browser.emit_event(name, event)
      end
    end
    client.wait_for_ready if client.respond_to?(:wait_for_ready)
    worker
  end

  # @return {string}
  def url
    @target_info.url
  end

  # @return {"page"|"background_page"|"service_worker"|"shared_worker"|"webview"|"tab"|"other"|"browser"}
  def type
    type = @target_info.type
    if ['page', 'background_page', 'service_worker', 'shared_worker', 'webview', 'tab', 'browser'].include?(type)
      type
    else
      'other'
    end
  end

  # @internal
  def raw_type
    @target_info.type
  end

  # @return {!Puppeteer.Browser}
  def browser
    @browser_context.browser
  end

  # @return {!Puppeteer.BrowserContext}
  def browser_context
    @browser_context
  end

  # @return {?Puppeteer.Target}
  def opener
    opener_id = @target_info.opener_id
    return nil if opener_id.nil?
    browser.send(:find_target_by_id, opener_id)
  end

  # @param {!Protocol.Target.TargetInfo} targetInfo
  def handle_target_info_changed(target_info)
    @target_info = target_info

    if !@is_initialized && (!@is_page_target_callback.call(@target_info) || !@target_info.url.empty?)
      @is_initialized = true
      @initialize_callback_promise.resolve(true)
    end
  end
end
