# rbs_inline: enabled

class Puppeteer::Puppeteer
  # @rbs project_root: String -- Project root directory
  # @rbs preferred_revision: String -- Preferred Chromium revision
  # @rbs is_puppeteer_core: bool -- Whether puppeteer-core mode is enabled
  # @rbs return: void -- No return value
  def initialize(project_root:, preferred_revision:, is_puppeteer_core:)
    @project_root = project_root
    @preferred_revision = preferred_revision
    @is_puppeteer_core = is_puppeteer_core
  end

  class NoViewport ; end

  # @rbs product: String? -- Browser product (chrome only)
  # @rbs channel: (String | Symbol)? -- Browser channel
  # @rbs executable_path: String? -- Path to browser executable
  # @rbs ignore_default_args: Array[String]? -- Arguments to exclude from defaults
  # @rbs handle_SIGINT: bool? -- Handle SIGINT in browser process
  # @rbs handle_SIGTERM: bool? -- Handle SIGTERM in browser process
  # @rbs handle_SIGHUP: bool? -- Handle SIGHUP in browser process
  # @rbs timeout: Integer? -- Launch timeout in milliseconds
  # @rbs dumpio: bool? -- Pipe browser stdout/stderr to current process
  # @rbs env: Hash[String, String]? -- Environment variables for browser
  # @rbs pipe: bool? -- Use pipe instead of WebSocket
  # @rbs args: Array[String]? -- Additional browser arguments
  # @rbs user_data_dir: String? -- Path to user data directory
  # @rbs devtools: bool? -- Auto-open DevTools
  # @rbs debugging_port: Integer? -- Remote debugging port
  # @rbs headless: bool? -- Run browser in headless mode
  # @rbs ignore_https_errors: bool? -- Ignore HTTPS errors
  # @rbs network_enabled: bool? -- Enable network domain
  # @rbs issues_enabled: bool? -- Enable issues domain
  # @rbs block_list: Array[String]? -- URL block list patterns
  # @rbs allow_list: Array[String]? -- URL allow list patterns
  # @rbs enable_extensions: (bool | Array[String])? -- Enable extensions or load unpacked extensions
  # @rbs default_viewport: Puppeteer::Viewport? -- Default viewport
  # @rbs slow_mo: Integer? -- Delay between operations (ms)
  # @rbs protocol_timeout: Integer? -- CDP protocol timeout in milliseconds
  # @rbs ws_options: Hash[Symbol, untyped]? -- WebSocket options (headers:, keep_alive:, keep_alive_interval_ms:)
  # @rbs logger: Proc? -- Experimental logger factory (see Puppeteer::DebugPrint)
  # @rbs wait_for_initial_page: bool? -- Wait for initial page to load
  # @rbs block: Proc? -- Optional block receiving the browser
  # @rbs return: Puppeteer::Browser -- Browser instance
  def launch(
    product: nil,
    channel: nil,
    executable_path: nil,
    ignore_default_args: nil,
    handle_SIGINT: nil,
    handle_SIGTERM: nil,
    handle_SIGHUP: nil,
    timeout: nil,
    dumpio: nil,
    env: nil,
    pipe: nil,
    args: nil,
    user_data_dir: nil,
    devtools: nil,
    debugging_port: nil,
    headless: nil,
    ignore_https_errors: nil,
    network_enabled: true,
    issues_enabled: true,
    block_list: nil,
    allow_list: nil,
    enable_extensions: false,
    default_viewport: NoViewport.new,
    slow_mo: nil,
    protocol_timeout: nil,
    ws_options: nil,
    logger: nil,
    wait_for_initial_page: nil,
    &block
  )
    product = product.to_s if product
    if product && product != 'chrome'
      raise ArgumentError.new("Unsupported product: #{product}. Only 'chrome' is supported.")
    end

    options = {
      channel: channel&.to_s,
      executable_path: executable_path,
      ignore_default_args: ignore_default_args,
      handle_SIGINT: handle_SIGINT,
      handle_SIGTERM: handle_SIGTERM,
      handle_SIGHUP: handle_SIGHUP,
      timeout: timeout,
      dumpio: dumpio,
      env: env,
      pipe: pipe,
      args: args,
      user_data_dir: user_data_dir,
      devtools: devtools,
      debugging_port: debugging_port,
      headless: headless,
      ignore_https_errors: ignore_https_errors,
      network_enabled: network_enabled,
      issues_enabled: issues_enabled,
      block_list: block_list,
      allow_list: allow_list,
      enable_extensions: enable_extensions,
      default_viewport: default_viewport,
      slow_mo: slow_mo,
      protocol_timeout: protocol_timeout,
      ws_options: ws_options,
      logger: logger,
      wait_for_initial_page: wait_for_initial_page,
    }
    if default_viewport.is_a?(NoViewport)
      options.delete(:default_viewport)
    end
    options.delete(:wait_for_initial_page) if wait_for_initial_page.nil?

    @product_name = product
    if async_context?
      browser = launcher.launch(options)
      if block
        begin
          block.call(browser)
        ensure
          browser.close
        end
      else
        browser
      end
    else
      runner = Puppeteer::ReactorRunner.new
      begin
        browser = runner.sync { launcher.launch(options) }
      rescue StandardError
        runner.close
        raise
      end
      proxy = Puppeteer::ReactorRunner::Proxy.new(runner, browser, owns_runner: true)
      if block
        begin
          block.call(proxy)
        ensure
          proxy.close
        end
      else
        proxy
      end
    end
  end

  # Connect to a running Chrome/Chromium browser. Use browser_ws_endpoint
  # for a supplied browser-level WebSocket URL, or browser_url for HTTP
  # discovery. An authenticated endpoint can be a credential.
  #
  # With a block, disconnects when the block completes, even on an exception.
  # This does not close the external browser or dispose of contexts created
  # by the caller. Close only contexts or pages that the caller owns.
  # Without a block, the caller is responsible for disconnecting.
  #
  # @rbs browser_ws_endpoint: String? -- Browser WebSocket endpoint
  # @rbs browser_url: String? -- Browser HTTP URL for WebSocket discovery
  # @rbs transport: Puppeteer::WebSocketTransport? -- Pre-connected transport
  # @rbs headers: Hash[String, String]? -- Deprecated: use ws_options[:headers] instead
  # @rbs ws_options: Hash[Symbol, untyped]? -- WebSocket options (headers:, keep_alive:, keep_alive_interval_ms:)
  # @rbs logger: Proc? -- Experimental logger factory (see Puppeteer::DebugPrint)
  # @rbs channel: (String | Symbol)? -- Browser channel
  # @rbs ignore_https_errors: bool? -- Ignore HTTPS errors
  # @rbs network_enabled: bool? -- Enable network domain
  # @rbs issues_enabled: bool? -- Enable issues domain
  # @rbs block_list: Array[String]? -- URL block list patterns
  # @rbs allow_list: Array[String]? -- URL allow list patterns
  # @rbs default_viewport: Puppeteer::Viewport? -- Default viewport
  # @rbs slow_mo: Integer? -- Delay between operations (ms)
  # @rbs protocol_timeout: Integer? -- CDP protocol timeout in milliseconds
  # @rbs block: Proc? -- Optional block receiving the browser
  # @rbs return: Puppeteer::Browser -- Browser instance
  def connect(
    browser_ws_endpoint: nil,
    browser_url: nil,
    transport: nil,
    headers: nil,
    ws_options: nil,
    channel: nil,
    ignore_https_errors: nil,
    network_enabled: true,
    issues_enabled: true,
    block_list: nil,
    allow_list: nil,
    default_viewport: NoViewport.new,
    slow_mo: nil,
    protocol_timeout: nil,
    logger: nil,
    &block
  )
    options = {
      browser_ws_endpoint: browser_ws_endpoint,
      browser_url: browser_url,
      transport: transport,
      headers: headers,
      ws_options: ws_options,
      channel: channel&.to_s,
      ignore_https_errors: ignore_https_errors,
      network_enabled: network_enabled,
      issues_enabled: issues_enabled,
      block_list: block_list,
      allow_list: allow_list,
      slow_mo: slow_mo,
      protocol_timeout: protocol_timeout,
      logger: logger,
    }.compact
    unless default_viewport.is_a?(NoViewport)
      options[:default_viewport] = default_viewport
    end
    if async_context?
      browser = Puppeteer::BrowserConnector.new(options).connect_to_browser
      if block
        begin
          block.call(browser)
        ensure
          browser.disconnect
        end
      else
        browser
      end
    else
      runner = Puppeteer::ReactorRunner.new
      begin
        browser = runner.sync { Puppeteer::BrowserConnector.new(options).connect_to_browser }
      rescue StandardError
        runner.close
        raise
      end
      proxy = Puppeteer::ReactorRunner::Proxy.new(runner, browser, owns_runner: true)
      if block
        begin
          block.call(proxy)
        ensure
          proxy.disconnect
        end
      else
        proxy
      end
    end
  end

  # @rbs channel: String? -- Browser channel
  # @rbs return: String -- Executable path
  def executable_path(channel: nil)
    launcher.executable_path(channel: channel)
  end

  private def launcher
    @launcher = Puppeteer::Launcher.new(
      project_root: @project_root,
      preferred_revision: @preferred_revision,
      is_puppeteer_core: @is_puppeteer_core,
      product: @product_name,
    )
  end

  private def async_context?
    task = Async::Task.current
    !task.nil?
  rescue RuntimeError, NoMethodError
    false
  end

  # @rbs name: String -- Custom query handler name
  # @rbs query_one: String? -- Query-one handler
  # @rbs query_all: String? -- Query-all handler
  # @rbs return: void -- No return value
  def register_custom_query_handler(name:, query_one: nil, query_all: nil)
    unless name =~ /\A[a-zA-Z]+\z/
      raise ArgumentError.new("Custom query handler names may only contain [a-zA-Z]")
    end

    if query_one.nil? && query_all.nil?
      raise ArgumentError.new('At least one query method must be implemented.')
    end

    handler = Puppeteer::CustomQueryHandler.new(query_one: query_one, query_all: query_all)
    handler_name = name.to_sym
    if query_handler_manager.query_handlers.key?(handler_name)
      raise ArgumentError.new("A query handler named #{name} already exists")
    end

    query_handler_manager.query_handlers[handler_name] = handler
  end

  # @rbs name: String -- Custom query handler name
  # @rbs query_one: String? -- Query-one handler
  # @rbs query_all: String? -- Query-all handler
  # @rbs return: untyped -- Block result
  def with_custom_query_handler(name:, query_one: nil, query_all: nil, &block)
    unless name =~ /\A[a-zA-Z]+\z/
      raise ArgumentError.new("Custom query handler names may only contain [a-zA-Z]")
    end

    if query_one.nil? && query_all.nil?
      raise ArgumentError.new('At least one query method must be implemented.')
    end

    handler_name = name.to_sym

    handler = Puppeteer::CustomQueryHandler.new(query_one: query_one, query_all: query_all)
    original = query_handler_manager.query_handlers.delete(handler_name)
    query_handler_manager.query_handlers[handler_name] = handler
    begin
      block.call
    ensure
      if original
        query_handler_manager.query_handlers[handler_name] = original
      else
        query_handler_manager.query_handlers.delete(handler_name)
      end
    end
  end

  # @rbs name: String -- Custom query handler name
  # @rbs return: void -- No return value
  def unregister_custom_query_handler(name:)
    query_handler_manager.unregister_custom_query_handler(name)
  end

  # @rbs return: void -- No return value
  def clear_custom_query_handlers
    query_handler_manager.clear_custom_query_handlers
  end

  # @rbs return: Array[String] -- Registered custom query handler names
  def custom_query_handler_names
    query_handler_manager.custom_query_handler_names
  end

  private def query_handler_manager
    Puppeteer::QueryHandlerManager.instance
  end

  # @rbs return: Puppeteer::Devices -- Devices registry
  def devices
    Puppeteer::Devices
  end

  # @rbs return: Puppeteer::NetworkConditions -- Network conditions registry
  def network_conditions
    Puppeteer::NetworkConditions
  end

  # Defines whether Puppeteer follows symlinks for file operations such as
  # screenshots, PDFs, and script/style injection. Defaults to true.
  #
  # @rbs value: bool -- Whether file operations should follow symlinks
  # @rbs return: bool -- The new value
  def set_follow_symlinks(value)
    Puppeteer::FileSystem.follow_symlinks = value
  end

  # @rbs return: bool -- Whether file operations follow symlinks
  def follow_symlinks
    Puppeteer::FileSystem.follow_symlinks
  end

  # @rbs args: Array[String]? -- Additional arguments
  # @rbs user_data_dir: String? -- Path to user data directory
  # @rbs devtools: bool? -- Enable DevTools
  # @rbs headless: bool? -- Run browser in headless mode
  # @rbs return: Array[String] -- Default launch arguments
  def default_args(args: nil, user_data_dir: nil, devtools: nil, headless: nil)
    options = {
      args: args,
      user_data_dir: user_data_dir,
      devtools: devtools,
      headless: headless,
    }.compact
    launcher.default_args(options)
  end
end
