# rbs_inline: enabled

require 'base64'

class Puppeteer::HTTPRequest
  include Puppeteer::DebugPrint
  include Puppeteer::IfPresent

  DEFAULT_INTERCEPT_RESOLUTION_PRIORITY = 0

  # defines some methods used only in NetworkManager, Response
  class InternalAccessor
    def initialize(request)
      @request = request
    end

    def request_id
      @request.instance_variable_get(:@request_id)
    end

    def client=(client)
      @request.instance_variable_set(:@client, client)
    end

    def worker=(worker)
      @request.instance_variable_set(:@worker, worker)
    end

    # @rbs event: Hash[String, untyped] -- New Fetch.requestPaused event
    # @rbs client: Puppeteer::CDPSession -- Session that owns the new Fetch job
    # @rbs replay: bool -- Resend an existing resolution for user interception
    # @rbs return: bool -- Whether the new job belongs to this request
    def restart(event, client, replay:)
      @request.send(:restart_interception, event, client, replay: replay)
    end

    def interception_id
      @request.instance_variable_get(:@interception_id)
    end

    # @param response [Puppeteer::HTTPResponse]
    def response=(response)
      @request.instance_variable_set(:@response, response)
    end

    def redirect_chain
      @request.instance_variable_get(:@redirect_chain)
    end

    def failure_text=(failure_text)
      @request.instance_variable_set(:@failure_text, failure_text)
    end

    def from_memory_cache=(from_memory_cache)
      @request.instance_variable_set(:@from_memory_cache, from_memory_cache)
    end

    def from_memory_cache?
      @request.instance_variable_get(:@from_memory_cache)
    end
  end

  class InterceptResolutionState
    def self.abort(priority: nil)
      new(action: 'abort', priority: priority)
    end

    def self.respond(priority: nil)
      new(action: 'respond', priority: priority)
    end

    def self.continue(priority: nil)
      new(action: 'continue', priority: priority)
    end

    def self.disabled(priority: nil)
      new(action: 'disabled', priority: priority)
    end

    def self.none(priority: nil)
      new(action: 'none', priority: priority)
    end

    def self.already_handled(priority: nil)
      new(action: 'already-handled', priority: priority)
    end

    private def initialize(action:, priority:)
      @action = action
      @priority = priority
    end

    def priority_unspecified?
      @priority.nil?
    end

    attr_reader :action, :priority
  end

  # @param client [Puppeteer::CDPSession]
  # @param frame [Puppeteer::Frame]
  # @param interception_id [string|nil]
  # @param allow_interception [boolean]
  # @param event [Hash]
  # @param redirect_chain Array<Request>
  def initialize(client, frame, interception_id, allow_interception, event, redirect_chain, logger: nil)
    @logger = logger
    @client = client
    @interception_client = client
    @payload_priorities = {}
    @request_id = event['requestId']
    @is_navigation_request = event['requestId'] == event['loaderId'] && event['type'] == 'Document'
    @interception_id = interception_id
    @allow_interception = allow_interception
    @url = event['request']['url']
    url_fragment = event.dig('request', 'urlFragment')
    @url += url_fragment if url_fragment
    resource_type = event['type'] || event['resourceType'] || 'other'
    @resource_type = resource_type.downcase
    @method = event['request']['method']
    entries = event.dig('request', 'postDataEntries')
    @complete_post_data = entries && !entries.empty? && entries.all? { |entry| entry['bytes'] }
    @post_data = parse_post_data(event)
    has_post_data = event.dig('request', 'hasPostData')
    @has_post_data = has_post_data.nil? ? !@post_data.nil? : has_post_data
    @frame = frame
    @redirect_chain = redirect_chain
    @continue_request_overrides = {}
    @intercept_resolution_state = InterceptResolutionState.none
    @interception_handled = false
    @intercept_handlers = []
    @initiator = event['initiator']

    @headers = {}
    update_headers(event.dig('request', 'headers') || {})
    @from_memory_cache = false

    @internal = InternalAccessor.new(self)
  end

  attr_reader :internal
  attr_reader :worker

  # @rbs return: Puppeteer::Page? -- Initiating page for a frame request
  def page
    @frame&.page
  end
  attr_reader :client, :url, :resource_type, :method, :post_data, :response, :frame, :initiator

  def update_headers(headers)
    headers.each do |key, value|
      @headers[key.downcase] = value
    end
  end

  def headers
    @headers.dup
  end

  # @rbs return: bool -- Whether request has post data
  def has_post_data?
    @has_post_data
  end

  # @rbs return: String? -- Post data string if available
  def fetch_post_data
    content&.force_encoding(Encoding::UTF_8)&.scrub
  end

  # @rbs return: String? -- Unmodified request bytes
  def content
    if @interception_id && @allow_interception && !@interception_handled && @complete_post_data
      return @post_data&.b
    end
    response = @client.send_message('Network.getRequestPostData', requestId: @request_id)
    data = response['postData']
    response['base64Encoded'] ? Base64.decode64(data) : data&.b
  rescue => err
    log_error(err)
    nil
  end

  def inspect
    values = %i[request_id method url].map do |sym|
      value = instance_variable_get(:"@#{sym}")
      "@#{sym}=#{value}"
    end
    "#<Puppeteer::HTTPRequest #{values.join(' ')}>"
  end

  private def assert_interception_allowed
    unless @allow_interception
      raise InterceptionNotEnabledError.new
    end
  end

  private def parse_post_data(event)
    post_data_entries = event.dig('request', 'postDataEntries')
    if post_data_entries && !post_data_entries.empty?
      post_data_entries
        .filter_map { |entry| entry['bytes'] ? Base64.decode64(entry['bytes']) : nil }
        .join
        .force_encoding('UTF-8')
    else
      event.dig('request', 'postData')
    end
  end

  private def assert_interception_not_handled
    if @interception_handled
      raise AlreadyHandledError.new
    end
  end

  private def can_be_intercepted?
    !@url.start_with?('data:') && !@from_memory_cache
  end

  # @returns the `ContinueRequestOverrides` that will be used
  # if the interception is allowed to continue (ie, `abort()` and
  # `respond()` aren't called).
  def continue_request_overrides
    assert_interception_allowed
    @continue_request_overrides
  end

  # @returns The `ResponseForRequest` that gets used if the
  # interception is allowed to respond (ie, `abort()` is not called).
  def response_for_request
    assert_interception_allowed
    @response_for_request
  end

  # @returns the most recent reason for aborting the request
  def abort_error_reason
    assert_interception_allowed
    @abort_error_reason
  end

  # @returns An InterceptResolutionState object describing the current resolution
  #  action and priority.
  #
  #  InterceptResolutionState contains:
  #    action: InterceptResolutionAction
  #    priority?: number
  #
  #  InterceptResolutionAction is one of: `abort`, `respond`, `continue`,
  #  `disabled`, `none`, or `alreay-handled`
  def intercept_resolution_state
    if !@allow_interception
      InterceptResolutionState.disabled
    elsif @interception_handled
      InterceptResolutionState.already_handled
    else
      @intercept_resolution_state.dup
    end
  end

  def intercept_resolution_handled?
    @interception_handled
  end

  # Adds an async request handler to the processing queue.
  # Deferred handlers are not guaranteed to execute in any particular order,
  # but they are guarnateed to resolve before the request interception
  # is finalized.
  #
  # @param pending_handler [Proc]
  def enqueue_intercept_action(pending_handler)
    @intercept_handlers << pending_handler
  end

  # Awaits pending interception handlers and then decides how to fulfill
  # the request interception.
  def finalize_interceptions
    @intercept_handlers.each do |handler|
      Puppeteer::AsyncUtils.await(handler.call)
    end
    @intercept_handlers = []
    case intercept_resolution_state.action
    when 'abort'
      abort_impl(@abort_error_reason)
    when 'respond'
      raise "Response is missing for the interception" if @response_for_request.nil?
      respond_impl(**@response_for_request)
    when 'continue'
      continue_impl(@continue_request_overrides)
    end
  end

  def navigation_request?
    @is_navigation_request
  end

  def redirect_chain
    @redirect_chain.dup
  end

  def failure
    if_present(@failure_text) do |failure_text|
      { errorText: @failure_text }
    end
  end

  def self.validate_headers(headers)
    headers&.each do |key, value|
      if /[\r\n]/.match?(key.to_s) || /[\r\n]/.match?(Array(value).join(', '))
        raise ArgumentError.new(%(Invalid header: CRLF characters are not allowed in header names or values (header: "#{key}").))
      end
    end
  end

  private def claim_payload(action, priority)
    current = @payload_priorities[action]
    return false if current && current > priority
    @payload_priorities[action] = priority
    true
  end

  private def headers_to_array(headers)
    return nil unless headers

    headers.flat_map do |key, value|
      next [] if value.nil?

      name = key.to_s
      if value.is_a?(Array)
        value.compact.map do |v|
          { name: name, value: v.to_s }
        end
      else
        { name: name, value: value.to_s }
      end
    end
  end

  class InterceptionNotEnabledError < Puppeteer::Error
    def initialize
      super('Request Interception is not enabled!')
    end
  end

  class AlreadyHandledError < Puppeteer::Error
    def initialize
      super('Request is already handled!')
    end
  end

  # proceed request on request interception.
  #
  # Example:
  #
  #   page.on 'request' do |req|
  #     # Override headers
  #     headers = req.headers.merge(
  #       foo: 'bar', # set "foo" header
  #       origin: nil, # remove "origin" header
  #     )
  #     req.continue(headers: headers)
  #   end
  #
  # @param error_code [String|Symbol]
  def continue(url: nil, method: nil, post_data: nil, headers: nil, priority: nil)
    assert_interception_allowed
    assert_interception_not_handled
    return unless can_be_intercepted?

    self.class.validate_headers(headers)
    overrides = {
      url: url,
      method: method,
      post_data: post_data,
      headers: headers,
    }.compact

    if priority.nil?
      continue_impl(overrides)
      return
    end

    @continue_request_overrides = overrides if claim_payload(:continue, priority)
    if @intercept_resolution_state.priority_unspecified? || priority > @intercept_resolution_state.priority
      @intercept_resolution_state = InterceptResolutionState.continue(priority: priority)
      return
    end

    if priority == @intercept_resolution_state.priority
      if @intercept_resolution_state.action == 'abort' || @intercept_resolution_state.action == 'respond'
        return
      end
      @intercept_resolution_state = InterceptResolutionState.continue(priority: priority)
    end
  end

  # Chrome can replace the Fetch job while keeping the Network request.
  # Keep the body session and the public request identity unchanged.
  # @rbs event: Hash[String, untyped] -- New Fetch.requestPaused event
  # @rbs client: Puppeteer::CDPSession -- Session that owns the new Fetch job
  # @rbs replay: bool -- Resend an existing resolution for user interception
  # @rbs return: bool -- Whether the new job belongs to this request
  private def restart_interception(event, client, replay:)
    return false if @response || event['redirectedRequestId']

    payload = event.fetch('request')
    current_url = payload['url'] + payload['urlFragment'].to_s
    overrides = @resolved_overrides || @continue_request_overrides || {}
    return false unless current_url == @url || [current_url, payload['url']].include?(overrides[:url])
    return false unless [@method, overrides[:method]].include?(payload['method'])

    @interception_client = client
    @interception_id = event['requestId']
    if replay && @resolution && @interception_handled
      command, params = @resolution
      client.send_message(command, requestId: @interception_id, **params)
    end
    true
  end

  # @rbs command: String -- Fetch command for the winning action
  # @rbs **params: untyped -- Serialized overrides without the transient job ID
  # @rbs return: untyped -- Protocol result
  private def resolve_interception(command, **params)
    @resolution = [command, params]
    @interception_client.send_message(command, requestId: @interception_id, **params)
  end

  private def continue_impl(overrides)
    @interception_handled = true

    begin
      raise Puppeteer::Error.new('HTTPRequest is missing interception id needed for Fetch.continueRequest') if @interception_id.nil?

      @resolved_overrides = overrides
      post_data = overrides[:post_data]
      overrides = overrides.merge(
        postData: post_data ? Base64.strict_encode64(post_data.b) : nil,
        headers: headers_to_array(overrides[:headers]),
      ).compact
      overrides.delete(:post_data)

      resolve_interception('Fetch.continueRequest',
        **overrides,
      )
    rescue => err
      @interception_handled = false unless target_closed_error?(err)
      # In certain cases, protocol will return error if the request was already canceled
      # or the page was closed. We should tolerate these errors.
      handle_interception_error(err)
    end
  end

  # Mocking response.
  #
  # Example:
  #
  #   page.on 'request' do |req|
  #     req.respond(
  #       status: 404,
  #       content_type: 'text/plain',
  #       body: 'Not Found!'
  #     )
  #   end
  #
  # @param status [Integer]
  # @param headers [Hash<String, String>]
  # @param content_type [String]
  # @param body [String]
  def respond(status: nil, headers: nil, content_type: nil, body: nil, priority: nil)
    assert_interception_allowed
    assert_interception_not_handled
    return unless can_be_intercepted?

    self.class.validate_headers(headers)
    self.class.validate_headers('content-type' => content_type)
    if priority.nil?
      respond_impl(status: status, headers: headers, content_type: content_type, body: body)
      return
    end

    return unless claim_payload(:respond, priority)
    @response_for_request = {
      status: status,
      headers: headers,
      content_type: content_type,
      body: body,
    }.compact

    if @intercept_resolution_state.priority_unspecified? || priority > @intercept_resolution_state.priority
      @intercept_resolution_state = InterceptResolutionState.respond(priority: priority)
      return
    end

    if priority == @intercept_resolution_state.priority
      if @intercept_resolution_state.action == 'abort'
        return
      end
      @intercept_resolution_state = InterceptResolutionState.respond(priority: priority)
    end
  end

  private def respond_impl(status: nil, headers: nil, content_type: nil, body: nil)
    @interception_handled = true

    parsed_body = if body
      binary = body.to_s.b
      {
        content_length: binary.bytesize,
        base64: Base64.strict_encode64(binary),
      }
    end

    mock_response_headers = {}
    headers&.each do |key, value|
      next if value.nil?
      mock_response_headers[key.to_s.downcase] =
        if value.is_a?(Array)
          value.map(&:to_s)
        else
          value.to_s
        end
    end
    if content_type
      mock_response_headers['content-type'] = content_type
    end
    if parsed_body && parsed_body[:content_length] > 0 && !mock_response_headers.key?('content-length')
      mock_response_headers['content-length'] = parsed_body[:content_length].to_s
    end

    mock_response = {
      responseCode: status || 200,
      responsePhrase: STATUS_TEXTS[(status || 200).to_s] || 'Unknown',
      responseHeaders: headers_to_array(mock_response_headers),
      body: parsed_body && parsed_body[:base64],
    }.compact

    begin
      raise Puppeteer::Error.new('HTTPRequest is missing interception id needed for Fetch.fulfillRequest') if @interception_id.nil?

      resolve_interception('Fetch.fulfillRequest',
        **mock_response,
      )
    rescue => err
      @interception_handled = false unless target_closed_error?(err)
      # In certain cases, protocol will return error if the request was already canceled
      # or the page was closed. We should tolerate these errors.
      handle_interception_error(err)
    end
  end

  # abort request on request interception.
  #
  # Example:
  #
  #   page.on 'request' do |req|
  #     if req.url.include?("porn")
  #       req.abort
  #     else
  #       req.continue
  #     end
  #   end
  #
  # @param error_code [String|Symbol]
  def abort(error_code: :failed, priority: nil)
    error_reason = ERROR_REASONS[error_code.to_s]
    unless error_reason
      raise ArgumentError.new("Unknown error code: #{error_code}")
    end
    assert_interception_allowed
    assert_interception_not_handled
    return unless can_be_intercepted?

    if priority.nil?
      return abort_impl(error_reason)
    end
    @abort_error_reason = error_reason if claim_payload(:abort, priority)

    if @intercept_resolution_state.priority_unspecified? || priority >= @intercept_resolution_state.priority
      @intercept_resolution_state = InterceptResolutionState.abort(priority: priority)
    end
  end

  private def abort_impl(error_reason)
    @interception_handled = true

    begin
      raise Puppeteer::Error.new('HTTPRequest is missing interception id needed for Fetch.failRequest') if @interception_id.nil?

      resolve_interception('Fetch.failRequest',
        errorReason: error_reason || ERROR_REASONS.fetch('failed'),
      )
    rescue => err
      @interception_handled = false unless target_closed_error?(err)
      # In certain cases, protocol will return error if the request was already canceled
      # or the page was closed. We should tolerate these errors.
      handle_interception_error(err)
    end
  end

  private def target_closed_error?(error)
    message = error.message.to_s
    message.match?(/Target closed|Session closed|Connection closed/i)
  end

  private def handle_interception_error(error)
    message = error.message.to_s
    if message.match?(/Invalid header|Unsafe header|Expected "header"|invalid argument/i)
      raise error
    end
    log_error(error)
  end

  # Forwards errors to the custom error logger (when configured) while
  # preserving the traditional DEBUG output.
  private def log_error(error)
    @logger&.call(Puppeteer::DebugPrefixes::ERROR)&.call(error)
    debug_puts(error)
  end

  ERROR_REASONS = {
    'aborted' => 'Aborted',
    'accessdenied' => 'AccessDenied',
    'addressunreachable' => 'AddressUnreachable',
    'blockedbyclient' => 'BlockedByClient',
    'blockedbyresponse' => 'BlockedByResponse',
    'connectionaborted' => 'ConnectionAborted',
    'connectionclosed' => 'ConnectionClosed',
    'connectionfailed' => 'ConnectionFailed',
    'connectionrefused' => 'ConnectionRefused',
    'connectionreset' => 'ConnectionReset',
    'internetdisconnected' => 'InternetDisconnected',
    'namenotresolved' => 'NameNotResolved',
    'timedout' => 'TimedOut',
    'failed' => 'Failed',
  }.freeze

  # List taken from https://www.iana.org/assignments/http-status-codes/http-status-codes.xhtml with extra 306 and 418 codes.
  STATUS_TEXTS = {
    '100' => 'Continue',
    '101' => 'Switching Protocols',
    '102' => 'Processing',
    '103' => 'Early Hints',
    '200' => 'OK',
    '201' => 'Created',
    '202' => 'Accepted',
    '203' => 'Non-Authoritative Information',
    '204' => 'No Content',
    '205' => 'Reset Content',
    '206' => 'Partial Content',
    '207' => 'Multi-Status',
    '208' => 'Already Reported',
    '226' => 'IM Used',
    '300' => 'Multiple Choices',
    '301' => 'Moved Permanently',
    '302' => 'Found',
    '303' => 'See Other',
    '304' => 'Not Modified',
    '305' => 'Use Proxy',
    '306' => 'Switch Proxy',
    '307' => 'Temporary Redirect',
    '308' => 'Permanent Redirect',
    '400' => 'Bad Request',
    '401' => 'Unauthorized',
    '402' => 'Payment Required',
    '403' => 'Forbidden',
    '404' => 'Not Found',
    '405' => 'Method Not Allowed',
    '406' => 'Not Acceptable',
    '407' => 'Proxy Authentication Required',
    '408' => 'Request Timeout',
    '409' => 'Conflict',
    '410' => 'Gone',
    '411' => 'Length Required',
    '412' => 'Precondition Failed',
    '413' => 'Payload Too Large',
    '414' => 'URI Too Long',
    '415' => 'Unsupported Media Type',
    '416' => 'Range Not Satisfiable',
    '417' => 'Expectation Failed',
    '418' => 'I\'m a teapot',
    '421' => 'Misdirected Request',
    '422' => 'Unprocessable Entity',
    '423' => 'Locked',
    '424' => 'Failed Dependency',
    '425' => 'Too Early',
    '426' => 'Upgrade Required',
    '428' => 'Precondition Required',
    '429' => 'Too Many Requests',
    '431' => 'Request Header Fields Too Large',
    '451' => 'Unavailable For Legal Reasons',
    '500' => 'Internal Server Error',
    '501' => 'Not Implemented',
    '502' => 'Bad Gateway',
    '503' => 'Service Unavailable',
    '504' => 'Gateway Timeout',
    '505' => 'HTTP Version Not Supported',
    '506' => 'Variant Also Negotiates',
    '507' => 'Insufficient Storage',
    '508' => 'Loop Detected',
    '510' => 'Not Extended',
    '511' => 'Network Authentication Required',
  }.freeze
end
