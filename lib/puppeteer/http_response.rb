# rbs_inline: enabled

require 'base64'
require 'json'

class Puppeteer::HTTPResponse
  include Puppeteer::IfPresent

  class Redirected < Puppeteer::Error
    def initialize
      super('Response body is unavailable for redirect responses')
    end
  end

  # defines methods used only in NetworkManager
  class InternalAccessor
    def initialize(response)
      @response = response
    end

    def finish(length)
      @response.instance_variable_set(:@encoded_data_length, length) if length && length >= 0
      body_loaded_promise.resolve(nil)
    end

    def body_loaded_promise
      @response.instance_variable_get(:@body_loaded_promise)
    end
  end

  class RemoteAddress
    def initialize(ip:, port:)
      @ip = ip
      @port = port
    end
    attr_reader :ip, :port
  end

  # @param client [Puppeteer::CDPSession]
  # @param request [Puppeteer::HTTPRequest]
  # @param response_payload [Hash]
  # @param extra_info [Hash|nil]
  def initialize(client, request, response_payload, extra_info)
    @client = client
    @request = request
    @encoded_data_length = [response_payload['encodedDataLength'] || 0, 0].max

    @body_loaded_promise = Async::Promise.new
    @remote_address = RemoteAddress.new(
      ip: response_payload['remoteIPAddress'],
      port: response_payload['remotePort'],
    )

    @status_text = parse_status_text_from_extra_info(extra_info) || response_payload['statusText']
    @url = request.url
    @from_disk_cache = !!response_payload['fromDiskCache']
    @from_service_worker = !!response_payload['fromServiceWorker']

    @status = extra_info ? extra_info['statusCode'] : response_payload['status']
    @headers = {}
    headers = extra_info ? extra_info['headers'] : response_payload['headers']
    headers.each do |key, value|
      header_name = key.downcase
      @headers[header_name] = normalize_header_value(header_name, value)
    end
    @security_details = if_present(response_payload['securityDetails']) do |security_payload|
      SecurityDetails.new(security_payload)
    end
    @timing = response_payload['timing']

    @internal = InternalAccessor.new(self)
  end

  attr_reader :internal, :encoded_data_length

  attr_reader :remote_address, :url, :status, :status_text, :headers, :security_details, :request, :timing

  # Multiline values represent duplicate fields in CDP. RFC 9110 allows
  # comma-combining fields except Set-Cookie, whose lines must stay separate.
  private def normalize_header_value(name, value)
    return value unless value.include?("\n")

    separator = name == 'set-cookie' ? "\n " : ', '
    value
      .split("\n")
      .map(&:strip)
      .reject(&:empty?)
      .join(separator)
  end

  def inspect
    values = %i[remote_address url status status_text headers security_details request].map do |sym|
      value = instance_variable_get(:"@#{sym}")
      "@#{sym}=#{value}"
    end
    "#<Puppeteer::HTTPRequest #{values.join(' ')}>"
  end

  private def parse_status_text_from_extra_info(extra_info)
    return nil if !extra_info || !extra_info['headersText']
    first_line = extra_info['headersText'].split("\r").first
    return nil unless first_line
    /[^ ]* [^ ]* (.*)/.match(first_line) do |m|
      return m[1]
    end

    nil
  end

  # @return [Boolean]
  def ok?
    @status == 0 || (@status >= 200 && @status <= 299)
  end

  # A named class keeps synchronous consumers on the browser reactor.
  class BodyStream < Enumerator #[String, void]
  end

  # @rbs return: Enumerator[String, void] -- Binary chunks, with cleanup on early exit
  def stream
    BodyStream.new do |out|
      if @body_loaded_promise.resolved?
        out << buffer.b
      else
        stream_chunks(out)
      end
    end
  end

  private def stream_chunks(out)
    client = @request.client
    id = @request.internal.request_id
    queue = Async::Queue.new
    listeners = []
    begin
      listeners << client.add_event_listener('Network.dataReceived') do |event|
        queue.enqueue(Base64.decode64(event['data'])) if event['requestId'] == id && event['data']
      end
      listeners << client.add_event_listener('Network.loadingFinished') do |event|
        queue.close if event['requestId'] == id
      end
      listeners << client.add_event_listener('Network.loadingFailed') do |event|
        queue.enqueue(Puppeteer::Error.new(event['errorText'])) if event['requestId'] == id
      end
      listeners << client.add_event_listener(CDPSessionEmittedEvents::Disconnected) do
        queue.enqueue(Puppeteer::Error.new('Session closed')) unless queue.closed?
      end
      begin
        result = client.send_message('Network.streamResourceContent', requestId: id)
      rescue Puppeteer::Connection::ProtocolError => error
        raise unless error.message.include?('already finished loading')
        out << buffer.b
        return
      end
      buffered = result['bufferedData']
      out << Base64.decode64(buffered) unless buffered.to_s.empty?
      while (chunk = queue.dequeue)
        raise chunk if chunk.is_a?(Exception)
        out << chunk
      end
    ensure
      client.remove_event_listener(*listeners)
    end
  end

  # @rbs return: String -- Response body as binary string
  def buffer
    @body_loaded_promise.wait
    response = @request.client.send_message('Network.getResponseBody', requestId: @request.internal.request_id)
    if response['base64Encoded']
      Base64.decode64(response['body'])
    else
      response['body']
    end
  rescue Puppeteer::Connection::ProtocolError => err
    if err.message.include?('No resource with given identifier found')
      raise Puppeteer::Error.new(
        'Could not load response body for this request. This might happen if the request is a preflight request.',
      )
    end
    raise
  end

  # @param text [String]
  # @rbs return: String -- Response body as text
  def text
    content = buffer
    content = content.dup.force_encoding('UTF-8')
    unless content.valid_encoding?
      raise Puppeteer::Error.new('Could not decode response body as UTF-8')
    end
    content
  end

  # @param json [Hash]
  # @rbs return: Hash[untyped, untyped] -- Parsed JSON
  def json
    JSON.parse(text)
  end

  # @rbs return: bool -- Whether response was served from cache
  def from_cache?
    @from_disk_cache || @request.internal.from_memory_cache?
  end

  # @rbs return: bool -- Whether response was served from service worker
  def from_service_worker?
    @from_service_worker
  end

  # @rbs return: Puppeteer::Frame -- Frame associated with the request
  def frame
    @request.frame
  end

  class SecurityDetails
    def initialize(security_payload)
      @subject_name = security_payload['subjectName']
      @issuer = security_payload['issuer']
      @valid_from = security_payload['validFrom']
      @valid_to = security_payload['validTo']
      @protocol = security_payload['protocol']
    end

    attr_reader :subject_name, :issuer, :valid_from, :valid_to, :protocol
  end
end
